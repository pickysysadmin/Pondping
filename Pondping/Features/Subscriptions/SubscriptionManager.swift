//
//  SubscriptionManager.swift
//  Pondping
//

import Foundation

/// How a server is signed in to, as the add-server form asks it (#6).
nonisolated enum ServerAuthInput: Sendable, Equatable {
    case none
    case basic(username: String, password: String)
    case token(String)

    var kind: ServerAuthKind {
        switch self {
        case .none: .none
        case .basic: .basic
        case .token: .token
        }
    }

    var credentials: NtfyCredentials? {
        switch self {
        case .none: nil
        case .basic(let username, let password): .basic(username: username, password: password)
        case .token(let token): .token(token)
        }
    }
}

/// What a successful connection test found out.
nonisolated struct ConnectionCheck: Sendable, Equatable {
    let url: NtfyServerURL
    let auth: ServerAuthInput
    /// The server's own `base-url`, from `/v1/config`, as it was sent. Only
    /// the sheet's warning shows it; `acceptedBaseURL` is what's stored.
    let reportedBaseURL: String?
    let isNtfySH: Bool

    /// The reported `base-url` if it's the same origin as `url`, otherwise
    /// nil (#49). A server can't name another host as itself, since that
    /// would decide where the reader's credentials and push routing go.
    var acceptedBaseURL: String? {
        NtfyServer.acceptedBaseURL(reportedBaseURL, addedAs: url)
    }

    /// Push (#12) routes on `sha256(<base-url>/<topic>)`, computed with the
    /// server's own `base-url` setting (#3), so pushes only arrive if the
    /// address Pondping hashes matches that setting exactly.
    ///
    /// **ntfy never reports its `base-url`.** `/v1/config` always sends
    /// `"base_url": ""` ("Will translate to window.location.origin",
    /// `newConfigResponse` in the server's `server_web.go`), found against a
    /// real server in #6. So for a real server this is the note, not a
    /// warning: the typed address is what gets hashed. The mismatch cases
    /// stay for a server that ever does report one: another host, scheme or
    /// port is ignored (#49), and a different spelling of this one is used.
    ///
    /// The reported value is quoted only when it parses as a server address,
    /// and then normalised and bounded (#98, F-959b5fae68). Quoting it as sent
    /// let a server put any text, of any length, in the app's own voice above
    /// the sign-in fields. An accepted one too (#121, F-390dbb8574): it's the
    /// raw text, for hashing, and a `ntfу.sh` with a Cyrillic letter read as
    /// ntfy.sh there.
    var pushWarning: String? {
        guard !isNtfySH else { return nil }
        guard let reportedBaseURL else {
            return "For instant push, this address must match base-url in the server's server.yml exactly, including any port."
        }
        guard let acceptedBaseURL else {
            // With its scheme, which may be all that's different.
            let name = (try? NtfyServerURL(reportedBaseURL))?.origin.shownAddress
            let claim = name.map { "This server calls itself \($0), which" } ?? "This server reports an address that"
            return "\(claim) isn't the address you added, so Pondping ignores it. For instant push, add the server at the address that base-url gives in its server.yml."
        }
        guard acceptedBaseURL.trimmingTrailingSlashes == url.string else {
            return "This server calls itself \(((try? NtfyServerURL(acceptedBaseURL)) ?? url).string). Pondping will use that address for push, so make sure it's right."
        }
        return nil
    }
}

/// What a server's account offers to import (#79).
nonisolated struct AccountImport: Sendable, Hashable {
    /// Saved topics on this server that this device isn't subscribed to,
    /// in the account's order.
    let topics: [NtfyAccount.Entry]
    /// Saved topics this device already has.
    let alreadyHere: Int
    /// Saved topics whose `base_url` names another server, left out.
    let elsewhere: Int

    static let none = AccountImport(topics: [], alreadyHere: 0, elsewhere: 0)
}

/// A topic an import couldn't subscribe to, and why.
nonisolated struct ImportFailure: Sendable, Equatable {
    let topic: String
    let problem: SyncProblem
}

/// Adds and removes servers and subscriptions (#6). The sheets call this; the
/// store, the Keychain and the sync engine stay out of the views, as
/// Pondscroll keeps `signIn` out of `AccountView`.
@MainActor
final class SubscriptionManager {

    private let subscriptions: any SubscriptionStore
    private let messages: any MessageStore
    private let credentials: any NtfyCredentialStoring
    private let makeAPI: NtfyAPIFactory
    private let sync: SyncEngine
    /// Closed here when the reader removes a server or topic (#114). The same
    /// one the sync engine, the outboxes and the downloads run in.
    private let lanes: ServerLanes
    private let didChangeStore: @MainActor () async -> Void
    /// Handed what a removal deleted, so its attachment files go too (#10).
    private let didRemove: @MainActor (RemovalResult) -> Void
    /// The longest an import's access checks may take, all together (#91).
    /// A parameter so tests can use a short one.
    private let importCheckDeadline: Duration

