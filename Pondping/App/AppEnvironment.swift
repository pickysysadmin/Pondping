//
//  AppEnvironment.swift
//  Pondping
//

import Foundation
import Observation
import SwiftData
import UserNotifications

/// Owns the `ModelContainer`, the one `SwiftDataStore` over it (#4), and the
/// view models and settings that hang off it (#5).
///
/// Pondscroll's `AppEnvironment` is the model. #6 adds sync, the Keychain and
/// the server and subscription flows.
@MainActor
@Observable
final class AppEnvironment {

    /// Passed by the UI test runner. Swaps in an in-memory container so a run
    /// can't touch the store on the device, or the extension's view of it.
    static let uiTestingArgument = "-PondpingUITesting"

    /// Where a UI-test run (and the unit-test host) keeps its settings and
    /// reading session, instead of `.standard`. Wiped at launch, so every run
    /// starts at the defaults, unless `keepUITestingSettingsArgument` is passed
    /// for the second launch of a restore test.
    static let uiTestingDefaultsSuite = "ca.pickysysadmin.Pondping.uitests"
    static let keepUITestingSettingsArgument = "-PondpingUITestKeepSettings"

    /// With `-PondpingUITesting`, talks to real servers instead of
    /// `OfflineNtfyAPI`. Only `LiveServerTests` passes it, to check delivery
    /// against a real server (#6). The store stays in memory and credentials
    /// stay out of the Keychain, so a live run leaves nothing behind.
    static let liveNetworkArgument = "-PondpingLiveNetwork"

    /// With `liveNetworkArgument`, keeps the store and the credentials across
    /// launches, so `LiveServerTests` can quit the app, publish, and relaunch
    /// (#6). The store is a file in this app's own Caches folder, never the App
    /// Group. Credentials go to the Keychain under `liveTestKeychainService`,
    /// apart from the app's real items.
    static let liveStoreArgument = "-PondpingLiveStore"
    /// Deletes that store file and the test Keychain items before opening
    /// anything. Works with or without `liveStoreArgument`: the first launch
    /// of a relaunch test passes both, and the cleanup launch passes only
    /// this, so it wipes everything and runs in memory, leaving no file.
    static let liveStoreResetArgument = "-PondpingLiveStoreReset"
    static let liveTestKeychainService = "ca.pickysysadmin.Pondping.ntfy.uitest"

    private static var liveStoreFile: URL {
        URL.cachesDirectory.appending(path: "PondpingLiveTest", directoryHint: .isDirectory)
            .appending(path: "Pondping.store")
    }

    /// Attachments for a test launch: a scratch folder, emptied at launch, so
    /// a run never writes into the App Group container (#10).
    private static var testAttachmentRoot: URL {
        URL.temporaryDirectory.appending(path: "PondpingTestAttachments", directoryHint: .isDirectory)
    }

    private static func resetLiveStore(keychain: KeychainCredentialStore) {
        try? FileManager.default.removeItem(at: liveStoreFile.deletingLastPathComponent())
        try? keychain.clearAll()
    }

    /// Makes sure the live-test store's folder exists, which
    /// `ModelConfiguration(url:)` doesn't do itself.
    private static func prepareLiveStore() -> URL {
        let file = liveStoreFile
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        return file
    }

    /// True when this process is the unit-test host rather than the app. The
    /// unit tests run inside the app, so `@main` builds an environment first.
    /// It must not open the real App Group store, or the tests would share it
    /// with whatever the simulator's copy of Pondping last wrote.
    private static var isHostingTests: Bool {
        NSClassFromString("XCTestCase") != nil
    }

