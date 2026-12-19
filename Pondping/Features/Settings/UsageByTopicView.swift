//
//  UsageByTopicView.swift
//  Pondping
//

import SwiftUI

/// Usage by Topic (#11), on a page of its own (#63) so Settings stays short
/// however many topics someone subscribes to. Pushed from the Usage section
/// rather than shown as a sheet like Acknowledgements: it's a list you go into
/// and back out of.
///
/// It measures when it appears, every time. That keeps it in step after
/// Delete All Read Now on the page below without passing anything down, and
/// Settings no longer counts every topic's messages just to open.
struct UsageByTopicView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    /// `nil` until the first measurement, so the page doesn't flash empty.
    @State private var usage: [TopicStorageUsage]?

    var body: some View {
        #if os(macOS)
        // The Settings window centres its toolbar, so the system's back arrow
        // sat alone in the middle of the title bar, looking stray (#63). The
        // page draws its own, at the top left, named for where it goes.
        VStack(alignment: .leading, spacing: 0) {
            Button {
                dismiss()
            } label: {
                Label("Settings", systemImage: "chevron.left")
            }
            .keyboardShortcut("[", modifiers: .command)
            .accessibilityIdentifier("settings.usage.back")
            .padding([.top, .horizontal], Spacing.medium)
            form
        }
        .navigationBarBackButtonHidden()
        #else
        form
        #endif
    }

    private var form: some View {
        Form {
            if let usage {
                Section {
                    ForEach(usage) { topic in
                        row(topic)
                    }
                } footer: {
                    Text("Messages are counted. Attachments are the files downloaded to this device.")
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Usage by Topic")
        .accessibilityIdentifier("settings.usage.page")
        .task {
            usage = await TopicStorageUsage.load(
                subscriptions: environment.store,
                messages: environment.store,
                files: environment.attachments.files
            )
        }
    }

    private func row(_ topic: TopicStorageUsage) -> some View {
        LabeledContent {
            Text(topic.summary)
                .monospacedDigit()
                .foregroundStyle(Palette.secondaryText)
        } label: {
            Text(topic.title)
            Text(topic.host)
        }
        // One label with everything in it. A combined row put the summary in
        // `label` on iOS and dropped it on the Mac, where the row is a plain
        // element and AppKit doesn't expose `accessibilityValue` on those.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(topic.title), \(topic.host), \(topic.summary)")
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("settings.usage.topic.\(topic.title)")
    }
}
