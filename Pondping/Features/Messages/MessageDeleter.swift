//
//  MessageDeleter.swift
//  Pondping
//

import Foundation
import Observation

/// Deletes a message the reader chose (#42), with an undo.
///
/// **Undo, not a confirmation**, Eric's call: a question on every delete gets
/// tapped through without being read, and Mail undoes instead. The delete
/// happens at once, so the list, counts and badge move straight away, and the
/// message can be put back until the undo window closes: from the banner
/// (`UndoBanner`), by shaking the device (`ShakeGesture`), or with
/// Edit ▸ Undo (⌘Z) on the Mac, through the window's `UndoManager`, which
/// the view passes in.
///
/// **What waits for the window:** the attachment files, which the restored
/// row would point to, and the server delete when Sync Deletes with Server is
/// on, because a server delete can't be taken back. The tombstone that keeps
/// sync from bringing the message back is written at once
/// (`MessageStore.deleteMessages(_:sendsToServer:)`), and an undo removes it.
///
/// **One delete can be undone at a time**, as in Mail. A second delete closes
/// the first's window early, and so does leaving the app: iOS can end a
/// suspended app without notice, and a half-finished delete is the one thing
/// not worth keeping. A quit inside the window loses only the undo: the
/// files go at the next launch's orphan sweep, and a queued server delete is
/// sent by the next drain, because the outbox goes by when it was deleted
/// rather than by this object's timer.
@MainActor
@Observable
final class MessageDeleter {

    /// What the banner says, while an undo is possible.
    struct Undoable: Equatable {
        let count: Int
        /// Tells one delete's banner from the next, so a second delete
        /// restarts its timer.
        let token: Int
    }

    /// Long enough to notice a mistake and reach the button, as Mail's
    /// default Undo Send delay is. Also how long a server delete waits.
    nonisolated static let undoWindow: Duration = .seconds(10)

    /// Nil when there's nothing to undo.
    private(set) var undoable: Undoable?

    private let messages: any MessageStore
    private let sendsToServer: @MainActor () -> Bool
    private let didChangeStore: @MainActor () async -> Void
    private let removeFiles: @MainActor (RemovalResult) -> Void
    private let sendServerDeletes: @MainActor () async -> Void
    private let window: Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    private var pending: DeletedMessages?
    /// The undo manager the delete was registered with, to take it back off
    /// when the window closes. Weak: it belongs to the window.
    private weak var undoManager: UndoManager?
    private var timer: Task<Void, Never>?
    private var token = 0

    init(
        messages: any MessageStore,
        sendsToServer: @escaping @MainActor () -> Bool,
        didChangeStore: @escaping @MainActor () async -> Void,
        removeFiles: @escaping @MainActor (RemovalResult) -> Void,
        sendServerDeletes: @escaping @MainActor () async -> Void,
        window: Duration = MessageDeleter.undoWindow,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.messages = messages
        self.sendsToServer = sendsToServer
        self.didChangeStore = didChangeStore
        self.removeFiles = removeFiles
        self.sendServerDeletes = sendServerDeletes
        self.window = window
        self.sleep = sleep
    }

    /// The undo manager to register a delete with: the window's on the Mac,
    /// for Edit ▸ Undo (⌘Z). None on iOS, where the only way in would be the
    /// system's shake-to-undo, which never sees it (`ShakeGesture`), and
    /// which would ask a second time if it ever did.
    static func menuUndoManager(_ undoManager: UndoManager?) -> UndoManager? {
        #if os(macOS)
        undoManager
        #else
        nil
        #endif
    }

    /// Deletes the messages and opens the undo window. Returns whether
    /// anything was deleted: an id that's already gone is skipped.
    @discardableResult
    func delete(_ ids: [MessageID], undoManager: UndoManager?) async -> Bool {
        commit()
        guard !ids.isEmpty,
              let deleted = try? await messages.deleteMessages(ids, sendsToServer: sendsToServer()),
              !deleted.isEmpty
        else { return false }

        token += 1
        let mine = token
        pending = deleted
        undoable = Undoable(count: deleted.records.count, token: mine)
        self.undoManager = undoManager
        if let undoManager {
            undoManager.registerUndo(withTarget: self) { deleter in
                Task { @MainActor in await deleter.undo() }
            }
            undoManager.setActionName(deleted.records.count == 1
                ? String(localized: "Delete Message")
                : String(localized: "Delete Messages"))
        }
        // Not cancelled by an early commit: the server delete still waits
        // for the end of this delete's window, and goes then.
        timer = Task { [weak self, sleep, window] in
            try? await sleep(window)
            guard !Task.isCancelled else { return }
            await self?.windowClosed(token: mine)
        }
        await didChangeStore()
        return true
    }

    /// Puts the last delete back, if its window is still open.
    func undo() async {
        guard let pending else { return }
        self.pending = nil
        undoable = nil
        timer?.cancel()
        timer = nil
        undoManager?.removeAllActions(withTarget: self)
        undoManager = nil
        try? await messages.restore(pending)
        await didChangeStore()
    }

    /// Closes the undo window now: the files go, and the undo is no longer
    /// offered. The server delete still waits for the window's end, which the
    /// outbox checks for itself. Called before a second delete, and when the
    /// app leaves the front.
    func commit() {
        guard let pending else { return }
        self.pending = nil
        undoable = nil
        undoManager?.removeAllActions(withTarget: self)
        undoManager = nil
        removeFiles(pending.removal)
    }

    private func windowClosed(token: Int) async {
        if token == self.token { commit() }
        await sendServerDeletes()
    }
}
