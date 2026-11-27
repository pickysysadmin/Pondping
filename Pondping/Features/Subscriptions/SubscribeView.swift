//
//  SubscribeView.swift
//  Pondping
//

import SwiftUI

/// Subscribes to a topic on one of the added servers (#6), with an optional
/// local name (ntfy-ios PR 50) and a random-name suggestion.
struct SubscribeView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    /// The server to preselect, when the sheet was opened from its section.
    let initialServerID: UUID?

    @State private var servers: [ServerSnapshot] = []
    @State private var serverID: UUID?
    @State private var topic = ""
    @State private var displayName = ""
    @State private var isWorking = false
    @State private var errorMessage: String?

    private var trimmedTopic: String { topic.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool {
        !isWorking && serverID != nil && NtfyTopic.isValid(trimmedTopic)
    }

    var body: some View {
        NavigationStack {
            Form {
                if servers.count > 1 {
                    Section("Server") {
                        Picker("Server", selection: $serverID) {
                            ForEach(servers) { server in
                                Text(Self.host(server)).tag(Optional(server.id))
                            }
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("subscribe.server")
                    }
                }

                Section {
                    TextField("Topic", text: $topic, prompt: Text("Topic name"))
                        .labelsHidden()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("subscribe.topic")
                    Button("Suggest a Random Name") {
                        topic = SubscriptionManager.randomTopicName()
                    }
                    .accessibilityIdentifier("subscribe.random")
                } header: {
                    Text("Topic")
                } footer: {
                    // The privacy tip #6 asks for. Why it matters is in
                    // `SubscriptionManager.randomTopicName`.
                    Text("Anyone who can guess a topic's name can read it on a server without access control, and the push relay sees a hash that a guessable name can be recovered from. A random name keeps both private.")
                }

                Section {
                    TextField("Display name", text: $displayName, prompt: Text("Optional"))
                        .labelsHidden()
                        .accessibilityIdentifier("subscribe.displayName")
                } header: {
                    Text("Display Name")
                } footer: {
                    Text("Shown in the sidebar instead of the topic. It stays on this device.")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("subscribe.error")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Subscribe")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("subscribe.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Subscribe") { Task { await subscribe() } }
                            .disabled(!canSubmit)
                            .accessibilityIdentifier("subscribe.submit")
                    }
                }
            }
            .onChange(of: topic) { errorMessage = nil }
            .task {
                servers = (try? await environment.store.servers()) ?? []
                serverID = initialServerID.flatMap { id in servers.first { $0.id == id }?.id } ?? servers.first?.id
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 420)
        #endif
    }

    private static func host(_ server: ServerSnapshot) -> String {
        (try? NtfyServerURL(server.baseURL))?.displayName ?? server.baseURL
    }

    private func subscribe() async {
        guard let serverID else { return }
        isWorking = true
        defer { isWorking = false }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await environment.subscriptionManager.subscribe(
                topic: trimmedTopic,
                serverID: serverID,
                displayName: name.isEmpty ? nil : name
            )
            dismiss()
        } catch let problem as SyncProblem {
            errorMessage = problem.detail
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Renames a topic locally (ntfy-ios PR 50). An empty name goes back to the
/// topic.
struct RenameTopicView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    let subscriptionID: UUID

    @State private var name = ""
    @State private var topic = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Display name", text: $name, prompt: Text(topic))
                        .labelsHidden()
                        .accessibilityIdentifier("rename.name")
                } footer: {
                    Text("Leave it empty to show the topic name, \(topic).")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Rename Topic")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            try? await environment.subscriptionManager.rename(subscriptionID: subscriptionID, to: name)
                            dismiss()
                        }
                    }
                    .accessibilityIdentifier("rename.save")
                }
            }
            .task {
                guard let subscription = try? await environment.store.subscription(id: subscriptionID) else { return }
                topic = subscription.topic
                name = subscription.customDisplayName ?? ""
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 200)
        #endif
    }
}
