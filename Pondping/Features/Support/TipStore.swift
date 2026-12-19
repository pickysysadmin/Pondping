//
//  TipStore.swift
//  Pondping
//

import Foundation
import Observation
import StoreKit

/// One row of the tip ladder, as the store currently sells it.
nonisolated struct TipOffer: Identifiable, Equatable, Sendable {
    let product: TipProduct
    let displayName: String
    /// Already localised, in the viewer's own currency. Never build this by hand.
    let displayPrice: String

    var id: TipProduct { product }
}

/// The one line the support screen says about the last purchase.
///
/// Held in memory and nowhere else (#65). A tip unlocks nothing, so there is
/// no state worth keeping, and it never goes into `AppSettings` or the App
/// Group: a thank-you that outlived the moment would read as tracking.
nonisolated enum TipStatus: Equatable, Sendable {
    case thanked
    /// Ask to Buy. The result arrives through `Transaction.updates`, if at all.
    case awaitingApproval
    case failed
}

/// Starts a purchase. The view supplies SwiftUI's `PurchaseAction`, which puts
/// the confirmation UI by the right scene. Tests supply `SKTestSession.buyProduct`.
typealias TipPurchaseAction = @MainActor (Product) async throws -> Product.PurchaseResult

@MainActor
protocol TipStoring: AnyObject {
    /// Empty means no way in at all: Settings hides the Support Pondping button.
    var offers: [TipOffer] { get }
    var purchasing: TipProduct? { get }
    var status: TipStatus? { get }

    func loadOffers() async
    func purchase(_ tip: TipProduct, using action: @escaping TipPurchaseAction) async
}

/// The real store, on StoreKit 2 (#65). Pondscroll's `TipStore`, unchanged
/// apart from names.
///
/// StoreKit verifies transactions on the device, so there is no server of
/// ours, no receipt check, and nothing for `Networking/` to do. The only thing
/// that leaves the device is StoreKit's own request to the App Store for the
/// five product IDs, which Eric approved on #65.
///
/// **Consumables must be finished.** An unfinished one is redelivered on every
/// launch, so every verified transaction is finished on both the purchase path
/// and the listener path. An unverified one is neither finished nor thanked for.
@MainActor
@Observable
final class TipStore: TipStoring {

    private(set) var offers: [TipOffer] = []
    private(set) var purchasing: TipProduct?
    private(set) var status: TipStatus?

    @ObservationIgnored private var products: [TipProduct: Product] = [:]
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private let finish: @MainActor (Transaction) async -> Void

    /// Starts listening straight away, not when Settings opens. StoreKit hands
    /// over unfinished transactions once, just after launch, and an Ask to Buy
    /// approval can arrive days later, whatever screen the app is on.
    ///
    /// The app takes the defaults. Tests replace both because `SKTestSession`
    /// can't exercise them: its purchases never reach `Transaction.updates`, and
    /// `Transaction.unfinished` gives inconsistent answers from one session to
    /// the next, so it can't show whether a transaction was finished.
    init<Updates: AsyncSequence & Sendable>(
        updates: Updates = Transaction.updates,
        finish: @escaping @MainActor (Transaction) async -> Void = { await $0.finish() }
    ) where Updates.Element == VerificationResult<Transaction>, Updates.Failure == Never {
        self.finish = finish
        listener = Task(priority: .background) { [weak self] in
            for await update in updates {
                await self?.settle(update)
            }
        }
    }

    isolated deinit {
        listener?.cancel()
    }

    /// Asks StoreKit what's on sale.
    ///
    /// Unknown IDs come back as an empty array, and being offline can throw.
    /// Both mean "no button", which is what keeps this feature invisible until
    /// the products are live. A failure isn't remembered, so the next time
    /// Settings appears tries again.
    func loadOffers() async {
        guard offers.isEmpty else { return }
        let identifiers = TipProduct.allCases.map(\.rawValue)
        guard let loaded = try? await Product.products(for: identifiers) else { return }

        var found: [TipProduct: Product] = [:]
        for product in loaded {
            if let tip = TipProduct(rawValue: product.id) {
                found[tip] = product
            }
        }
        products = found
        offers = TipProduct.allCases.compactMap { tip in
            found[tip].map {
                TipOffer(product: tip, displayName: $0.displayName, displayPrice: $0.displayPrice)
            }
        }
    }

    func purchase(_ tip: TipProduct, using action: @escaping TipPurchaseAction) async {
        guard purchasing == nil, let product = products[tip] else { return }
        purchasing = tip
        status = nil
        defer { purchasing = nil }

        do {
            switch try await action(product) {
            case .success(let result):
                if await !settle(result) {
                    status = .failed
                }
            case .pending:
                status = .awaitingApproval
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch StoreKitError.userCancelled {
            // Backing out of the sheet isn't a failure, however it's reported.
        } catch {
            status = .failed
        }
    }

    /// Finishes a verified transaction and thanks for it, unless it's a refund
    /// arriving through the listener. Returns false if verification failed.
    @discardableResult
    private func settle(_ result: VerificationResult<Transaction>) async -> Bool {
        guard case .verified(let transaction) = result else { return false }
        await finish(transaction)
        if transaction.revocationDate == nil {
            status = .thanked
        }
        return true
    }
}

/// Stands in for StoreKit in both kinds of test.
///
/// The unit suite gets an empty one because it hosts the app, and a real
/// `TipStore` in every `AppEnvironment` would run a listener that could finish
/// transactions belonging to another test. UI tests must never reach StoreKit,
/// so they get this too, with offers only if they ask for them.
@MainActor
@Observable
final class FakeTipStore: TipStoring {

    /// Plainly not real prices, so they can't be mistaken for a live store.
    static let sampleOffers = TipProduct.allCases.map {
        TipOffer(product: $0, displayName: "Test \($0)", displayPrice: "Test Price")
    }

    private(set) var offers: [TipOffer] = []
    private(set) var purchasing: TipProduct?
    private(set) var status: TipStatus?

    @ObservationIgnored private let availableOffers: [TipOffer]

    init(offers: [TipOffer] = []) {
        availableOffers = offers
    }

    func loadOffers() async {
        offers = availableOffers
    }

    func purchase(_ tip: TipProduct, using action: @escaping TipPurchaseAction) async {
        status = .thanked
    }
}
