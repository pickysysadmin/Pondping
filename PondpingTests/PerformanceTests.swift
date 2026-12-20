//
//  PerformanceTests.swift
//  PondpingTests
//

import Foundation
import Testing
@testable import Pondping

/// The data side of #17's performance pass: a 10,000-message topic in an
/// on-disk store, beside four ordinary topics, and every query the app runs
/// against it timed.
///
/// **Baselines, not frame rates.** Each measurement is the median of several
/// runs after a warm-up, compared against the baseline recorded for this
/// platform in `Budget`. A run fails when one is more than `Budget.factor`
/// times its baseline, which is loose enough for a hot or busy machine and
/// tight enough to catch the class of mistake that matters: a query that
/// stopped using an index, a fetch that stopped being limited, a per-row
/// parse that came back. Every run prints its numbers against the baselines,
/// so drift shows before a ceiling is hit. `docs/notes/16-accessibility-and-performance.md`
/// says how the baselines were taken and how to retake them.
///
/// On disk rather than in memory, because the app's store is a file in the
/// App Group container, and SQLite's index use is the thing being measured.
@Suite("Performance with a 10,000-message topic (#17)", .serialized)
struct PerformanceTests {

    @Test("queries against a 10,000-message topic stay within their budgets")
    func queriesStayWithinBudget() async throws {
        let file = try TemporaryStoreFile()
        defer { file.remove() }
        let store = try file.makeStore()
        var results = Results()

        // Seeding is itself a measurement: a sync catching a topic up, in the
        // 500-message batches a poll is split into.
        let clock = ContinuousClock()
        let seedStart = clock.now
        let corpus = try await Corpus.seed(into: store)
        results.record("seed 10,000 messages", clock.now - seedStart)

        let topic = MessageScope.subscription(corpus.largeTopic)
        let page = MessageListModel.fetchLimit

        try await results.measure("unread counts") {
            _ = try await store.unreadCounts()
        }
        try await results.measure("topic page (\(page))") {
            _ = try await store.messages(matching: MessageQuery(scope: topic, limit: page))
        }
        try await results.measure("unread page, all topics (\(page))") {
            _ = try await store.messages(matching: MessageQuery(scope: .all, unreadOnly: true, limit: page))
        }
        try await results.measure("newest message") {
            _ = try await store.messages(matching: MessageQuery(scope: topic, limit: 1))
        }
        // Every list load's Mark All as Read cutoffs: one fetch per topic in
        // All Topics (#83).
        try await results.measure("read cutoffs, all topics") {
            _ = try await store.readCutoffs(in: .all, includingMuted: true)
        }
        try await results.measure("search a topic") {
            _ = try await store.messages(matching: MessageQuery(scope: topic, searchText: "pump", limit: page))
        }
        try await results.measure("message counts (Settings)") {
            _ = try await store.messageCounts()
        }
        // Priority inboxes (#41): what the sidebar adds with all five on,
        // and an Urgent page, with a muted topic left out and with it in.
        try await results.measure("priority inbox counts (5)") {
            for priority in 1...5 {
                _ = try await store.unreadCount(priority: priority, includingMuted: false)
            }
        }
        try await results.measure("urgent inbox page (\(page))") {
            _ = try await store.messages(matching: MessageQuery(scope: .priority(5), unreadOnly: true, limit: page))
        }
        try await store.setMuted(true, subscriptionID: corpus.otherTopic)
        try await results.measure("urgent inbox page, muted left out (\(page))") {
            _ = try await store.messages(matching: MessageQuery(
                scope: .priority(5), unreadOnly: true, includesMutedTopics: false, limit: page
            ))
        }
        try await store.setMuted(false, subscriptionID: corpus.otherTopic)

        // The rows a load builds: a markdown parse for every fifth message
        // (06-messages.md asked for this one to be measured).
        let snapshots = try await store.messages(matching: MessageQuery(scope: topic, limit: page))
        #expect(snapshots.count == page)
        await results.measure("build and group \(page) rows") {
            let rows = snapshots.map { MessageRow($0) }
            _ = MessageGrouping.groups(for: rows, now: Corpus.now)
        }

        // What every store change costs the UI: both panes reloaded, with the
        // large topic open. A live stream pays this per arrival.
        let sidebar = SidebarModel(subscriptions: store, messages: store)
        let list = MessageListModel(messages: store)
        _ = list.setScope(topic)
        list.setReadFilter(.all)
        await results.measure("reload both panes") {
            await sidebar.load()
            await list.load()
        }
        #expect(list.matchCount == page)

        // Scrolling back (#23). A page of older messages, from a list freshly
        // opened on the topic, timed on its own.
        var olderPage: [Duration] = []
        for _ in 0..<5 {
            let fresh = MessageListModel(messages: store)
            _ = fresh.setScope(topic)
            fresh.setReadFilter(.all)
            await fresh.load()
            let start = clock.now
            await fresh.loadOlder()
            olderPage.append(clock.now - start)
            #expect(fresh.matchCount == 2 * page)
        }
        results.record("load an older page", olderPage.sorted()[olderPage.count / 2])

        // Four pages in: what a reload costs the reader who has scrolled
        // back 2,000 messages. Cached rows aren't parsed again.
        for _ in 0..<3 { await list.loadOlder() }
        #expect(list.pageCount == 4)
        await results.measure("reload 4 pages (\(4 * page))") {
            await list.load()
        }
        #expect(list.matchCount == 4 * page)

        // A live stream's arrival: a handful of new messages into the big
        // topic, then the counts the sidebar reloads.
        var batch = 0
        try await results.measure("stream 10 new messages") {
            batch += 1
            let incoming = (0..<10).map { Corpus.message(index: -batch * 10 - $0, topic: "large") }
            try await store.upsert(incoming, subscriptionID: corpus.largeTopic, advancesSyncMarker: true)
            _ = try await store.unreadCounts()
        }
        // The pages loaded are all a streamed message reloads, however many
        // older ones there are (#23).
        await list.load()
        #expect(list.pageCount == 4)
        #expect(list.matchCount == 4 * page)
        #expect(list.hasOlderMessages)

        // Opening a message: mark it read, then recount.
        let opened = snapshots.map(\.id)
        var next = 0
        try await results.measure("open a message") {
            try await store.setRead([opened[next]], true)
            next += 1
            _ = try await store.unreadCounts()
        }

        // Once, because it changes what it measures.
        let markStart = clock.now
        // A day ahead, past everything the stream step added.
        try await store.markAllRead(in: topic, through: Corpus.now.addingTimeInterval(86_400))
        results.record("mark 7,500 read", clock.now - markStart)
        #expect(try await store.unreadCounts().count(for: corpus.largeTopic) == 0)

        results.report()
        for failure in results.overBudget {
            Issue.record(Comment(rawValue: failure))
        }
    }
}

