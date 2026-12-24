//
//  SubscribeView.swift
//  Pondping
//

import SwiftUI

/// Subscribes to a topic on one of the added servers (#6), with an optional
/// local name (ntfy-ios PR 50) and a random-name suggestion.
///
/// A topic link (#14) fills it in, either handed over by `RootView` or
/// pasted here. Either way the reader still taps Subscribe: a link never
/// subscribes by itself (`LinkDestination`).
struct SubscribeView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    /// The server to preselect, when the sheet was opened from its section.
    let initialServerID: UUID?
    /// The link that opened the sheet, to fill in the topic and name.
    var link: NtfyLink?
    /// Set when this is the step after Add Server (#14), pushed onto that
    /// sheet's stack. `dismiss` there would only pop back to the saved
    /// server's form, so the sheet's own close is passed in, and the view
    /// skips its own `NavigationStack`.
    var close: (() -> Void)?
    /// Takes a pasted link to a server that isn't added yet, so `RootView`
    /// can swap this sheet for Add Server with the link in hand.
    var addServerForLink: ((NtfyLink) -> Void)?

    @State private var servers: [ServerSnapshot] = []
    @State private var serverID: UUID?
    @State private var topic = ""
    @State private var displayName = ""
    @State private var isWorking = false
    /// The subscribe under way, so Cancel can stop it (F-84908525a8).
    @State private var work: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var pasteMessage: String?

    private var trimmedTopic: String { topic.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool {
        !isWorking && serverID != nil && NtfyTopic.isValid(trimmedTopic)
    }

    var body: some View {
        if close != nil {
            form
        } else {
            NavigationStack { form }
                #if os(macOS)
                .frame(minWidth: 440, minHeight: 420)
                #endif
        }
    }

    private var form: some View {
        Form {
            Section {
                PasteButton(payloadType: String.self) { strings in
                    usePasted(strings.first ?? "")
                }
                .accessibilityIdentifier("subscribe.paste")
                if let pasteMessage {
                    Label(pasteMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("subscribe.pasteError")
                }
            } header: {
                Text("Link")
            } footer: {
                // Verbatim (#17): as a localized key the example URL became a
                // live link to ntfy.example.com, which the Mac's audit reported
                // as a link with no human-readable label.
                Text(verbatim: "Paste a topic link, such as ntfy://ntfy.example.com/mytopic or https://ntfy.example.com/mytopic, to fill in the fields below.")
            }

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
                Button("Cancel") {
                    work?.cancel()
                    finish()
                }
                .accessibilityIdentifier("subscribe.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                if isWorking {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Subscribe") { work = Task { await subscribe() } }
                        .disabled(!canSubmit)
                        // A message's link can open this under the pointer (#135).
                        .ignoresArrivingClicks()
                        .accessibilityIdentifier("subscribe.submit")
                }
            }
        }
        .onChange(of: topic) { errorMessage = nil }
        .onDisappear { work?.cancel() }
        .task {
            servers = (try? await environment.store.servers()) ?? []
            serverID = initialServerID.flatMap { id in servers.first { $0.id == id }?.id } ?? servers.first?.id
            if let link { fill(from: link) }
        }
    }

    private func finish() {
        if let close { close() } else { dismiss() }
    }

    private func fill(from link: NtfyLink) {
        topic = link.topic
        // A link without a name leaves one the reader typed alone.
        if let name = link.displayName { displayName = name.text }
    }

    /// A pasted link fills the fields for a server that's added, and hands
    /// over to Add Server for one that isn't (#14).
    private func usePasted(_ text: String) {
        let link: NtfyLink
        do {
            link = try NtfyLink(parsing: text)
        } catch {
            pasteMessage = error.message
            return
        }
        pasteMessage = nil
        if let server = servers.first(where: { (try? NtfyServerURL($0.baseURL)) == link.server }) {
            serverID = server.id
            fill(from: link)
        } else if let addServerForLink {
            addServerForLink(link)
        } else {
            pasteMessage = "Add \(link.server.displayName) as a server first, then subscribe to \(link.topic)."
        }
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
            finish()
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
                name = subscription.customDisplayName?.text ?? ""
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 200)
        #endif
    }
}