    init(
        subscriptions: any SubscriptionStore,
        messages: any MessageStore,
        credentials: any NtfyCredentialStoring,
        makeAPI: @escaping NtfyAPIFactory,
        sync: SyncEngine,
        lanes: ServerLanes = ServerLanes(),
        didChangeStore: @escaping @MainActor () async -> Void = {},
        didRemove: @escaping @MainActor (RemovalResult) -> Void = { _ in },
        importCheckDeadline: Duration = NtfyClient.requestDeadline
    ) {
        self.subscriptions = subscriptions
        self.messages = messages
        self.credentials = credentials
        self.makeAPI = makeAPI
        self.sync = sync
        self.lanes = lanes
        self.didChangeStore = didChangeStore
        self.didRemove = didRemove
        self.importCheckDeadline = importCheckDeadline
    }

    // MARK: - Servers

    /// The **Test connection** button. Reads `/v1/config` (reachable, TLS
    /// fine, and the server's `base-url`), then checks the credentials, if
    /// any, against `/v1/account`.
    ///
    /// Throws a `SyncProblem`, so the form can say which of the address, the
    /// network, the certificate or the credentials is wrong.
    func testConnection(address: String, auth: ServerAuthInput) async throws(SyncProblem) -> ConnectionCheck {
        let url: NtfyServerURL
        do {
            url = try NtfyServerURL(address)
        } catch {
            throw .other(error.localizedDescription)
        }
        let api = makeAPI(url, auth.credentials)
        do {
            let config = try await api.config()
            if auth != .none {
                try await api.verifyCredentials()
            }
            return ConnectionCheck(
                url: url,
                auth: auth,
                reportedBaseURL: config?.baseURL,
                isNtfySH: url.isNtfySH
            )
        } catch {
            throw SyncProblem(error)
        }
    }

    /// Saves a tested server. The credentials go to the Keychain first, so a
    /// sync that starts the moment the row appears can already read them.
    ///
    /// Adding a server again updates its sign-in, but never to none: that
    /// erased a stored sign-in with nothing on screen saying so
    /// (F-7f76aeb985). Removing the server is how to drop one.
    ///
    /// A cancelled add stops here, before anything is written (F-84908525a8).
    /// Past this point it runs to the end, so it's never left half saved.
    func addServer(_ check: ConnectionCheck) async throws -> ServerSnapshot {
        let existing = try await subscriptions.servers().first { (try? NtfyServerURL($0.baseURL)) == check.url }
        try Task.checkCancellation()
        let keepsSignIn = check.auth == .none && existing.map { $0.authKind != .none } ?? false
        if keepsSignIn {
            // Its Keychain item and auth kind stay as they are.
        } else if let stored = check.auth.credentials {
            try credentials.save(stored, for: check.url)
        } else {
            try credentials.clear(for: check.url)
        }
        // ntfy.sh only wakes the official app (#20). #12 and #13 decide
        // whether a self-hosted server can opt out.
        let server = try await subscriptions.addServer(check.url, authKind: check.auth.kind, usesRelay: !check.isNtfySH)
        // `addServer` returns an existing row for the same address, so this
        // also updates a re-added server's sign-in.
        if !keepsSignIn {
            try await subscriptions.setAuthKind(check.auth.kind, serverID: server.id)
        }
        try await subscriptions.setReportedBaseURL(check.acceptedBaseURL, serverID: server.id)
        await didChangeStore()
        await sync.reconnect(serverID: server.id)
        return try await subscriptions.server(id: server.id) ?? server
    }

    /// Deletes the server, its topics and messages, and its Keychain item.
    func removeServer(id: UUID) async throws {
        guard let server = try await subscriptions.server(id: id) else { return }
        let removed = try await subscriptions.deleteServer(id: id)
        // First, before anything else can run: its sign-in is about to go.
        lanes.close(id)
        didRemove(removed)
        // As stored when it's an address Pondping no longer accepts (#121).
        try? credentials.clear(address: (try? NtfyServerURL(server.baseURL))?.string ?? server.baseURL)
        await sync.reconnect(serverID: id)
        await didChangeStore()
    }

    // MARK: - Subscriptions