// MARK: - Budgets

/// The recorded baselines, per platform, and how far a run may drift.
///
/// Taken on 2026-11-30 on the development MacBook Air (M-series, four
/// performance cores, fanless), unit tests run by `scripts/run-tests.sh`:
/// the iPhone 17 simulator on iOS 27, and the Mac on macOS 27.
nonisolated enum Budget {
    /// A run fails past this multiple of its baseline.
    static let factor = 4.0
    /// Nothing is failed under this, whatever its baseline: below it a hot
    /// machine's noise is larger than any regression worth catching.
    static let floor: Duration = .milliseconds(25)

    static func baseline(_ name: String) -> Duration? {
        #if os(macOS)
        mac[name]
        #else
        iOS[name]
        #endif
    }

    static let iOS: [String: Duration] = [
        "seed 10,000 messages": .milliseconds(2_300),
        "unread counts": .milliseconds(1.2),
        "topic page (500)": .milliseconds(28),
        "unread page, all topics (500)": .milliseconds(13),
        "newest message": .milliseconds(2.2),
        "search a topic": .milliseconds(160),
        "message counts (Settings)": .milliseconds(0.5),
        "build and group 500 rows": .milliseconds(21),
        "reload both panes": .milliseconds(45),
        "load an older page": .milliseconds(55),
        "reload 4 pages (2000)": .milliseconds(63),
        "stream 10 new messages": .milliseconds(3.1),
        "open a message": .milliseconds(1.8),
        "mark 7,500 read": .milliseconds(2_400),
        // Added on 2026-12-14 with priority inboxes (#41).
        "priority inbox counts (5)": .milliseconds(4.1),
        "urgent inbox page (500)": .milliseconds(11.4),
        "urgent inbox page, muted left out (500)": .milliseconds(11.5),
        // Added on 2026-12-20 with per-topic cutoffs (#83).
        "read cutoffs, all topics": .milliseconds(2.1),
    ]
    static let mac: [String: Duration] = [
        "seed 10,000 messages": .milliseconds(1_750),
        "unread counts": .milliseconds(0.9),
        "topic page (500)": .milliseconds(24),
        "unread page, all topics (500)": .milliseconds(14),
        "newest message": .milliseconds(0.8),
        "search a topic": .milliseconds(137),
        "message counts (Settings)": .milliseconds(0.5),
        "build and group 500 rows": .milliseconds(19),
        "reload both panes": .milliseconds(46),
        "load an older page": .milliseconds(61),
        "reload 4 pages (2000)": .milliseconds(75),
        "stream 10 new messages": .milliseconds(2.7),
        "open a message": .milliseconds(1.3),
        "mark 7,500 read": .milliseconds(2_500),
        // Added on 2026-12-14 with priority inboxes (#41).
        "priority inbox counts (5)": .milliseconds(2.1),
        "urgent inbox page (500)": .milliseconds(15.4),
        "urgent inbox page, muted left out (500)": .milliseconds(15.4),
        // Added on 2026-12-20 with per-topic cutoffs (#83).
        "read cutoffs, all topics": .milliseconds(1.4),
    ]
}

