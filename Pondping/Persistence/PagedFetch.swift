//
//  PagedFetch.swift
//  Pondping
//

import Foundation
import SwiftData

nonisolated extension ModelContext {

    /// The most rows one page holds.
    static let defaultPageSize = 1_000

    /// Hands `body` every row matching `predicate`, a page at a time, so work
    /// on many rows never holds them all, or saves them all at once (#117).
    ///
    /// Use this for any fetch a server can make grow. `scripts/check-fetch-rules.sh`
    /// fails on one that has no limit, isn't here, and doesn't say why it's bounded.
    ///
    /// **Pages follow `persistentModelID`, not an offset.** Each starts after
    /// the last row of the one before. So rows can stop matching, or be deleted
    /// by `body` or the other process, without a page skipping or repeating
    /// one. No other key is unique: two topics can hold the same time and
    /// ntfy id, because the server picks both. The order means nothing to a
    /// reader, so a fetch that needs one (search) pages by hand.
    ///
    /// **What `body` changed is saved after each page.** The time a save takes
    /// grows faster than its rows: 50,000 in one took a minute. If the app
    /// stops between pages, the pages so far stay done, so `body` must leave
    /// each page complete in itself.
    ///
    /// **A cancelled task stops between pages**, with `CancellationError` and
    /// nothing unsaved. A caller that collected something must not take it for
    /// the whole. `finishesIfCancelled` is for work that's worse half done.
    ///
    /// - Parameter properties: the columns `body` reads. Leave it empty for
    ///   whole rows, bodies included.
    /// - Returns: the most rows any page held, so a test can tell the pages
    ///   are still there.
    @discardableResult
    func forEachPage<Model: PersistentModel>(
        matching predicate: Predicate<Model>,
        fetching properties: [PartialKeyPath<Model>] = [],
        size: Int = ModelContext.defaultPageSize,
        finishesIfCancelled: Bool = false,
        _ body: ([Model]) throws -> Void
    ) throws -> Int {
        let size = max(size, 1)
        // Pending changes would be merged into a page in memory, where its
        // order and its limit aren't the store's.
        if hasChanges { try save() }
        var page = FetchDescriptor<Model>(predicate: predicate, sortBy: [SortDescriptor(\.persistentModelID)])
        page.fetchLimit = size
        page.propertiesToFetch = properties
        var largest = 0
        while true {
            if !finishesIfCancelled { try Task.checkCancellation() }
            let rows = try fetch(page)
            guard let last = rows.last?.persistentModelID else { return largest }
            largest = max(largest, rows.count)
            try body(rows)
            if hasChanges { try save() }
            guard rows.count == size else { return largest }
            page.predicate = #Predicate<Model> { predicate.evaluate($0) && $0.persistentModelID > last }
        }
    }
}