    let container: ModelContainer
    let store: SwiftDataStore
    let isUITesting: Bool
    let readingSession: ReadingSessionStore
    /// Every user setting (#9), stored in the same `UserDefaults` suite as
    /// the reading session.
    let settings: AppSettings
    let sidebar: SidebarModel
    /// Pane 2 (#7). Here rather than in the view, so sync can reload it with
    /// the sidebar after every write.
    let messageList: MessageListModel
    let credentials: any NtfyCredentialStoring
    let sync: SyncEngine
    let subscriptionManager: SubscriptionManager
    let attachments: AttachmentDownloader
    /// Retention (#11).
    let pruner: RetentionPruner
    /// The relay registration (#12).
    let push: PushRegistrar
    /// False for every test run: no notification prompt, no APNs, no relay,
    /// and no badge, so a run can't register a simulator with the relay or
    /// leave a number on the developer's icon.
    let isPushEnabled: Bool
    private var storeChangeToken: Int32?

    /// Set when the App Group store couldn't be opened and an in-memory one was
    /// substituted. Surfaced rather than swallowed: running on a store that
    /// vanishes at quit would otherwise look like a sync bug forever. #5 shows
    /// it.
    let startupFailure: String?

    /// The latest `open(subscription:messageID:)`, for `RootView` to act on.
    private(set) var openRequest: OpenMessageRequest?

    /// Opens a topic on one message: the deep link a notification tap uses
    /// (#13). Pane 2 lands on the message with the "New since you last read"
    /// divider where it was before the tap, and the detail opens on top. A
    /// topic that's gone is ignored by `RootView`.
    func open(subscription subscriptionID: UUID, messageID ntfyID: String) {
        openRequest = OpenMessageRequest(
            id: MessageID(subscriptionID: subscriptionID, ntfyID: ntfyID),
            token: (openRequest?.token ?? 0) + 1
        )
    }