    /// Subscribes after checking the topic can be read. A 401 or 403 stops
    /// it, because a subscription that can never sync is worse than an error
    /// now. A network failure doesn't: the topic is added and syncs when the
    /// server is back, as ntfy's own apps do.
    ///
    /// Returns once the topic is stored. The sidebar reloads and its
    /// messages arrive afterwards (#91).
    ///
    /// Cancelled before then, it stores nothing (F-84908525a8). The name goes
    /// only to a topic this adds: a link's name would otherwise rename one the
    /// reader already has (X-91f6a6d93a).
    func subscribe(topic rawTopic: String, serverID: UUID, displayName: String? = nil) async throws -> SubscriptionSnapshot {
        let topic = rawTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NtfyTopic.isValid(topic) else { throw NtfyError.invalidTopic(topic) }
        guard let server = try await subscriptions.server(id: serverID),
              let url = try? NtfyServerURL(server.baseURL) else {
            throw PersistenceError.serverNotFound(serverID)
        }

        let stored = server.authKind == .none ? nil : (try? credentials.load(for: url)) ?? nil
        try await lanes.run(serverID) { _ = try await self.checkAccess(to: topic, on: url, credentials: stored) }

        let isNew = try await !subscriptions.subscriptions().contains { $0.serverID == serverID && $0.topic == topic }
        // `checkAccess` lets a failed request through, and a cancelled one
        // looks like that.
        try Task.checkCancellation()
        let subscription = try await subscriptions.addSubscription(topic: topic, serverID: serverID)
        if let displayName, isNew {
            try await subscriptions.rename(subscriptionID: subscription.id, to: displayName)
        }
        sync.didSubscribe([subscription], serverID: serverID)
        return try await subscriptions.subscription(id: subscription.id) ?? subscription
    }

    /// Whether the topic can be read with this sign-in, for Add Server opened
    /// from a link (#14). It runs before the server is saved, so a topic that
    /// needs a sign-in is caught while the sign-in fields are still on screen,
    /// not one step later in Subscribe, with no way back to them.
    func checkAccess(to topic: String, with check: ConnectionCheck) async throws(SyncProblem) {
        try await checkAccess(to: topic, on: check.url, credentials: check.auth.credentials)
    }

    /// Only 401 and 403 count. A network failure is let through, for the
    /// reason `subscribe` gives. Returns whether the server could be reached,
    /// so an import knows not to wait for it again (#91).
    @discardableResult
    private func checkAccess(to topic: String, on url: NtfyServerURL, credentials: NtfyCredentials?) async throws(SyncProblem) -> Bool {
        do {
            try await makeAPI(url, credentials).checkAccess(topic: topic)
            return true
        } catch {
            let problem = SyncProblem(error)
            if problem == .unauthorized || problem == .forbidden { throw problem }
            return problem != .unreachable
        }
    }

    /// `checkAccess`, cut off at `deadline` for an import (#91). Running out
    /// of time counts as not reached.
    private func checkAccess(
        to topic: String,
        on url: NtfyServerURL,
        credentials: NtfyCredentials?,
        until deadline: ContinuousClock.Instant
    ) async throws(SyncProblem) -> Bool {
        do {
            return try await withDeadline(ContinuousClock.now.duration(to: deadline)) {
                try await self.checkAccess(to: topic, on: url, credentials: credentials)
            }
        } catch let problem as SyncProblem {
            throw problem
        } catch {
            return false
        }
    }

    func unsubscribe(id: UUID) async throws {
        guard let subscription = try await subscriptions.subscription(id: id) else { return }
        let removed = try await subscriptions.deleteSubscription(id: id)
        lanes.close(topic: id, on: subscription.serverID)
        didRemove(removed)
        await sync.reconnect(serverID: subscription.serverID)
        await didChangeStore()
    }

    /// The local name (ntfy-ios PR 50). Empty goes back to the topic.
    func rename(subscriptionID: UUID, to name: String?) async throws {
        try await subscriptions.rename(subscriptionID: subscriptionID, to: name)
        await didChangeStore()
    }

    /// A topic's own retention (#11), or nil for the app-wide setting.
    func setRetentionOverride(_ retention: MessageRetention?, subscriptionID: UUID) async throws {
        try await subscriptions.setRetentionOverride(retention, subscriptionID: subscriptionID)
        await didChangeStore()
    }

    /// Mute or unmute a topic (#40). The store change is all the wiring it
    /// needs: the reload that follows re-registers with the relay without a
    /// muted topic's hash, and takes it out of the badge and the menu bar
    /// extra. Its critical alerts opt-in is left alone, because a muted topic
    /// is never critical anyway (`13-critical-alerts.md`, rule 3).
    func setMuted(_ isMuted: Bool, subscriptionID: UUID) async throws {
        try await subscriptions.setMuted(isMuted, subscriptionID: subscriptionID)
        await didChangeStore()
    }

    // MARK: - Importing from the account (#79)

