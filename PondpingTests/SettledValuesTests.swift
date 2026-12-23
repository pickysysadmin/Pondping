//
//  SettledValuesTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// Values that were chosen for a reason, written out as numbers (#108).
///
/// Other suites check that each limit is applied, but compare it with its own
/// constant, so any new value passed. A failure here means a decision changed:
/// read the constant's comment and its note before changing the number.
@Suite("Settled values")
@MainActor
struct SettledValuesTests {

    #if !os(macOS)
    /// iOS refuses a task whose identifier or mode isn't in the plist, and
    /// the refusal is swallowed (#11, #13). ntfy.sh topics get no push, so
    /// they'd stop moving in the background.
    @Test("The Info.plist permits the background tasks the app asks for")
    func backgroundTasks() throws {
        let identifiers = try #require(
            Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        )
        #expect(Set(identifiers) == [BackgroundRefresh.taskIdentifier, RetentionPruner.backgroundTaskIdentifier])
        let modes = try #require(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        #expect(Set(modes) == ["fetch", "processing"])
    }
    #endif

    /// The relay forgets a device after 60 days and refuses a registration of
    /// more than 200 topics (#12, #13).
    @Test("The relay's limits")
    func relay() {
        #expect(PushRegistrar.staleAfter == 7 * 86_400)
        #expect(PushRegistrar.relayExpiry == 60 * 86_400)
        #expect(RelayTargets.maxHashes == 200)
    }

    /// ntfy sends a keepalive every 45 s, so a shorter timeout would drop
    /// every quiet stream (#3).
    @Test("A quiet stream outlasts two of ntfy's keepalives")
    func streamIdleTimeout() {
        #expect(NtfyClient.streamIdleTimeout == 90)
    }

    /// Too short and the reader can't undo; too eager and a struggling
    /// server is asked again and again (#42, #28).
    @Test("The undo window and the outbox's retry delays")
    func undoAndRetries() {
        #expect(MessageDeleter.undoWindow == .seconds(10))
        #expect(OutboxSender.defaultRetryDelays == [.seconds(30), .seconds(60), .seconds(120), .seconds(300), .seconds(600)])
    }

    @Test("The menu bar extra is off until the reader turns it on (#21)")
    func menuBarExtra() {
        #expect(!AppSettings(storage: InMemorySettingsStore()).showsMenuBarExtra)
    }

    @Test("What one response may hold (#48, #70, #105)")
    func responseLimits() {
        #expect(NtfyClient.pollBodyLimit == 16 * 1_048_576)
        #expect(NtfyClient.messageBodyLimit == 256 * 1_024)
        #expect(NtfyClient.maxSingleLines == 64)
        #expect(NtfyClient.maxBufferedStreamLines == 64)
        #expect(NtfyAccount.maxEntries == 500)
        #expect(ForeignName.maxLength == 128)
        #expect(ForeignName.maxFileNameLength == 256)
        #expect(ForeignName.maxScalars == 1024)
    }

    @Test("How long one server may take (#81)")
    func deadlines() {
        #expect(NtfyClient.requestDeadline == .seconds(60))
        #expect(SyncEngine.serverDeadline == .seconds(120))
        #expect(OutboxSender.defaultSendDeadline == .seconds(30))
    }

    @Test("What one catch-up and one page may hold (#23, #99, #100, #106, #119)")
    func batches() {
        #expect(SyncEngine.maxPollsPerCatchUp == 4)
        #expect(SyncEngine.storeChunk == 500)
        #expect(MessageListModel.fetchLimit == 500)
        #expect(AlertedMessages.limit == 1_000)
        #expect(AlertedMessages.keptAfterRemoval == 30 * 86_400)
    }

    @Test("What one message may store, and the disk space left free (#71)")
    func storage() {
        #expect(AttachmentStorage.freeSpaceFloor == 1_000_000_000)
        #expect(StoredMessageLimits.bodyBytes == 32_768)
        #expect(StoredMessageLimits.idBytes == 64)
        #expect(StoredMessageLimits.titleBytes == 1_024)
        #expect(StoredMessageLimits.maxTags == 20)
        #expect(StoredMessageLimits.tagBytes == 128)
        #expect(StoredMessageLimits.urlBytes == 4_096)
        #expect(StoredMessageLimits.maxActions == 8)
        #expect(StoredMessageLimits.actionsBytes == 16_384)
        #expect(StoredMessageLimits.nameBytes == 256)
    }
}
