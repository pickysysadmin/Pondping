//
//  PushSetupView.swift
//  Pondping
//

import SwiftUI

/// Instant push for one server (#13): how it works, the `server.yml` lines
/// its admin adds, and the push health check.
///
/// Shown after Add Server adds a self-hosted server, and from each server's
/// row in Settings. The container supplies the Done button.
struct PushSetupView: View {

    private static let checkFooter = "Publishes one message to a throwaway topic on your server and waits for its push. Your topics aren't touched."

    @Environment(AppEnvironment.self) private var environment

    let server: ServerSnapshot

    /// This screen's last check, including the ones that reached no verdict
    /// (a refused publish, notifications off), which the store doesn't keep.
    @State private var result: PushHealthCheck.Result?
    @State private var didCopy = false

    private var isRunning: Bool {
        environment.pushCheck.runningServerID == server.id
    }

    private var snippet: String {
        Self.snippet(baseURL: server.baseURL, relayURL: environment.settings.relayURL)
    }

    var body: some View {
        Form {
            Section {
                Text("When a message arrives, your server sends the Pondping relay a fingerprint of the topic and the message's ID. The relay wakes this device, and Pondping fetches the message from your server itself. The relay never sees what the message says.")
                    .foregroundStyle(Palette.secondaryText)
            } header: {
                Text("How It Works")
            }

            Section {
                Text(snippet)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("pushSetup.snippet")
                Button(didCopy ? "Copied" : "Copy") {
                    Clipboard.copy(snippet)
                    didCopy = true
                }
                .accessibilityIdentifier("pushSetup.copy")
            } header: {
                Text("Server Setup")
            } footer: {
                Text("Your server's admin adds these lines to server.yml and restarts ntfy. base-url must be exactly the address you added in Pondping, or pushes never arrive. Only upstream-base-url is new.")
            }

            Section {
                Button {
                    Task { result = await environment.pushCheck.run(server: server) }
                } label: {
                    HStack {
                        Text("Check Instant Push")
                        Spacer()
                        if isRunning { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(isRunning)
                .accessibilityIdentifier("pushSetup.check")

                if let result {
                    resultView(result)
                }
            } header: {
                Text("Check")
            } footer: {
                Text(Self.checkFooter)
                    // Named for the Mac audit's pixel-checked list (#22).
                    // Labelled explicitly: AppKit reports an empty label for a
                    // `Text` that carries only an identifier (#5).
                    .accessibilityLabel(Self.checkFooter)
                    .accessibilityIdentifier("pushSetup.checkFooter")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Instant Push")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            if result == nil { result = environment.pushCheck.result(for: server.id) }
        }
    }

    private func resultView(_ result: PushHealthCheck.Result) -> some View {
        let isWorking = result.outcome == .working
        return Label {
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text(result.outcome.summary).font(.headline)
                Text(result.outcome.advice)
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .textSelection(.enabled)
                if let detail = result.detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(Palette.secondaryText)
                }
                Text("Checked \(result.checkedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote)
                    .foregroundStyle(Palette.tertiaryText)
            }
        } icon: {
            Image(systemName: isWorking ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(isWorking ? .green : .orange)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("pushSetup.result")
    }

    /// The lines for `server.yml`. `base-url` is the address as Pondping
    /// stored it, which is what it hashes (`server-setup.md`).
    nonisolated static func snippet(baseURL: String, relayURL: URL) -> String {
        var relay = relayURL.absoluteString
        if relay.hasSuffix("/") { relay.removeLast() }
        return """
        base-url: "\(baseURL)"
        upstream-base-url: "\(relay)"
        """
    }
}

/// `PushSetupView` as a sheet of its own, from a server's row in Settings.
struct PushSetupSheet: View {

    @Environment(\.dismiss) private var dismiss
    let server: ServerSnapshot

    var body: some View {
        NavigationStack {
            PushSetupView(server: server)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .accessibilityIdentifier("pushSetup.done")
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }
}
