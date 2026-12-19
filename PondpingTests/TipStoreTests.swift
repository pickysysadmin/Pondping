//
//  TipStoreTests.swift
//  PondpingTests
//

import Foundation
import StoreKit
import StoreKitTest
import Testing
@testable import Pondping

/// The real `TipStore` against a local StoreKit (#65). Pondscroll's
/// `TipStoreTests`, with Pondping's IDs.
///
/// Serialized because `SKTestSession` changes process-wide StoreKit state.
///
/// What each piece stands in for, all measured on the iOS 27 simulator:
///
/// - **`SKTestSession.buyProduct`, not `Product.purchase()`.** `purchase()` puts
///   up a real "Sign in to Apple Account" alert even with `disableDialogs` set,
///   and nothing can answer it. The time limit is there so a repeat of that
///   fails instead of wedging the run.
/// - **A recorded `finish`, not `Transaction.unfinished`.** The same purchase
///   read as unfinished in one test and finished in another, so an empty list
///   proves nothing.
/// - **A stream for `updates`.** `buyProduct` and refunds never reach
///   `Transaction.updates`, and `buyProduct` ignores `askToBuyEnabled` and
///   `failTransactionsEnabled`, so the session can't drive these paths.
///
/// The transactions themselves are still real ones from the session. Real
/// `Transaction.updates` and the purchase sheet are checked by hand: see
/// `docs/notes/44-tip-jar.md`.
@MainActor
@Suite("Tip store", .serialized, .timeLimit(.minutes(1)))
struct TipStoreTests {

    /// A `TipStore` whose finishes are counted and whose listener is fed by hand.
    private final class Harness {
        let session: SKTestSession
        let store: TipStore
        let updates: AsyncStream<VerificationResult<Transaction>>.Continuation
        private let finishes: Finishes

        @MainActor
        final class Finishes {
            var count = 0
        }

        var finishCount: Int { finishes.count }

        init() async throws {
            let url = try TipStoreTests.configurationURL
            session = try SKTestSession(contentsOf: url)
            session.disableDialogs = true
            session.clearTransactions()

            let (stream, continuation) = AsyncStream.makeStream(of: VerificationResult<Transaction>.self)
            let finishes = Finishes()
            self.updates = continuation
            self.finishes = finishes
            // Counted and then really finished: the session refuses a second purchase
            // of a consumable while the first one is unfinished.
            store = TipStore(updates: stream, finish: { transaction in
                finishes.count += 1
                await transaction.finish()
            })
            await store.loadOffers()
        }

        func buy(_ tip: TipProduct = .small) async throws -> Transaction {
            try await session.buyProduct(identifier: tip.rawValue, options: [])
        }

        /// Stands in for `PurchaseAction`, which only exists inside a view.
        var buying: TipPurchaseAction {
            { [session] product in
                .success(.verified(try await session.buyProduct(identifier: product.id, options: [])))
            }
        }

        deinit { updates.finish() }
    }

    fileprivate static var configurationURL: URL {
        get throws {
            try #require(
                Fixture.bundle.url(forResource: "Pondping", withExtension: "storekit"),
                "Pondping.storekit must be in the test bundle"
            )
        }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: - The ladder