    init(location: PondpingSchema.Location? = nil, defaults: UserDefaults? = nil) {
        let arguments = ProcessInfo.processInfo.arguments
        let uiTesting = arguments.contains(Self.uiTestingArgument)
        self.isUITesting = uiTesting
        let liveNetwork = uiTesting && arguments.contains(Self.liveNetworkArgument)
        let liveStore = liveNetwork && arguments.contains(Self.liveStoreArgument)
        let liveKeychain = KeychainCredentialStore(service: Self.liveTestKeychainService)
        if liveNetwork && arguments.contains(Self.liveStoreResetArgument) {
            Self.resetLiveStore(keychain: liveKeychain)
        }

        let wanted: PondpingSchema.Location
        if let location {
            wanted = location
        } else if liveStore {
            wanted = .file(Self.prepareLiveStore())
        } else {
            wanted = (uiTesting || Self.isHostingTests) ? .inMemory : .appGroup
        }
        var failure: String?
        let built: ModelContainer
        do {
            built = try PondpingSchema.container(wanted)
        } catch {
            failure = "Pondping couldn't open its message store, so nothing will be kept "
                + "after you quit. (\(error.localizedDescription))"
            guard let fallback = try? PondpingSchema.container(.inMemory) else {
                fatalError("The Pondping schema is invalid: \(error)")
            }
            built = fallback
        }
        self.container = built
        self.startupFailure = failure
        let store = SwiftDataStore(modelContainer: built)
        self.store = store

        let storage = UserDefaultsSettingsStore(
            defaults: defaults ?? Self.settingsDefaults(scratch: uiTesting || Self.isHostingTests)
        )
        let readingSession = ReadingSessionStore(storage: storage)
        self.readingSession = readingSession
        let pushEnabled = !uiTesting && !Self.isHostingTests
        self.isPushEnabled = pushEnabled
        let settings = AppSettings(
            storage: storage,
            extensionPreferences: pushEnabled ? ExtensionPreferences.appGroup() : nil
        )
        self.settings = settings
        let push = PushRegistrar(subscriptions: store, relayURL: { settings.relayURL })
        self.push = push
        let sidebar = SidebarModel(subscriptions: store, messages: store)
        self.sidebar = sidebar
        let messageList = MessageListModel(messages: store, session: readingSession, settings: settings)
        self.messageList = messageList

        // A test run gets neither the Keychain nor the network. The Keychain
        // outlives installs and is shared by every launch on a simulator
        // (Pondscroll), and the UI-test fixture subscribes to ntfy.sh, which
        // a real client would stream from on every run.
        let offline = (uiTesting && !liveNetwork) || Self.isHostingTests
        let credentials: any NtfyCredentialStoring = if liveStore {
            liveKeychain
        } else if uiTesting || Self.isHostingTests {
            EphemeralCredentialStore()
        } else {
            KeychainCredentialStore()
        }
        let makeAPI = offline ? OfflineNtfyAPI.factory : NtfyClient.factory
        self.credentials = credentials
        // The list reloads with the sidebar, so a message that arrives, is
        // deleted or is cleared elsewhere shows up in both panes (#6, #7).
        //
        // Every store change is also when the relay's set of hashes can move
        // (a subscribe, an unsubscribe, a removed server), and when the badge
        // can (#12). The registrar sends only if the set really changed.
        let reload: @MainActor () async -> Void = {
            await sidebar.load()
            await messageList.load()
            guard pushEnabled else { return }
            await Self.updateBadge(store: store)
            await push.storeDidChange()
        }

        // The live-store test keeps its files next to its store, which its
        // reset removes. Every other test launch gets the scratch folder.
        let attachmentFiles: AttachmentFiles?
        if liveStore {
            attachmentFiles = AttachmentFiles(root: Self.liveStoreFile.deletingLastPathComponent())
        } else if uiTesting || Self.isHostingTests {
            try? FileManager.default.removeItem(at: Self.testAttachmentRoot)
            attachmentFiles = AttachmentFiles(root: Self.testAttachmentRoot)
        } else {
            attachmentFiles = AttachmentFiles.appGroup()
        }
        let attachments = AttachmentDownloader(
            messages: store,
            subscriptions: store,
            credentials: credentials,
            files: attachmentFiles,
            fetcher: offline ? OfflineAttachmentFetcher() : AttachmentFetcher(),
            preferences: { settings.attachmentPreferences },
            retention: { settings.retentionRules },
            didChangeStore: reload
        )
        self.attachments = attachments

        // Sync's writes are when new attachments arrive, so each one queues
        // a sweep. Not awaited: a download mustn't hold up the next message.
        let syncDidChange: @MainActor () async -> Void = {
            await reload()
            Task { await attachments.downloadPending() }
        }
        let removeFiles: @MainActor (RemovalResult) -> Void = { attachments.removeFiles($0) }
        self.pruner = RetentionPruner(
            messages: store,
            rules: { settings.retentionRules },
            didRemove: removeFiles,
            didChangeStore: reload
        )
        let sync = SyncEngine(
            subscriptions: store,
            messages: store,
            credentials: credentials,
            makeAPI: makeAPI,
            didChangeStore: syncDidChange,
            didRemove: removeFiles
        )
        self.sync = sync
        self.subscriptionManager = SubscriptionManager(
            subscriptions: store,
            messages: store,
            credentials: credentials,
            makeAPI: makeAPI,
            sync: sync,
            didChangeStore: reload,
            didRemove: removeFiles
        )
    }

    // MARK: - Push (#12)

    /// Once per launch: takes the APNs token as it arrives, asks for
    /// permission (the system prompts only the first time), registers with
    /// APNs, and starts listening for the extension's writes.
    func startPush() async {
        guard isPushEnabled else { return }
        let push = self.push
        PushTokenBroker.shared.listen { event in
            switch event {
            case .token(let token): Task { await push.didRegister(deviceToken: token) }
            case .failure(let description): push.didFailToRegister(description)
            }
        }
        if storeChangeToken == nil {
            storeChangeToken = StoreChangeSignal.observe { [weak self] in
                Task { await self?.extensionDidChangeStore() }
            }
        }
        await push.requestAuthorizationAndRegister(registerForRemote: AppDelegate.registerForRemoteNotifications)
        await Self.updateBadge(store: store)
    }

    /// The extension stored a message (or its image). Both panes reload, and
    /// the download queue looks again for anything the extension left.
    func extensionDidChangeStore() async {
        await sidebar.load()
        await messageList.load()
        await Self.updateBadge(store: store)
        Task { await attachments.downloadPending() }
    }

