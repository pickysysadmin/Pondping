//
//  AttachmentTemporaryFiles.swift
//  Pondping
//

import Foundation

/// The attachment code's files in the process's temporary directory (#101):
/// downloads under way, and the copies `UNNotificationAttachment` takes.
///
/// Nothing else counts these. The 5 GB total (#71), retention, deleting a
/// message and Settings' usage all look at `Attachments/` only, so a file left
/// here was storage a publisher could fill unseen. Two rules keep it empty:
///
/// - **Whoever asks for a path deletes it**, in a `defer` written before
///   anything can fail. The fetcher used to make the file and hand over its
///   URL, and the URL got lost: `withDeadline` drops a result that arrives
///   as the deadline does, and a failed install only had a `catch`.
/// - **`removeLeftovers`** takes what a killed process left, when the app
///   launches and when the extension starts on a push. Each has its own
///   temporary directory, so neither can do it for the other.
nonisolated struct AttachmentTemporaryFiles: Sendable {

    /// A parameter so tests can look at a folder nothing else writes to.
    var directory = URL.temporaryDirectory

    /// Marks an entry as this type's, for `removeLeftovers`.
    private static let prefix = "attachment-"

    /// Where to put one download. Nothing is created. The caller deletes it.
    func newFile() -> URL {
        directory.appending(path: Self.prefix + UUID().uuidString, directoryHint: .notDirectory)
    }

    /// Copies `file`, under its own name because the system goes by the
    /// extension, into a new folder, and runs `body` with the copy. The copy
    /// stays only if `body` returns true, meaning something else has it now.
    @discardableResult
    func withCopy(of file: URL, _ body: (URL) -> Bool) -> Bool {
        let folder = directory.appending(path: Self.prefix + UUID().uuidString, directoryHint: .isDirectory)
        var isTaken = false
        defer { if !isTaken { remove(folder) } }
        let copy = folder.appending(path: file.lastPathComponent, directoryHint: .notDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: copy)
        } catch {
            return false
        }
        isTaken = body(copy)
        return isTaken
    }

    /// Missing is fine: an installed download has been moved away.
    func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Deletes this type's entries last written before `cutoff`. An entry
    /// whose date can't be read stays: it may be in use.
    func removeLeftovers(before cutoff: Date) {
        let key = URLResourceKey.contentModificationDateKey
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [key])) ?? []
        for entry in entries where entry.lastPathComponent.hasPrefix(Self.prefix) {
            guard let modified = try? entry.resourceValues(forKeys: [key]).contentModificationDate,
                  modified < cutoff else { continue }
            remove(entry)
        }
    }
}
