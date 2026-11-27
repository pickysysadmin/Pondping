//
//  SettingsView.swift
//  Pondping
//

import SwiftUI

/// The settings pane. A sheet on iOS and iPadOS, and the `Settings` scene on
/// macOS (⌘,), as in Pondscroll.
///
/// The message order arrived with #8. Appearance arrives with #9, attachments with
/// #10, retention with #11, and Acknowledgements (with the ntfy-ios MIT
/// notice) before release.
struct SettingsView: View {

    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        @Bindable var messagePreferences = environment.messagePreferences

        Form {
            Section {
                Picker("Message Order", selection: $messagePreferences.order) {
                    ForEach(MessageOrder.allCases, id: \.self) { order in
                        Text(order.title).tag(order)
                    }
                }
                .accessibilityIdentifier("settings.messageOrder")
            } header: {
                Text("Reading")
            } footer: {
                Text("Oldest first reads a topic from the top down, like a thread. Either way, a topic opens where you stopped reading.")
            }

            Section("About") {
                LabeledContent("App", value: AppInfo.name)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .accessibilityIdentifier("settings.root")
    }
}

/// `SettingsView` wrapped for presentation as a sheet, with its own stack for
/// the title and a Done button. Copied from Pondscroll's `SettingsSheet`.
struct SettingsSheet: View {

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SettingsView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .accessibilityIdentifier("settings.done")
                    }
                }
        }
    }
}
