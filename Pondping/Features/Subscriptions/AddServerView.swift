//
//  AddServerView.swift
//  Pondping
//

import SwiftUI

/// Adds an ntfy server (#6): its address, an optional sign-in, and a
/// connection test. Adapted from Pondscroll's `AccountView`.
///
/// **Add always tests first**, whether or not Test Connection was pressed.
/// A server saved untested would only show what's wrong with it later, as a
/// red sidebar header, away from the fields that fix it.
///
/// A self-hosted server goes on to Instant Push (#13), with the `server.yml`
/// lines and the push check, because that's the moment its admin needs them.
/// ntfy.sh has no push to set up, so it closes straight away.
///
/// Opened from a topic link (#14), or with one pasted, it's the first of two
/// steps. The address comes from the link, the test also checks the topic
/// can be read, so a sign-in it needs is asked for here, and Add goes on to
/// Subscribe with the topic filled in. Instant Push is skipped on that path:
/// whoever was sent a link is rarely the server's admin, and it's one tap
/// away in Settings.
///
/// Added with a sign-in, and with topics saved in that ntfy account that
/// aren't on this device, it goes to Import from Account first (#79): the
/// "set up a new Mac" case. That list is read once, here, and never
/// subscribed to without the reader's tap.
struct AddServerView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    @State private var form: AddServerForm
    @State private var pasteMessage: String?
    @State private var isWorking = false
    /// The test or add under way, so Cancel can stop it (F-84908525a8).
    @State private var work: Task<Void, Never>?
    @State private var check: ConnectionCheck?
    @State private var problem: SyncProblem?
    /// The steps after the server is saved.
    @State private var path: [Step] = []

    enum Step: Hashable {
        case subscribe(ServerSnapshot)
        case importTopics(ServerSnapshot, AccountImport)
        case pushSetup(ServerSnapshot)
    }

    init(link: NtfyLink? = nil) {
        _form = State(initialValue: AddServerForm(link: link))
    }

    private var canSubmit: Bool { !isWorking && form.isComplete }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                if let link = form.link {
                    Section {
                        Label {
                            Text("To subscribe to \(link.topic), add its server first.")
                        } icon: {
                            Image(systemName: "link")
                        }
                        .accessibilityIdentifier("addServer.linkNote")
                    }
                }

                Section {
                    PasteButton(payloadType: String.self) { strings in
                        usePasted(strings.first ?? "")
                    }
                    .disabled(isWorking)
                    .accessibilityIdentifier("addServer.paste")
                    if let pasteMessage {
                        Label(pasteMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("addServer.pasteError")
                    }
                } header: {
                    Text("Link")
                } footer: {
                    Text("Paste a topic link to fill in its server, then subscribe to the topic once it's added.")
                }

                Section {
                    // Hint text in `prompt:`, never the label (Pondscroll's
                    // AccountView explains why), with the label kept for
                    // VoiceOver.
                    TextField("Server address", text: $form.address, prompt: Text("ntfy.example.com"))
                        .labelsHidden()
                        .textContentType(.URL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        // `labelsHidden()` took the label out of the tree on
                        // iOS 27, so VoiceOver read only the placeholder (#17).
                        .accessibilityLabel("Server address")
                        .disabled(isWorking)
                        .accessibilityIdentifier("addServer.address")
                    if let destination = form.destination {
                        // Above the sign-in fields, and never cut short: the
                        // end of the host says whose server it is (#121).
                        // Read out without the break that keeps the port whole
                        // where it wraps (#134).
                        Label("Connects to \(WebOrigin.breakingBeforePort(destination.shown))", systemImage: "network")
                            .accessibilityLabel("Connects to \(destination.shown)")
                            .font(.callout)
                            .foregroundStyle(Palette.secondaryText)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("addServer.destination")
                    }
                } header: {
                    Text("Server")
                } footer: {
                    Text("Your own ntfy server, or ntfy.sh. Plain http:// works only on your local network.")
                }

                Section {
                    // A test or an add speaks for the fields it started with,
                    // so they hold still until it's done (F-b80b65c997).
                    Group {
                        Picker("Sign-in", selection: $form.authChoice) {
                            ForEach(AddServerForm.AuthChoice.allCases) { choice in
                                Text(choice.title).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .accessibilityIdentifier("addServer.auth")

                        switch form.authChoice {
                        case .none:
                            EmptyView()
                        case .basic:
                            TextField("Username", text: $form.username, prompt: Text("Username"))
                                .labelsHidden()
                                .textContentType(.username)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                                .accessibilityIdentifier("addServer.username")
                            SecureField("Password", text: $form.password, prompt: Text("Password"))
                                .labelsHidden()
                                .textContentType(.password)
                                .accessibilityIdentifier("addServer.password")
                        case .token:
                            SecureField("Access token", text: $form.token, prompt: Text("tk_…"))
                                .labelsHidden()
                                .accessibilityIdentifier("addServer.token")
                        }
                    }
                    .disabled(isWorking)
                } header: {
                    Text("Sign-in")
                } footer: {
                    if let link = form.link {
                        Text("If \(link.topic) needs a sign-in, enter it here. Test Connection checks it can be read.")
                    }
                }

                Section {
                    Button {
                        work = Task { await runTest() }
                    } label: {
                        HStack {
                            Text("Test Connection")
                            Spacer()
                            if isWorking { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(!canSubmit)
                    // It contacts the server too, so it's guarded like Add.
                    .ignoresArrivingClicks()
                    .accessibilityIdentifier("addServer.test")

                    status
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Server")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        work?.cancel()
                        dismiss()
                    }
                        .accessibilityIdentifier("addServer.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { work = Task { await add() } }
                        .disabled(!canSubmit)
                        // A message's link can open this under the pointer,
                        // with the form already filled in (#135).
                        .ignoresArrivingClicks()
                        .accessibilityIdentifier("addServer.add")
                }
            }
            // A test describes the fields it ran with. Editing one makes the
            // result stale, and a stale "Connected" would be a lie.
            .onChange(of: form) { check = nil; problem = nil }
            .navigationDestination(for: Step.self) { step in
                // The server is saved; going back to its form would suggest
                // it isn't, so no step has a back button.
                switch step {
                case .subscribe(let server):
                    SubscribeView(initialServerID: server.id, link: form.link, close: { dismiss() })
                        .navigationBarBackButtonHidden()
                case .importTopics(let server, let found):
                    ImportTopicsView(serverID: server.id, preloaded: found) {
                        afterImport(server)
                    }
                    .navigationBarBackButtonHidden()
                case .pushSetup(let server):
                    PushSetupView(server: server)
                        .navigationBarBackButtonHidden()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { dismiss() }
                                    .accessibilityIdentifier("pushSetup.done")
                            }
                        }
                }
            }
        }
        // On the stack, not the form, which also disappears under the steps
        // after it. For a sheet swiped away or closed with Escape.
        .onDisappear { work?.cancel() }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 380)
        #endif
    }

    @ViewBuilder
    private var status: some View {
        if let problem {
            Label {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    Text(problem.title).font(.headline)
                    Text(problem.detail).font(.callout).foregroundStyle(Palette.secondaryText)
                }
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("addServer.problem")
        } else if let check {
            Label("Connected", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityIdentifier("addServer.connected")
            if check.isNtfySH {
                Label(Self.noInstantPushText, systemImage: "bolt.slash")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
            }
            if let warning = check.pushWarning {
                Label(warning, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityIdentifier("addServer.pushWarning")
            }
        }
    }

    /// A pasted link fills the address and keeps the topic for the step
    /// after Add (#14). A server that's already added goes straight to that
    /// step: adding it again would replace its sign-in (F-7f76aeb985).
    private func usePasted(_ text: String) {
        do {
            let pasted = try NtfyLink(parsing: text)
            form.use(pasted)
            pasteMessage = nil
            work = Task {
                let servers = (try? await environment.store.servers()) ?? []
                guard !Task.isCancelled, form.link == pasted,
                      let added = servers.first(where: { (try? NtfyServerURL($0.baseURL)) == pasted.server })
                else { return }
                path = [.subscribe(added)]
            }
        } catch {
            pasteMessage = error.message
        }
    }

    static let noInstantPushText = "No instant push. Updates when the app is open or refreshes in the background."

    @discardableResult
    private func runTest() async -> ConnectionCheck? {
        isWorking = true
        defer { isWorking = false }
        let tested = form
        do {
            let result = try await environment.subscriptionManager.testConnection(address: tested.address, auth: tested.auth)
            if let link = tested.link {
                try await environment.subscriptionManager.checkAccess(to: link.topic, with: result)
            }
            // The fields are disabled meanwhile, but a result for other
            // fields must never count, whatever let them change.
            guard form == tested, !Task.isCancelled else { return nil }
            check = result
            problem = nil
            return result
        } catch {
            check = nil
            problem = error
            return nil
        }
    }

    private func add() async {
        let tested: ConnectionCheck
        if let check {
            tested = check
        } else if let result = await runTest() {
            tested = result
        } else {
            return
        }
        isWorking = true
        defer { isWorking = false }
        let added: ServerSnapshot
        do {
            added = try await environment.subscriptionManager.addServer(tested)
        } catch {
            problem = SyncProblem(error)
            return
        }
        if form.link != nil {
            path = [.subscribe(added)]
            return
        }
        // A failed read only skips the offer: the server is saved, and the
        // same list is in its menu.
        if tested.auth != .none,
           let found = try? await environment.subscriptionManager.accountImport(serverID: added.id),
           !found.topics.isEmpty {
            path = [.importTopics(added, found)]
        } else {
            afterImport(added)
        }
    }

    /// Instant Push for a self-hosted server; ntfy.sh has none to set up.
    private func afterImport(_ server: ServerSnapshot) {
        if server.ntfyServer?.isNtfySH == true {
            dismiss()
        } else {
            path.append(.pushSetup(server))
        }
    }
}
