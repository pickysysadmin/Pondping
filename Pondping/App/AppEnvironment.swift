//
//  AppEnvironment.swift
//  Pondping
//

import Foundation
import Observation
import os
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

    /// Attachments for a launch whose store didn't open (#127): a scratch
    /// folder, so its empty stand-in can't reach the real files.
    private static var fallbackAttachmentRoot: URL {
        URL.temporaryDirectory.appending(path: "PondpingFallbackAttachments", directoryHint: .isDirectory)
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
    /// Every Mark All as Read, from Pane 2 or the sidebar (#62).
    let allReadMarker: AllReadMarker
    /// The Mac's menu bar extra (#21). Loaded only while it's shown.
    let menuBar: MenuBarModel
    let credentials: any NtfyCredentialStoring
    let sync: SyncEngine
    /// The notices for messages a server left out (#109).
    let missedMessages: MissedMessages
    /// Tells the server what the reader read (#28).
    let readSync: OutboxSender
    /// Tells the server what the reader deleted, when they opted in (#42).
    let deleteSync: OutboxSender
    /// The reader's own deletes, and their undo (#42).
    let deleter: MessageDeleter
    let subscriptionManager: SubscriptionManager
    let attachments: AttachmentDownloader
    /// Retention (#11).
    let pruner: RetentionPruner
    /// The relay registration (#12).
    let push: PushRegistrar
    /// The onboarding's and Settings' push check (#13).
    let pushCheck: PushHealthCheck
    /// Catch-up while the app isn't open (#13).
    let backgroundRefresh: BackgroundRefresh
    /// The tip jar (#65). Built with the environment rather than with
    /// Settings, because the real store's transaction listener has to be
    /// running from launch.
    let tips: any TipStoring
    private let storage: any SettingsStoring
    /// Whether the first-launch welcome has been seen or skipped (#13).
    private(set) var hasSeenWelcome: Bool
    /// False for every test run: no notification prompt, no APNs, no relay,
    /// and no badge, so a run can't register a simulator with the relay or
    /// leave a number on the developer's icon.
    let isPushEnabled: Bool
    /// Whether store changes reach the registrar. Apart from `isPushEnabled`
    /// so a unit test can give a registrar with a stubbed relay, without the
    /// badge, the delivered notifications or APNs, which belong to the app
    /// installed on the machine running it (#102).
    private let usesRelay: Bool
    private var storeChangeToken: Int32?

    /// The panes' reload for what a server sends: sync's writes and finished
    /// downloads. Spaced (#105, F-5a1c2afb76), because folded reloads still ran
    /// back to back for as long as a server kept streaming. The reader's own
    /// changes reload at once.
    let arrivalReload: CoalescedReload
    static let arrivalInterval: Duration = .milliseconds(250)

    /// The reload after the extension's Darwin signal, folded and at most
    /// once a second (#70, F-8bc93b04f3). Any process can post that signal,
    /// as often as it likes, and each one used to start a full reload of its
    /// own. A real extension writes once per push, so a second is no delay a
    /// reader sees.
    @ObservationIgnored
    private lazy var extensionReload = CoalescedReload(minimumInterval: .seconds(1)) { [weak self] in
        await self?.reloadAfterExtensionWrite()
    }

    /// The topics the reader opted in to critical alerts (#15). Only shown and
    /// changed in a `CRITICAL_ALERTS` build; see
    /// `docs/notes/13-critical-alerts.md` before touching it.
    private(set) var criticalAlertTopics: Set<UUID>
    /// The App Group suite, which the extension reads. Test runs get the
    /// scratch settings suite instead, like every other preference.
    private let criticalAlertPreferences: ExtensionPreferences

    /// Set when the App Group store couldn't be opened and an in-memory one was
    /// substituted. Surfaced rather than swallowed: running on a store that
    /// vanishes at quit would otherwise look like a sync bug forever. #5 shows
    /// it.
    ///
    /// The stand-in is empty, so nothing that removes what the store has no
    /// row for may run while this is set (#127, X-2a73824d0e): attachment
    /// files, critical-alert opt-ins, the relay's topics, delivered
    /// notifications, the badge and what's saved about topics all belong to
    /// the store that didn't open.
    let startupFailure: String?
    /// Sets the badge and takes away the notifications of messages that are
    /// read or gone. Nil when this launch mustn't (`startupFailure`, and test
    /// runs).
    private let badge: (@MainActor () async -> Void)?

    /// The latest `open(subscription:messageID:)`, for `RootView` to act on.
    private(set) var openRequest: OpenMessageRequest?

    /// Opens a topic on one message: the deep link a notification tap uses
    /// (#13). Pane 2 lands on the message with the "New since you last read"
    /// divider where it was before the tap, and the detail opens on top. A
    /// topic that's gone is ignored by `RootView`.
    func open(subscription subscriptionID: UUID, messageID ntfyID: String) {
        #if os(macOS)
        MainWindow.show()
        #endif
        openRequest = OpenMessageRequest(
            subscriptionID: subscriptionID,
            ntfyID: ntfyID,
            token: (openRequest?.token ?? 0) + 1
        )
    }

    /// Opens a topic without a message: a tap on a push the extension
    /// couldn't rewrite, which names the topic only by its hash (#13).
    func open(subscription subscriptionID: UUID) {
        #if os(macOS)
        MainWindow.show()
        #endif
        openRequest = OpenMessageRequest(
            subscriptionID: subscriptionID,
            ntfyID: nil,
            token: (openRequest?.token ?? 0) + 1
        )
    }

    /// The latest topic link opened from outside the app (#14), for
    /// `RootView` to act on. The token tells a second opening of the same
    /// link apart from the first.
    private(set) var linkRequest: LinkRequest?

    /// An `ntfy://` link from the system: the Camera's QR scanner, Safari,
    /// Messages. One that doesn't parse is ignored, as the Android app
    /// ignores it: there's no sheet to explain it in, and the system has
    /// already shown what was opened.
    func openLink(_ url: URL) {
        guard let link = try? NtfyLink(url) else { return }
        #if os(macOS)
        MainWindow.show()
        #endif
        linkRequest = LinkRequest(link: link, token: (linkRequest?.token ?? 0) + 1)
    }

    /// Passed by a UI test to see the welcome sheet, which test runs
    /// otherwise skip so the other tests start on the app itself (#13).
    static let showWelcomeArgument = "-PondpingUITestShowWelcome"
    /// Passed by a UI test with an outcome's raw value (`working` or
    /// `notConfigured`): the push check then gives that answer without the
    /// network (#13).
    static let pushCheckOutcomeArgument = "-PondpingUITestPushCheck"
    /// Gives the fake tip store offers (#65). Off by default, so every other
    /// UI test sees the Settings a reader does before the products go live.
    static let uiTestingTipOffersArgument = "-PondpingUITestTipOffers"
    static let welcomeSeenKey = "ca.pickysysadmin.Pondping.onboarding.welcomeSeen"

    init(
        location: PondpingSchema.Location? = nil,
        defaultsSuite: String? = nil,
        tips: (any TipStoring)? = nil,
        makeAPI: NtfyAPIFactory? = nil,
        makePush: (@MainActor (SwiftDataStore) -> PushRegistrar)? = nil,
        attachmentFiles injectedFiles: AttachmentFiles? = nil,
        updateBadge injectedBadge: (@MainActor () async -> Void)? = nil
    ) {
        let arguments = ProcessInfo.processInfo.arguments
        let uiTesting = arguments.contains(Self.uiTestingArgument)
        self.isUITesting = uiTesting
        // Never the real store in a test run (#65): the unit suite hosts the
        // app, so a real one would run a listener in every environment the
        // suite builds, and UI tests must never reach StoreKit.
        if let tips {
            self.tips = tips
        } else if uiTesting || Self.isHostingTests {
            let wantsOffers = arguments.contains(Self.uiTestingTipOffersArgument)
            self.tips = FakeTipStore(offers: wantsOffers ? FakeTipStore.sampleOffers : [])
        } else {
            self.tips = TipStore()
        }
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
        // Only with the real store: a test run's topics, or the empty fallback's,
        // aren't the ones the record is about (#119).
        let alerted: AlertedMessages? = if case .appGroup = wanted, failure == nil { .appGroup() } else { nil }
        let store = SwiftDataStore(modelContainer: built, alerted: alerted)
        self.store = store

        let storage = defaultsSuite.flatMap(UserDefaultsSettingsStore.init(suiteName:))
            ?? Self.settingsStore(scratch: uiTesting || Self.isHostingTests)
        // For what's saved about the store's topics: still read, but left as it
        // is when the empty stand-in would rewrite it (#127).
        let topicStorage: any SettingsStoring = failure == nil ? storage : ReadOnlySettingsStore(storage)
        let readingSession = ReadingSessionStore(storage: topicStorage)
        self.readingSession = readingSession
        let pushEnabled = !uiTesting && !Self.isHostingTests
        self.isPushEnabled = pushEnabled
        let settings = AppSettings(
            storage: storage,
            extensionPreferences: pushEnabled ? ExtensionPreferences.appGroup() : nil
        )
        self.settings = settings
        let push = makePush?(store)
            ?? PushRegistrar(subscriptions: store, relayURL: { settings.relayURL }, storage: storage)
        // An empty store's topics would unregister every real one (#125, #127).
        if failure != nil { push.leavesRegistrationAlone = true }
        let usesRelay = pushEnabled || makePush != nil
        self.usesRelay = usesRelay
        // The empty store that stands in for one that won't open has no topics,
        // which a background refresh would take for a change to send (#125).
        let refreshesRelay = usesRelay && failure == nil
        // Falls back to the app's own suite if the App Group won't open. The
        // extension can't read that, so its topics are never critical: the
        // safe way to fail.
        let criticalAlertPreferences = (pushEnabled ? ExtensionPreferences.appGroup() : nil)
            ?? ExtensionPreferences(storage: storage)
        self.criticalAlertPreferences = criticalAlertPreferences
        self.criticalAlertTopics = criticalAlertPreferences.criticalAlertTopics
        self.push = push
        self.storage = storage
        let showsWelcome = !uiTesting || arguments.contains(Self.showWelcomeArgument)
        self.hasSeenWelcome = !showsWelcome || (storage.bool(forKey: Self.welcomeSeenKey) ?? false)
        let sidebar = SidebarModel(subscriptions: store, messages: store, settings: settings)
        self.sidebar = sidebar
        let messageList = MessageListModel(messages: store, session: readingSession, settings: settings)
        self.messageList = messageList
        self.allReadMarker = AllReadMarker(
            subscriptions: store,
            messages: store,
            settings: settings,
            sidebar: sidebar,
            messageList: messageList
        )
        let menuBar = MenuBarModel(subscriptions: store, messages: store)
        self.menuBar = menuBar
        let badge: (@MainActor () async -> Void)? = if failure != nil {
            nil
        } else if let injectedBadge {
            injectedBadge
        } else if pushEnabled {
            { await Self.updateBadge(store: store) }
        } else {
            nil
        }
        self.badge = badge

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
        // A unit test can pass a scripted server, to check how the pieces
        // built here work together (#108).
        let makeAPI = makeAPI ?? (offline ? OfflineNtfyAPI.factory : NtfyClient.factory)
        self.credentials = credentials
        // The list reloads with the sidebar, so a message that arrives, is
        // deleted or is cleared elsewhere shows up in both panes (#6, #7).
        //
        // Every store change is also when the relay's set of hashes can move
        // (a subscribe, an unsubscribe, a removed server), and when the badge
        // can (#12). The registrar sends only if the set really changed.
        //
        // Coalesced (#17): one reload at a time, and the changes that arrive
        // during one share the next, so a burst of streamed messages isn't a
        // full reload apiece.
        let panes = CoalescedReload {
            await sidebar.load()
            // An unsubscribed topic, or a removed server's, drops its critical
            // alerts opt-in (#15). Only after a good load: a failed one has
            // no topics to compare against.
            // Nor after the store didn't open, when "none" is the stand-in's.
            if let topics = Self.criticalAlertTopicsToKeep(
                sections: sidebar.sections, loadFailure: failure ?? sidebar.loadFailure
            ) {
                criticalAlertPreferences.retainCriticalAlertTopics(topics)
            }
            await messageList.load()
            if settings.showsMenuBarExtra { await menuBar.load() }
            await badge?()
            // Never awaited (#102, F-910324437d): the relay decides how long
            // this takes, up to minutes, and every refresh, stream and
            // subscribe waits for this reload.
            if usesRelay { Task { await push.storeDidChange() } }
        }
        let reload: @MainActor () async -> Void = { await panes() }
        let arrivals = CoalescedReload(minimumInterval: Self.arrivalInterval) { await panes() }
        self.arrivalReload = arrivals
        let arrivalsDidChange: @MainActor () async -> Void = { await arrivals() }

        // The live-store test keeps its files next to its store, which its
        // reset removes. Every other test launch gets the scratch folder.
        let attachmentFiles: AttachmentFiles?
        if failure != nil {
            // Never the real folder: every file in it would look like an
            // orphan to the empty store's launch sweep (#127, X-2a73824d0e).
            // A scratch one, so downloads still work until the quit.
            try? FileManager.default.removeItem(at: Self.fallbackAttachmentRoot)
            attachmentFiles = AttachmentFiles(root: Self.fallbackAttachmentRoot)
        } else if let injectedFiles {
            attachmentFiles = injectedFiles
        } else if liveStore {
            attachmentFiles = AttachmentFiles(root: Self.liveStoreFile.deletingLastPathComponent())
        } else if uiTesting || Self.isHostingTests {
            try? FileManager.default.removeItem(at: Self.testAttachmentRoot)
            attachmentFiles = AttachmentFiles(root: Self.testAttachmentRoot)
        } else {
            attachmentFiles = AttachmentFiles.appGroup()
        }
        let serverTime = ServerTime()
        // One for everything that loads a server and then talks to it (#114).
        let lanes = ServerLanes()
        let attachments = AttachmentDownloader(
            messages: store,
            subscriptions: store,
            credentials: credentials,
            files: attachmentFiles,
            fetcher: offline ? OfflineAttachmentFetcher() : AttachmentFetcher(),
            preferences: { settings.attachmentPreferences },
            retention: { settings.retentionRules },
            lanes: lanes,
            didChangeStore: arrivalsDidChange
        )
        self.attachments = attachments

        // Sync's writes are when new attachments arrive, so each one queues
        // a sweep. Not awaited: a download mustn't hold up the next message,
        // and nothing waits on the sweep either, or a server that keeps one
        // running would leave a task per message waiting on it (#70).
        let syncDidChange: @MainActor () async -> Void = {
            await arrivals()
            attachments.requestSweep()
        }
        let removeFiles: @MainActor (RemovalResult) -> Void = { attachments.removeFiles($0) }
        let pruner = RetentionPruner(
            messages: store,
            rules: { settings.retentionRules },
            didRemove: removeFiles,
            didChangeStore: reload
        )
        self.pruner = pruner
        let missedMessages = MissedMessages(storage: topicStorage)
        self.missedMessages = missedMessages
        let sync = SyncEngine(
            subscriptions: store,
            messages: store,
            credentials: credentials,
            makeAPI: makeAPI,
            didChangeStore: syncDidChange,
            didRemove: removeFiles,
            serverTime: serverTime,
            missedMessages: missedMessages,
            lanes: lanes
        )
        self.sync = sync
        // One rule for both outboxes (#123). Held without an engine to ask.
        let holdsOutbox: @MainActor (UUID) -> Bool = { [weak sync] in sync?.holdsOutbox(of: $0) ?? true }
        let readSync = OutboxSender.readSync(
            subscriptions: store,
            messages: store,
            credentials: credentials,
            makeAPI: makeAPI,
            isEnabled: { settings.syncsReadState },
            lanes: lanes,
            isHeld: holdsOutbox
        )
        self.readSync = readSync
        let deleteSync = OutboxSender.deleteSync(
            subscriptions: store,
            messages: store,
            credentials: credentials,
            makeAPI: makeAPI,
            isEnabled: { settings.syncsDeletes },
            undoWindow: MessageDeleter.undoWindow,
            lanes: lanes,
            isHeld: holdsOutbox
        )
        self.deleteSync = deleteSync
        sync.didCatchUp = {
            Task { await readSync.send() }
            Task { await deleteSync.send() }
        }
        // The panes' reload covers everything a delete moves: both panes'
        // rows and counts, the menu bar extra, the badge, and the delivered
        // notification, which `DeliveredNotifications` takes away once its
        // message is missing (#26).
        self.deleter = MessageDeleter(
            messages: store,
            sendsToServer: { settings.syncsDeletes },
            didChangeStore: reload,
            removeFiles: removeFiles,
            sendServerDeletes: { await deleteSync.send() }
        )
        self.backgroundRefresh = BackgroundRefresh(serverTime: serverTime, didEnd: { sync.backgroundRefreshDidEnd() }, steps: [
            .stopping(.catchUp) { await sync.refreshUntilCancelled() },
            // Not for long either (#103, X-53a82563c9).
            .leaving(.readSync, atMost: BackgroundRefresh.outboxLimit) { await readSync.send() },
            .leaving(.deleteSync, atMost: BackgroundRefresh.outboxLimit) { await deleteSync.send() },
            // One pass over the store, with no network to wait for.
            .stopping(.prune) { await pruner.pruneIfDue() },
            // Not for long (#102, X-5c1e643780, X-53176fffbf): a slow relay
            // would use the time the downloads below need. What it hasn't
            // finished by then carries on beside them.
            .leaving(.relay, atMost: BackgroundRefresh.relayLimit) {
                guard refreshesRelay else { return }
                if pushEnabled { PushTokenBroker.shared.listen(Self.tokenHandler(push)) }
                await push.keepFresh(registerForRemote: {
                    if pushEnabled { AppDelegate.registerForRemoteNotifications() }
                })
            },
            // Awaited, and last (#33). Sync queues a sweep only when it wrote
            // something, and a message the extension already stored isn't
            // new to it, so files the extension left (over its 5 MB cap,
            // waiting for Wi-Fi, or cut off by its 30 s) were never fetched
            // here. Unawaited, the sweep was suspended with the app anyway.
            // Last, because it can take the rest of the task's time, and iOS
            // cancelling it leaves the files queued.
            .stopping(.attachments) { await attachments.downloadPending() },
        ])
        self.pushCheck = Self.makePushCheck(
            push: push,
            store: store,
            credentials: credentials,
            storage: topicStorage,
            lanes: lanes,
            pushEnabled: pushEnabled,
            uiTestOutcome: uiTesting ? Self.uiTestPushCheckOutcome(arguments) : nil
        )
        self.subscriptionManager = SubscriptionManager(
            subscriptions: store,
            messages: store,
            credentials: credentials,
            makeAPI: makeAPI,
            sync: sync,
            lanes: lanes,
            didChangeStore: reload,
            didRemove: removeFiles
        )

        // Here rather than in a view's task: a tap that launched the app, or
        // a Mark as Read that launched it in the background without a window,
        // arrives before any view runs (#13).
        let router = NotificationRouter.shared
        let pushCheck = self.pushCheck
        router.isPushCheck = { pushCheck.didReceivePush(hash: $0) }
        // And for the UI test that taps a real notification (#25), which has
        // no APNs but needs the tap handled.
        if pushEnabled || (uiTesting && UITestFixture.isNotifyRequested) {
            router.listen { [weak self] event in await self?.handle(event) }
        }
    }

    // MARK: - Launch (#21)

    private var storePreparation: Task<Void, Never>?
    private var launchServices: Task<Void, Never>?

    /// The menu bar extra again, after a read-state change in the app or
    /// when it's turned on (#21). Sync's and the extension's writes reload it
    /// with the panes.
    func refreshMenuBar() async {
        guard settings.showsMenuBarExtra else { return }
        await menuBar.load()
    }

    /// Once per launch, before anything reads the store: the UI-test
    /// fixture (which *is* the store for a seeded run, and a no-op for every
    /// other launch), then the sidebar. Every caller awaits the same work.
    func prepareStore() async {
        if storePreparation == nil {
            storePreparation = Task {
                await seedUITestFixtureIfRequested()
                await skipWelcomeIfServerAdded()
                await sidebar.load()
                await refreshMenuBar()
            }
        }
        await storePreparation?.value
    }

    /// Once per launch: the work that needs the process but not a window.
    /// That's the prune, the Mac's schedulers (#11, #13), the attachment
    /// sweep (#10) and push (#12).
    ///
    /// It lived in `RootView`'s task until #21. A login launch on the Mac
    /// comes up hidden, and a window hidden before SwiftUI presents it is
    /// never made, so none of it ran, and running it was the point of opening
    /// at login. `AppDelegate` starts it on the Mac, and `RootView` awaits it
    /// on every platform. Running once also stops a reopened Mac window from
    /// starting the schedulers a second time.
    func startServices() async {
        if launchServices == nil {
            // Not awaited: nothing at launch depends on it (#97). A test run
            // leaves the developer's own stores alone.
            if !isUITesting, !Self.isHostingTests {
                Task { await SharedSessionLeftovers.purge() }
            }
            launchServices = Task {
                await prepareStore()
                LaunchLog.logger.notice("launch: services start")
                // Before the attachment sweep, so it doesn't download a file
                // the prune is about to remove (#11).
                await pruner.prune()
                startBackgroundPruning()
                await startAttachments()
                // After the sidebar load, so the first registration has every
                // subscription to hash (#12). Not awaited: the first launch's
                // permission prompt would hold the first sync until it's
                // answered.
                Task { await startPush() }
            }
        }
        await launchServices?.value
    }

    // MARK: - Push (#12)

    /// Once per launch: takes the APNs token as it arrives, asks for
    /// permission (the system prompts only the first time), registers with
    /// APNs, and starts listening for the extension's writes.
    func startPush() async {
        guard isPushEnabled else { return }
        PushTokenBroker.shared.listen(Self.tokenHandler(push))
        if storeChangeToken == nil {
            // Not a task per signal: a flood of them leaves nothing waiting
            // (#70).
            storeChangeToken = StoreChangeSignal.observe { [weak self] in
                self?.extensionReload.request()
            }
        }
        // The welcome asks for permission itself, after it has said what
        // notifications are for (#13). Registering with APNs doesn't need
        // permission, so the token still comes now.
        if hasSeenWelcome {
            await push.requestAuthorizationAndRegister(registerForRemote: AppDelegate.registerForRemoteNotifications)
        } else {
            await push.refreshAuthorization()
            AppDelegate.registerForRemoteNotifications()
        }
        await badge?()
    }

    private static func tokenHandler(_ push: PushRegistrar) -> (PushTokenBroker.Event) -> Void {
        { event in
            switch event {
            case .token(let token): Task { await push.didRegister(deviceToken: token) }
            case .failure(let description): push.didFailToRegister(description)
            }
        }
    }

    // MARK: - Onboarding (#13)

    /// The welcome is shown on a first launch with no servers.
    var shouldShowWelcome: Bool {
        !hasSeenWelcome && environmentHasNoServers
    }

    /// A server was added without the welcome, which a topic link's sheet had
    /// replaced (#110). The welcome never shows once there's a server, so
    /// nothing else would ask for permission. `RootView` finishes it when no
    /// sheet is up.
    var hasServerBeforeWelcome: Bool {
        !hasSeenWelcome && sidebar.hasLoaded && sidebar.serverCount > 0
    }

    private var environmentHasNoServers: Bool {
        sidebar.hasLoaded && sidebar.serverCount == 0
    }

    /// At launch, having a server counts as having finished the welcome
    /// (#110), so `startPush` asks for permission. This repairs installs that
    /// added their server from a link before the fix, or that quit before the
    /// sheet closed. Before the sidebar load, so `hasServerBeforeWelcome`
    /// isn't briefly true and doesn't ask, and register, a second time.
    private func skipWelcomeIfServerAdded() async {
        guard !hasSeenWelcome, let servers = try? await store.servers(), !servers.isEmpty else { return }
        markWelcomeSeen()
    }

    private func markWelcomeSeen() {
        hasSeenWelcome = true
        storage.setBool(true, forKey: Self.welcomeSeenKey)
    }

    /// The welcome was finished or skipped, or a server was added without it
    /// (#110). Asks for notification permission now that the reader knows what
    /// it's for; the system prompts only once.
    func finishWelcome() async {
        markWelcomeSeen()
        guard isPushEnabled else { return }
        await push.requestAuthorizationAndRegister(registerForRemote: AppDelegate.registerForRemoteNotifications)
    }

    // MARK: - Notification responses (#13)

    /// How long Mark as Read on a notification waits for its clear to go
    /// (#127). A variable so a test can use a short one.
    var markReadSendLimit: Duration = .seconds(5)

    func handle(_ event: NotificationRouter.Event) async {
        switch event {
        case .open(let id):
            open(subscription: id.subscriptionID, messageID: id.ntfyID)
        case .openHash(let hash):
            // The extension fell back to "New message", so the message may not
            // be stored yet. Catch up first, then open the topic.
            guard let servers = try? await store.servers(),
                  let subscriptions = try? await store.subscriptions(),
                  let target = RelayTargets(servers: servers, subscriptions: subscriptions).target(for: hash)
            else { return }
            open(subscription: target.subscription.id)
            await sync.refresh()
        case .markRead(let id):
            try? await store.setRead([id], true)
            await extensionDidChangeStore()
            // Can be a background launch with no window, so nothing else
            // would send it (#28). Usually it waits for the next catch-up, in
            // the background or on opening the app (#123): what this device
            // hasn't fetched may include an update to the same message.
            //
            // Not for long (#127, F-c58bb4623e): the system waits for this
            // response, and a server taking just under `sendDeadline` over
            // each queued clear held it for as long as the queue. The drain
            // carries on, and what it doesn't send stays queued.
            await waitUnlessCancelled(for: Task { await readSync.send() }, atMost: markReadSendLimit)
        case .view(let id, let index):
            guard let message = try? await store.message(id: id) else { return }
            let actions = NotificationActions.viewActions(message.actions)
            guard actions.indices.contains(index),
                  let url = actions[index].url.flatMap(URL.init(string:))
            else { return }
            // tap-rule: the reader tapped this notification's view button.
            ExternalURL.open(url)
        }
    }

    // MARK: - Home Screen quick actions (#94)

    #if !os(macOS)
    func handle(_ action: QuickAction) async {
        switch action {
        case .markAllRead: await markEverythingRead()
        }
    }
    #endif

    /// Unread's Mark All as Read, from outside the app's window: every topic,
    /// muted ones included, with no confirmation (#62).
    ///
    /// The badge and the sends are asked for here because `RootView` may not
    /// be watching yet. On a cold launch the total can be zero before it ever
    /// sees another value. The server isn't waited for: the clears are saved,
    /// and go out later if this send doesn't finish (#28).
    func markEverythingRead() async {
        await prepareStore()
        await allReadMarker.markAllRead(.scope(.all))
        await refreshBadge()
        Task { await readSync.send() }
    }

    // MARK: - Push check (#13)

    private static func uiTestPushCheckOutcome(_ arguments: [String]) -> PushHealthCheck.Outcome? {
        guard let index = arguments.firstIndex(of: pushCheckOutcomeArgument),
              arguments.indices.contains(index + 1)
        else { return nil }
        return PushHealthCheck.Outcome(rawValue: arguments[index + 1])
    }

    private static func makePushCheck(
        push: PushRegistrar,
        store: SwiftDataStore,
        credentials: any NtfyCredentialStoring,
        storage: any SettingsStoring,
        lanes: ServerLanes,
        pushEnabled: Bool,
        uiTestOutcome: PushHealthCheck.Outcome?
    ) -> PushHealthCheck {
        if let uiTestOutcome {
            return makeUITestPushCheck(outcome: uiTestOutcome, storage: storage)
        }
        let steps = PushHealthCheck.Steps(
            isAuthorized: {
                guard pushEnabled else { return false }
                await push.refreshAuthorization()
                // Anything but "denied" and "not asked yet" lets a push through.
                return push.authorization != .denied && push.authorization != .notDetermined
            },
            hasToken: { push.token != nil },
            register: { await push.addTemporaryHash($0) },
            unregister: { await push.removeTemporaryHash($0) },
            relayProblem: { push.status.problem() },
            publish: { server, topic in
                let address = try NtfyServerURL(server.baseURL)
                let login = server.authKind == .none ? nil : try credentials.load(for: address)
                try await NtfyClient(server: address, credentials: login).publish(
                    topic: topic,
                    message: "Pondping published this to check that your server's pushes reach the relay. It's on a throwaway topic, so nobody sees it.",
                    title: "Pondping push check"
                )
            }
        )
        return PushHealthCheck(
            steps: steps,
            storage: storage,
            extensionPreferences: pushEnabled ? ExtensionPreferences.appGroup() : nil,
            lanes: lanes
        )
    }

    /// A check with no network for UI tests: `working` answers as if the push
    /// came straight back, and `notConfigured` times out at once.
    private static func makeUITestPushCheck(outcome: PushHealthCheck.Outcome, storage: any SettingsStoring) -> PushHealthCheck {
        let box = WeakBox<PushHealthCheck>()
        let steps = PushHealthCheck.Steps(
            isAuthorized: { true },
            hasToken: { true },
            register: { hash in
                if outcome == .working {
                    Task {
                        try? await Task.sleep(for: .milliseconds(300))
                        _ = box.value?.didReceivePush(hash: hash)
                    }
                }
                return true
            },
            unregister: { _ in },
            relayProblem: { nil },
            publish: { _, _ in }
        )
        let check = PushHealthCheck(steps: steps, storage: storage, extensionPreferences: nil, timeout: .seconds(1))
        box.value = check
        return check
    }

    /// The extension stored a message (or its image), or might have while
    /// the app was away. Returns once a reload that started after the call
    /// has finished, through `extensionReload` like the signal (#70).
    func extensionDidChangeStore() async {
        await extensionReload()
    }

    /// Both panes reload, and the download queue looks again for anything
    /// the extension left.
    private func reloadAfterExtensionWrite() async {
        await sidebar.load()
        await messageList.load()
        await refreshMenuBar()
        await badge?()
        pushCheck.checkExtensionArrival()
        attachments.requestSweep()
    }

    /// The app came to the front, in this order. Here rather than in
    /// `RootView`, so a test can check the order (#108).
    func returnToFront() async {
        // What the extension stored while the app was suspended (#12), before
        // the stream's catch-up.
        await didBecomeActive()
        await pruner.pruneIfDue()
        await sync.startLive()
        // Deletes queued before a quit or while offline (#42). They wait for
        // their topic's catch-up, which may bring an update that cancels one
        // (#99, #123), so this mostly empties the queue if the setting is off.
        await deleteSync.send()
    }

    /// The app went to the background. Not for `.inactive`, which `RootView`
    /// leaves alone (#6). Here so a test can check the steps (#113).
    func leaveFront() {
        // Closes the undo window (#42): a suspended app can be ended
        // without notice, and its files would wait for a relaunch.
        deleter.commit()
        sync.stopLive()
        pruner.scheduleBackgroundPrune()
        if !isUITesting { backgroundRefresh.schedule() }
    }

    /// Back in front, which can be after the extension wrote while the app
    /// was suspended and missed the signal.
    func didBecomeActive() async {
        if isPushEnabled {
            await extensionDidChangeStore()
            await push.refreshAuthorization()
        }
        // After a day the relay was at capacity (#37), or a failed send. Never
        // awaited: `RootView` opens the live streams after this returns, and
        // the relay could hold them back for minutes (#102, X-37a0470b3d,
        // X-fe96c6fd77).
        if usesRelay { Task { await push.retryIfDue() } }
    }

    /// The relay URL setting was saved.
    func relayURLDidChange() async {
        guard isPushEnabled else { return }
        await push.relayURLDidChange()
    }

    /// The badge again after a read-state change in the app (#16). Sync's
    /// writes and the extension's pushes already update it, but reading or
    /// marking all as read didn't, so the Dock kept the old number until the
    /// next message arrived.
    func refreshBadge() async {
        await badge?()
    }

    /// The icon's badge: unread messages outside muted topics (ntfy-ios PR
    /// 24). The extension sets the same number on each push it rewrites.
    ///
    /// Also clears the notifications of messages that are now read (#26), so
    /// the lock screen agrees with the badge. Every caller here is already a
    /// read-state change, or a return to the app after one could have happened.
    private static func updateBadge(store: SwiftDataStore) async {
        // The unit tests share a bundle ID with the Pondping installed on
        // this machine, so its badge and its notifications aren't theirs.
        guard !isHostingTests else { return }
        await DeliveredNotifications.removeRead(subscriptions: store, messages: store)
        guard let counts = try? await store.unreadCounts(),
              let subscriptions = try? await store.subscriptions() else { return }
        let muted = Set(subscriptions.filter(\.isMuted).map(\.id))
        try? await UNUserNotificationCenter.current().setBadgeCount(counts.badgeCount(mutedSubscriptionIDs: muted))
    }

    /// Once per launch, before the first sync: clears out files nothing
    /// points to, then downloads anything an earlier launch didn't finish.
    func startAttachments() async {
        await attachments.removeOrphans()
        attachments.requestSweep()
    }

    /// A retention setting or a topic's override changed (#11). The next
    /// prune runs whatever the hour, and the download queue looks again,
    /// because a longer attachment setting brings files back into it.
    func retentionDidChange() {
        pruner.rulesDidChange()
        attachments.requestSweep()
    }

    /// The sidebar's "Delete Messages After" menu (#11). Unlike Settings' pickers,
    /// a menu pick is one deliberate choice, so it applies straight away.
    func setRetentionOverride(_ retention: MessageRetention?, subscriptionID: UUID) async {
        try? await subscriptionManager.setRetentionOverride(retention, subscriptionID: subscriptionID)
        retentionDidChange()
        await pruner.pruneIfDue()
    }

    /// The topic menu's Mute and Unmute (#40), in the sidebar and the Mac's
    /// Topic menu. Like a retention pick, one deliberate choice, so it
    /// applies straight away with no confirmation.
    func setMuted(_ isMuted: Bool, subscriptionID: UUID) async {
        try? await subscriptionManager.setMuted(isMuted, subscriptionID: subscriptionID)
    }

    /// The topics whose critical-alerts opt-in outlives a reload, or nil to
    /// leave every opt-in alone (#15). A failed load has no topics to compare
    /// against, and dropping an opt-in then would silence an urgent alert.
    static func criticalAlertTopicsToKeep(
        sections: [SidebarModel.ServerSection], loadFailure: String?
    ) -> Set<UUID>? {
        guard loadFailure == nil else { return nil }
        return Set(sections.flatMap(\.topics).map(\.id))
    }

    /// What turning on critical alerts for a topic came to (#15).
    enum CriticalAlertsResult: Equatable {
        case on
        case off
        /// Opted in, but the system's critical-alert permission is off, so
        /// nothing will be critical until the reader allows it in Settings.
        case notAllowed
    }

    /// The topic menu's Critical Alerts toggle (#15), after the reader has
    /// confirmed. One topic, one explicit choice: nothing else turns it on.
    ///
    /// The critical-alert permission is asked for here, the first time a
    /// topic is turned on, and never at launch or in onboarding, so the
    /// system prompt always follows a choice the reader just made. Apple was
    /// told so in the entitlement request.
    func setCriticalAlerts(_ isOn: Bool, subscriptionID: UUID) async -> CriticalAlertsResult {
        guard isOn else {
            criticalAlertPreferences.setCriticalAlerts(false, subscriptionID: subscriptionID)
            criticalAlertTopics = criticalAlertPreferences.criticalAlertTopics
            return .off
        }
        guard CriticalAlerts.isEnabledInBuild else { return .off }
        criticalAlertPreferences.setCriticalAlerts(true, subscriptionID: subscriptionID)
        criticalAlertTopics = criticalAlertPreferences.criticalAlertTopics
        guard isPushEnabled else { return .on }
        return await push.requestCriticalAlertAuthorization() ? .on : .notAllowed
    }

    /// Background pruning (#11) and refresh (#13): the Mac's schedulers. iOS's
    /// `BGProcessingTask` and `BGAppRefreshTask` are scheduled from `RootView`
    /// as the app leaves the front, and their handlers are on the scene in
    /// `PondpingApp`. Test runs get neither.
    func startBackgroundPruning() {
        guard !isUITesting, !Self.isHostingTests else { return }
        #if os(macOS)
        pruner.startMacScheduler()
        let sync = self.sync
        backgroundRefresh.startMacScheduler { sync.isLive }
        #endif
    }

    /// `.standard` for the app. A test run gets the scratch suite, emptied
    /// first, so it can neither read the developer's own sort and selection
    /// nor leave its own behind.
    private static func settingsStore(scratch: Bool) -> UserDefaultsSettingsStore {
        guard scratch, let suite = UserDefaultsSettingsStore(suiteName: uiTestingDefaultsSuite) else {
            return UserDefaultsSettingsStore()
        }
        if !ProcessInfo.processInfo.arguments.contains(keepUITestingSettingsArgument) {
            UserDefaults.standard.removePersistentDomain(forName: uiTestingDefaultsSuite)
        }
        return suite
    }

    /// Seeds the UI-test corpus when the runner asked for it.
    ///
    /// Both arguments are required. `-PondpingUITesting` is what makes the
    /// container in-memory, and seeding without it would write the real store.
    func seedUITestFixtureIfRequested() async {
        if isUITesting, StoreScreenshotFixture.isRequested {
            await StoreScreenshotFixture.seed(into: store, files: attachments.files)
            await sidebar.load()
            await messageList.load()
            return
        }
        guard isUITesting, UITestFixture.isRequested else { return }
        await UITestFixture.seed(into: store, files: attachments.files)
        if UITestFixture.isMissedRequested {
            await UITestFixture.noteMissedMessages(in: store, missedMessages)
        }
        if UITestFixture.isSlowRequested,
           let server = try? await store.servers().first(where: { $0.baseURL == UITestFixture.topics[0].server }) {
            sync.noteCatchUp(of: server.id, took: .seconds(48))
        }
        if UITestFixture.isLastReadRequested {
            await UITestFixture.seedLastReadTopic(into: store)
        }
        if UITestFixture.isLargeRequested {
            await UITestFixture.seedLargeTopic(into: store)
        }
        // A UI test's deep link arrives here, before the sidebar has loaded,
        // as a tap that launched the app does (#8, #13). It goes through the
        // notification handler, as a tap would.
        if let target = await UITestFixture.deepLinkTarget(in: store) {
            await handle(.open(target))
        }
        await UITestFixture.postRequestedNotification(in: store)
        // The seed writes the store directly, not through sync, so nothing
        // else reloads the panes after it. A sync that started alongside it
        // can have drawn them half-seeded (#7).
        await sidebar.load()
        await messageList.load()
    }

}

/// One deep-link request. The token tells two taps on the same message apart.
/// The launch's own log (#21), for checking a real login launch by hand
/// with `log show --predicate 'category == "launch"'`.
nonisolated enum LaunchLog {
    static let logger = Logger(subsystem: "ca.pickysysadmin.Pondping", category: "launch")
}

struct OpenMessageRequest: Hashable {
    let subscriptionID: UUID
    /// Nil to open the topic without a message.
    let ntfyID: String?
    let token: Int

    var messageID: MessageID? {
        ntfyID.map { MessageID(subscriptionID: subscriptionID, ntfyID: $0) }
    }
}

/// A topic link waiting for `RootView` (#14).
struct LinkRequest: Hashable {
    let link: NtfyLink
    let token: Int
}

/// A weak reference for a closure built before the object it points to.
final class WeakBox<Value: AnyObject> {
    weak var value: Value?
}