    @Test("The product IDs are exactly the ones in App Store Connect")
    func productIDsArePinned() {
        #expect(TipProduct.allCases.map(\.rawValue) == [
            "pondping.tip.small",
            "pondping.tip.medium",
            "pondping.tip.large",
            "pondping.tip.generous",
            "pondping.tip.humongous"
        ])
    }

    @Test("The StoreKit configuration sells exactly the ladder, as consumables")
    func configurationMatchesTheLadder() throws {
        let data = try Data(contentsOf: Self.configurationURL)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let products = try #require(root["products"] as? [[String: Any]])

        #expect(products.compactMap { $0["productID"] as? String } == TipProduct.allCases.map(\.rawValue))
        #expect(products.allSatisfy { $0["type"] as? String == "Consumable" })
    }

    @Test("Offers come back in ladder order with the store's own price")
    func offersFollowTheLadder() async throws {
        let harness = try await Harness()

        #expect(harness.store.offers.map(\.product) == TipProduct.allCases)
        #expect(harness.store.offers.allSatisfy { !$0.displayName.isEmpty && !$0.displayPrice.isEmpty })
    }

    // MARK: - Staying invisible

    @Test("IDs the store doesn't know about come back empty, not as an error")
    func unknownIDsAreEmpty() async throws {
        let harness = try await Harness()

        let products = try await Product.products(for: ["pondping.tip.notareal.product"])

        #expect(products.isEmpty)
        _ = harness
    }

    @Test("A load that throws leaves no offers, and a later load still works")
    func failedLoadRetries() async throws {
        let session = try SKTestSession(contentsOf: Self.configurationURL)
        try await session.setSimulatedError(
            .generic(.networkError(URLError(.notConnectedToInternet))),
            forAPI: .loadProducts
        )
        let store = TipStore()

        await store.loadOffers()
        #expect(store.offers.isEmpty)

        try await session.setSimulatedError(nil, forAPI: .loadProducts)
        await store.loadOffers()
        #expect(store.offers.count == TipProduct.allCases.count)
    }

    // MARK: - Purchasing

    @Test("A successful tip is finished and thanked for, and can be repeated")
    func successFinishesAndThanks() async throws {
        let harness = try await Harness()

        await harness.store.purchase(.small, using: harness.buying)
        #expect(harness.store.status == .thanked)
        #expect(harness.store.purchasing == nil)
        #expect(harness.finishCount == 1)

        await harness.store.purchase(.small, using: harness.buying)
        #expect(harness.store.status == .thanked)
        #expect(harness.finishCount == 2)
    }

    @Test("A purchase that throws finishes nothing and says so")
    func failureThanksNobody() async throws {
        let harness = try await Harness()

        await harness.store.purchase(.medium) { _ in
            throw StoreKitError.networkError(URLError(.notConnectedToInternet))
        }

        #expect(harness.store.status == .failed)
        #expect(harness.store.purchasing == nil)
        #expect(harness.finishCount == 0)
    }

    @Test("Cancelling leaves no state behind, however StoreKit reports it")
    func cancelLeavesNoState() async throws {
        let harness = try await Harness()

        await harness.store.purchase(.large) { _ in .userCancelled }
        #expect(harness.store.status == nil)
        #expect(harness.store.purchasing == nil)

        await harness.store.purchase(.large) { _ in throw StoreKitError.userCancelled }
        #expect(harness.store.status == nil)
        #expect(harness.finishCount == 0)
    }

    @Test("Cancelling clears an earlier thank-you")
    func cancelClearsThanks() async throws {
        let harness = try await Harness()
        await harness.store.purchase(.small, using: harness.buying)
        #expect(harness.store.status == .thanked)

        await harness.store.purchase(.small) { _ in .userCancelled }

        #expect(harness.store.status == nil)
    }

    @Test("A transaction that fails verification isn't finished or thanked for")
    func unverifiedIsDiscarded() async throws {
        let harness = try await Harness()
        let session = harness.session

        await harness.store.purchase(.small) { product in
            let transaction = try await session.buyProduct(identifier: product.id, options: [])
            return .success(.unverified(transaction, .invalidSignature))
        }

        #expect(harness.store.status == .failed)
        #expect(harness.finishCount == 0)
    }

    @Test("A tip that was never loaded does nothing")
    func unknownTipIsIgnored() async throws {
        let real = TipStore(
            updates: AsyncStream<VerificationResult<Transaction>> { _ in },
            finish: { _ in Issue.record("Nothing was bought") }
        )
        await real.purchase(.small) { _ in
            Issue.record("Nothing should have started")
            return .userCancelled
        }
        #expect(real.status == nil)
    }

    // MARK: - The listener

    @Test("An Ask to Buy approval arriving later is finished and thanked for")
    func approvalArrivesThroughTheListener() async throws {
        let harness = try await Harness()

        await harness.store.purchase(.generous) { _ in .pending }
        #expect(harness.store.status == .awaitingApproval)
        #expect(harness.finishCount == 0)

        harness.updates.yield(.verified(try await harness.buy(.generous)))

        // Waits on the status, not the count. `settle` sets `.thanked` only
        // after `finish` returns, so waiting for the count could catch the gap
        // between the two, and on 2026-11-21 it did. Once the status is set,
        // the finish has already happened.
        #expect(await waitUntil { harness.store.status == .thanked })
        #expect(harness.finishCount == 1)
    }

    @Test("The listener discards a transaction that fails verification, silently")
    func listenerDiscardsUnverified() async throws {
        let harness = try await Harness()
        let transaction = try await harness.buy()

        harness.updates.yield(.unverified(transaction, .invalidSignature))
        // Nothing observable happens for the bad one, so a good one marks when
        // the listener has got past it. Status is set after the finish, and
        // only the good one can set it, so by then the count is settled.
        harness.updates.yield(.verified(transaction))

        #expect(await waitUntil { harness.store.status == .thanked })
        #expect(harness.finishCount == 1)
    }

    // MARK: - Where the store comes from

    @Test("The test host never gets the real store")
    func environmentUsesTheFake() throws {
        // Its own defaults, so building it doesn't wipe the host's scratch
        // suite the way a default environment would.
        let defaults = try #require(UserDefaults(suiteName: "ca.pickysysadmin.Pondping.tipStoreTests"))
        #expect(AppEnvironment(location: .inMemory, defaults: defaults).tips is FakeTipStore)
    }

    @Test("The fake sells nothing unless a UI test asks")
    func fakeIsEmptyByDefault() async {
        let store = FakeTipStore()
        await store.loadOffers()
        #expect(store.offers.isEmpty)

        let stocked = FakeTipStore(offers: FakeTipStore.sampleOffers)
        await stocked.loadOffers()
        #expect(stocked.offers.map(\.product) == TipProduct.allCases)
    }
}
