//
//  SupportView.swift
//  Pondping
//

import StoreKit
import SwiftUI

/// The tip ladder, opened from the Support Pondping button in Settings (#65).
/// Pondscroll's `SupportView`, with Pondping's words.
///
/// There's deliberately no Restore button (Apple doesn't allow one for
/// consumables) and nothing here is ever promoted outside Settings. "Tip" and
/// "Support", never "Donate": charitable donations aren't allowed through
/// In-App Purchase, and the word invites a reviewer to apply that rule.
struct SupportView: View {

    let store: any TipStoring

    @Environment(\.dismiss) private var dismiss
    @Environment(\.purchase) private var purchase

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Pondping is free and always will be. If it's useful to you, a tip helps cover the yearly fee Apple charges to keep it on the store. Nothing in the app is locked behind it.")
                }
                Section {
                    ForEach(store.offers) { offer in
                        row(for: offer)
                    }
                    if let message = statusMessage {
                        Text(message)
                            .foregroundStyle(Palette.secondaryText)
                            .accessibilityIdentifier("support.status")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Support Pondping")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("support.done")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    private func row(for offer: TipOffer) -> some View {
        Button {
            Task {
                await store.purchase(offer.product) { try await purchase($0) }
            }
        } label: {
            LabeledContent(offer.displayName) {
                if store.purchasing == offer.product {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(offer.displayPrice)
                }
            }
        }
        // All of them, not just this one: a second sheet on top of the first
        // would only ever be a mistake.
        .disabled(store.purchasing != nil)
        .accessibilityIdentifier("support.tip.\(offer.product)")
    }

    private var statusMessage: String? {
        switch store.status {
        case .thanked: "Thank you for the tip."
        case .awaitingApproval: "Waiting for approval."
        case .failed: "The tip didn't go through."
        case nil: nil
        }
    }
}