    /// The topics saved in the server's ntfy account that this device isn't
    /// subscribed to yet, for the import sheet.
    ///
    /// Read only when asked: from the server's menu, and once after Add
    /// Server with a sign-in. Never on a refresh or a timer, and nothing is
    /// subscribed from here: each device's reader picks, so retention, mute
    /// and critical alerts stay per device (`docs/notes/45-account-import.md`).
    ///
    /// A server added without a sign-in has no account to read (ntfy answers
    /// anonymously with no topics), so no request is made for it. Only the
    /// added origin's entries are offered (`NtfyAccount.topics(on:)`).
    func accountImport(serverID: UUID) async throws(SyncProblem) -> AccountImport {
        do {
            guard let server = try await subscriptions.server(id: serverID),
                  let url = try? NtfyServerURL(server.baseURL) else {
                throw PersistenceError.serverNotFound(serverID)
            }
            guard server.authKind != .none, let stored = try credentials.load(for: url) else { return .none }
            let api = makeAPI(url, stored)
            guard let account = try await lanes.run(serverID, { try await api.account() }) else { return .none }
            let (topics, elsewhere) = account.topics(on: url)
            let here = Set(try await subscriptions.subscriptions().filter { $0.serverID == serverID }.map(\.topic))
            let fresh = topics.filter { !here.contains($0.topic) }
            return AccountImport(topics: fresh, alreadyHere: topics.count - fresh.count, elsewhere: elsewhere)
        } catch let problem as SyncProblem {
            throw problem
        } catch {
            throw SyncProblem(error)
        }
    }

    /// Subscribes to the topics the reader ticked, each the way a typed one
    /// is: the topic rule, the access check (a 401 or 403 skips that topic
    /// and is reported), and the account's display name as the local name.
    /// They catch up together and the server's stream reconnects once.
    ///
    /// The access checks share one deadline, as long as a single subscribe's
    /// check, and stop at the first that can't reach the server. The topics
    /// left are added unchecked, as `subscribe` does when the server is away.
    /// Checking each regardless cost a timeout a topic (#91). The deadline is
    /// needed as well: a trickled answer is cut short and kept
    /// (`BodyOverflow.truncate`), so it takes a minute and still succeeds.
    ///
    /// Topics only ever come from `accountImport`, already held to the added
    /// origin, so this takes the server's ID and nothing from the entry
    /// decides where a request goes.
    ///
    /// Cancelled, it adds no more topics, and the ones already added still
    /// catch up (F-84908525a8).
    func importTopics(_ entries: [NtfyAccount.Entry], serverID: UUID) async throws -> [ImportFailure] {
        guard let server = try await subscriptions.server(id: serverID),
              let url = try? NtfyServerURL(server.baseURL) else {
            throw PersistenceError.serverNotFound(serverID)
        }
        let stored = server.authKind == .none ? nil : (try? credentials.load(for: url)) ?? nil
        var added: [SubscriptionSnapshot] = []
        var failures: [ImportFailure] = []
        let deadline = ContinuousClock.now + importCheckDeadline
        var isChecking = true
        for entry in entries {
            guard NtfyTopic.isValid(entry.topic) else {
                failures.append(ImportFailure(topic: entry.topic, problem: .other("Not a valid topic name.")))
                continue
            }
            do {
                if isChecking {
                    isChecking = try await lanes.run(serverID) {
                        try await self.checkAccess(to: entry.topic, on: url, credentials: stored, until: deadline)
                    }
                }
                if Task.isCancelled || lanes.isClosed(serverID) { break }
                let subscription = try await subscriptions.addSubscription(topic: entry.topic, serverID: serverID)
                if let name = entry.displayName?.text {
                    try await subscriptions.rename(subscriptionID: subscription.id, to: name)
                }
                added.append(subscription)
            } catch {
                // The server was removed, so there's nothing to import into.
                if Task.isCancelled || lanes.isClosed(serverID) { break }
                failures.append(ImportFailure(topic: entry.topic, problem: SyncProblem(error)))
            }
        }
        if !added.isEmpty {
            sync.didSubscribe(added, serverID: serverID)
        }
        return failures
    }

    // MARK: - Topic names

    /// A topic name that can't be guessed (#6's privacy tip).
    ///
    /// The push relay sees `sha256(<base-url>/<topic>)` (#20). On a known
    /// server a guessable topic ("alerts", "backups") can be recovered from
    /// that by hashing candidates. 20 characters from 36 is about 103 bits,
    /// far past what hashing candidates can reach, and still short enough to
    /// type into a `curl` command.
    nonisolated static func randomTopicName<G: RandomNumberGenerator>(using generator: inout G) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<randomTopicLength).map { _ in alphabet.randomElement(using: &generator)! })
    }

    nonisolated static func randomTopicName() -> String {
        var generator = SystemRandomNumberGenerator()
        return randomTopicName(using: &generator)
    }

    nonisolated static let randomTopicLength = 20
}

private extension String {
    nonisolated var trimmingTrailingSlashes: String {
        var copy = self
        while copy.hasSuffix("/") { copy.removeLast() }
        return copy
    }
}
