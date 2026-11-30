//
//  AcknowledgementsView.swift
//  Pondping
//

import SwiftUI

/// Credits and licence notices for what Pondping borrows (#9). Pondscroll's
/// `AcknowledgementsView`, with Pondping's entries.
///
/// The MIT licence asks for its notice in "all copies or substantial portions
/// of the Software", and an App Store build is a copy, so the full text ships
/// here rather than only in the repository. Add an entry whenever logic from
/// ntfy-ios or anything else is borrowed (CLAUDE.md).
struct AcknowledgementsView: View {

    @Environment(\.dismiss) private var dismiss

    nonisolated struct Credit: Identifiable, Sendable {
        let name: String
        let note: String
        let copyright: String
        var id: String { name }
    }

    nonisolated static let credits: [Credit] = [
        Credit(
            name: "ntfy-ios",
            note: "The official ntfy app for iOS. Pondping borrows logic from it, and from its pull requests for unread counts, renaming, ntfy:// links and QR codes, kept attachments, critical alerts, sorting and search.",
            copyright: "Copyright (c) 2022 Copephobia"
        ),
        Credit(
            name: "gemoji",
            note: "The emoji alias table that turns ntfy tags such as “warning” into emoji, as ntfy-ios ships it.",
            copyright: "Copyright (c) 2019 GitHub, Inc."
        ),
    ]

    nonisolated static let mitLicense = """
        Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

        The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
        """

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.section) {
                    ForEach(Self.credits) { credit in
                        VStack(alignment: .leading, spacing: Spacing.small) {
                            Text(credit.name)
                                .font(.headline)
                            Text(credit.note)
                                .font(.subheadline)
                            Text("\(credit.copyright). Used under the MIT License.")
                                .font(.subheadline)
                                .foregroundStyle(Palette.secondaryText)
                        }
                        .accessibilityIdentifier("acknowledgements.\(credit.name)")
                    }

                    VStack(alignment: .leading, spacing: Spacing.small) {
                        Text("MIT License")
                            .font(.headline)
                        Text(Self.mitLicense)
                            .font(.footnote)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Acknowledgements")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("acknowledgements.done")
                }
            }
        }
        .accessibilityIdentifier("acknowledgements.root")
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        #endif
    }
}