nonisolated struct Results {
    private(set) var lines: [(name: String, median: Duration)] = []

    mutating func record(_ name: String, _ duration: Duration) {
        lines.append((name, duration))
    }

    /// The median of `runs` timed runs after one untimed warm-up.
    mutating func measure(_ name: String, runs: Int = 7, _ work: () async throws -> Void) async rethrows {
        let clock = ContinuousClock()
        try await work()
        var samples: [Duration] = []
        for _ in 0..<runs {
            let start = clock.now
            try await work()
            samples.append(clock.now - start)
        }
        record(name, samples.sorted()[runs / 2])
    }

    var overBudget: [String] {
        lines.compactMap { name, median in
            guard let baseline = Budget.baseline(name) else { return nil }
            let ceiling = max(baseline * Budget.factor, Budget.floor)
            guard median > ceiling else { return nil }
            return "\(name): \(Self.format(median)), over its ceiling of \(Self.format(ceiling)) (baseline \(Self.format(baseline)))"
        }
    }

    func report() {
        for (name, median) in lines {
            let baseline = Budget.baseline(name).map { "baseline \(Self.format($0))" } ?? "no baseline"
            print("[Pondping perf] \(name): \(Self.format(median)) (\(baseline))")
        }
    }

    static func format(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return seconds < 1 ? String(format: "%.1f ms", seconds * 1_000) : String(format: "%.2f s", seconds)
    }
}

// MARK: - Corpus

/// The messages: deterministic, a minute apart, a quarter of them read, and
/// every fifth one markdown, so the row builder parses as it would for a
/// topic that publishes markdown.
nonisolated enum Corpus {
    static let now = TestDate.reference

    /// The large topic, and the four beside it.
    static let largeTopicCount = 10_000
    static let otherTopicCount = 4
    static let otherTopicMessages = 250

    struct Seeded {
        let largeTopic: UUID
        /// One of the small topics, for a test to mute.
        let otherTopic: UUID
    }

    static func seed(into store: SwiftDataStore) async throws -> Seeded {
        let server = try await store.addServer(try NtfyServerURL("https://ntfy.example.com"), authKind: .none, usesRelay: true)
        let large = try await store.addSubscription(topic: "large", serverID: server.id)
        try await fill(large.id, topic: "large", count: largeTopicCount, store: store)
        var others: [UUID] = []
        for index in 0..<otherTopicCount {
            let other = try await store.addSubscription(topic: "other-\(index)", serverID: server.id)
            try await fill(other.id, topic: "other-\(index)", count: otherTopicMessages, store: store)
            others.append(other.id)
        }
        return Seeded(largeTopic: large.id, otherTopic: others[0])
    }

    /// Oldest first in 500-message batches, as a catch-up poll arrives, then
    /// the oldest quarter marked read.
    private static func fill(_ subscriptionID: UUID, topic: String, count: Int, store: SwiftDataStore) async throws {
        let messages = (0..<count).reversed().map { message(index: $0, topic: topic) }
        for start in stride(from: 0, to: messages.count, by: 500) {
            let batch = Array(messages[start..<min(start + 500, messages.count)])
            try await store.upsert(batch, subscriptionID: subscriptionID, advancesSyncMarker: true)
        }
        let read = messages.prefix(count / 4).map { MessageID(subscriptionID: subscriptionID, ntfyID: $0.id) }
        try await store.setRead(Array(read), true)
    }

    /// Index 0 is the newest. A negative index is newer than the corpus, for
    /// messages that arrive during the test.
    static func message(index: Int, topic: String) -> NtfyMessage {
        let markdown = index % 5 == 0
        return NtfyMessage(
            id: "\(topic)-\(index)",
            time: now.addingTimeInterval(Double(-index) * 60),
            topic: topic,
            title: titles[abs(index) % titles.count],
            message: markdown ? markdownBody(index) : bodies[abs(index) % bodies.count],
            priority: [3, 3, 3, 4, 5, 2][abs(index) % 6],
            tags: index % 3 == 0 ? ["warning", "backup"] : [],
            contentType: markdown ? "text/markdown" : nil
        )
    }

    private static let titles = [
        "Nightly backup finished", "Disk usage above 80 percent", "Pond pump restarted",
        "Build passed", "Certificate renews in 7 days", "Front door opened",
    ]

    private static let bodies = [
        "Everything went as expected and there is nothing to do.",
        "The sensor on the north side has not reported for twenty minutes.",
        "Two volumes were skipped because they were already up to date.",
        "The job took longer than usual but finished without errors.",
    ]

    private static func markdownBody(_ index: Int) -> String {
        """
        ## Summary \(index)

        All **3 jobs** finished. See [the log](https://ntfy.example.com/log/\(index)).

        - `postgres` dumped in 41 s
        - `photos` synced, 2 skipped
        - `mail` *unchanged*

        > The pump restarts itself after a power cut.
        """
    }
}
