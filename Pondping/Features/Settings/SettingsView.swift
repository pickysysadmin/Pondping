//
//  SettingsView.swift
//  Pondping
//

import SwiftUI

/// The settings pane. A sheet on iOS and iPadOS, and the `Settings` scene on
/// macOS (⌘,), as in Pondscroll.
///
/// Only the shell for now (#5). Appearance arrives with #9, attachments with
/// #10, retention with #11, and Acknowledgements (with the ntfy-ios MIT
/// notice) before release.
struct SettingsView: View {

    var body: some View {
        Form {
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
