//
//  TipProduct.swift
//  Pondping
//

import Foundation

/// The tip ladder, and the only place in the app that names a raw product ID
/// (#65). Pondscroll's, with Pondping's IDs.
///
/// **The raw values are permanent.** Once App Store Connect has approved a
/// product its ID can never change or be reused, so a typo here costs that ID
/// for the life of the account. They have to match `Pondping.storekit` and App
/// Store Connect exactly; `TipStoreTests` pins the first of those.
///
/// Declaration order is display order. StoreKit doesn't promise to return
/// products in the order they were asked for.
///
/// No prices live here or anywhere else in the code: they come from
/// `Product.displayPrice`, in the viewer's own currency. See
/// `docs/notes/44-tip-jar.md`.
nonisolated enum TipProduct: String, CaseIterable, Sendable {
    case small = "pondping.tip.small"
    case medium = "pondping.tip.medium"
    case large = "pondping.tip.large"
    case generous = "pondping.tip.generous"
    case humongous = "pondping.tip.humongous"
}