    /// Back in front, which can be after the extension wrote while the app
    /// was suspended and missed the signal.
    func didBecomeActive() async {
        guard isPushEnabled else { return }
        await extensionDidChangeStore()
        await push.refreshAuthorization()
    }

    /// The relay URL setting was saved.
    func relayURLDidChange(from oldURL: URL) async {
        guard isPushEnabled else { return }
        await push.relayURLDidChange(from: oldURL)
    }

    /// The icon's badge: unread messages outside muted topics (ntfy-ios PR
    /// 24). The extension sets the same number on each push it rewrites.
    private static func updateBadge(store: SwiftDataStore) async {
        guard let counts = try? await store.unreadCounts(),
              let subscriptions = try? await store.subscriptions() else { return }
        let muted = Set(subscriptions.filter(\.isMuted).map(\.id))
        try? await UNUserNotificationCenter.current().setBadgeCount(counts.badgeCount(mutedSubscriptionIDs: muted))
    }

    /// Once per launch, before the first sync: clears out files nothing
    /// points to, then downloads anything an earlier launch didn't finish.
    func startAttachments() async {
        await attachments.removeOrphans()
        Task { await attachments.downloadPending() }
    }

    /// A retention setting or a topic's override changed (#11). The next
    /// prune runs whatever the hour, and the download queue looks again,
    /// because a longer attachment setting brings files back into it.
    func retentionDidChange() {
        pruner.rulesDidChange()
        Task { await attachments.downloadPending() }
    }

    /// The sidebar's "Delete Messages After" menu (#11). Unlike Settings' pickers,
    /// a menu pick is one deliberate choice, so it applies straight away.
    func setRetentionOverride(_ retention: MessageRetention?, subscriptionID: UUID) async {
        try? await subscriptionManager.setRetentionOverride(retention, subscriptionID: subscriptionID)
        retentionDidChange()
        await pruner.pruneIfDue()
    }

    /// Background pruning (#11): the Mac's hourly scheduler. iOS's
    /// `BGProcessingTask` is scheduled from `RootView` as the app leaves the
    /// front, and its handler is on the scene in `PondpingApp`. Test runs
    /// get neither.
    func startBackgroundPruning() {
        guard !isUITesting, !Self.isHostingTests else { return }
        #if os(macOS)
        pruner.startMacScheduler()
        #endif
    }

    /// `.standard` for the app. A test run gets the scratch suite, emptied
    /// first, so it can neither read the developer's own sort and selection
    /// nor leave its own behind.
    private static func settingsDefaults(scratch: Bool) -> UserDefaults {
        guard scratch, let suite = UserDefaults(suiteName: uiTestingDefaultsSuite) else {
            return .standard
        }
        if !ProcessInfo.processInfo.arguments.contains(keepUITestingSettingsArgument) {
            suite.removePersistentDomain(forName: uiTestingDefaultsSuite)
        }
        return suite
    }

    /// Seeds the UI-test corpus when the runner asked for it.
    ///
    /// Both arguments are required. `-PondpingUITesting` is what makes the
    /// container in-memory, and seeding without it would write the real store.
    func seedUITestFixtureIfRequested() async {
        guard isUITesting, UITestFixture.isRequested else { return }
        await UITestFixture.seed(into: store, files: attachments.files)
        if UITestFixture.isLastReadRequested {
            await UITestFixture.seedLastReadTopic(into: store)
        }
        // The seed writes the store directly, not through sync, so nothing
        // else reloads the panes after it. A sync that started alongside it
        // can have drawn them half-seeded (#7).
        await sidebar.load()
        await messageList.load()
    }

    /// The deep link a UI test asked for with
    /// `UITestFixture.deepLinkArgument`, after the seed (#8).
    func openUITestDeepLinkIfRequested() async {
        guard isUITesting, let target = await UITestFixture.deepLinkTarget(in: store) else { return }
        open(subscription: target.subscriptionID, messageID: target.ntfyID)
    }
}

/// One deep-link request. The token tells two taps on the same message apart.
struct OpenMessageRequest: Hashable {
    let id: MessageID
    let token: Int
}
