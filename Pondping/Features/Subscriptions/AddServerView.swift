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
struct AddServerView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    enum AuthChoice: String, CaseIterable, Identifiable {
        case none, basic, token
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: "None"
            case .basic: "Username & Password"
            case .token: "Access Token"
            }
        }
    }

    @State private var address = ""
    @State private var authChoice = AuthChoice.none
    @State private var username = ""
    @State private var password = ""
    @State private var token = ""
    @State private var isWorking = false
    @State private var check: ConnectionCheck?
    @State private var problem: SyncProblem?
    /// The self-hosted server just added, which pushes Instant Push.
    @State private var addedServer: ServerSnapshot?

    private var auth: ServerAuthInput {
        switch authChoice {
        case .none: .none
        case .basic: .basic(username: username.trimmingCharacters(in: .whitespaces), password: password)
        case .token: .token(token.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private var canSubmit: Bool {
        guard !isWorking, !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch authChoice {
        case .none: return true
        case .basic: return !username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
        case .token: return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // Hint text in `prompt:`, never the label (Pondscroll's
                    // AccountView explains why), with the label kept for
                    // VoiceOver.
                    TextField("Server address", text: $address, prompt: Text("ntfy.example.com"))
                        .labelsHidden()
                        .textContentType(.URL)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("addServer.address")
                } header: {
                    Text("Server")
                } footer: {
                    Text("Your own ntfy server, or ntfy.sh. Plain http:// works only on your local network.")
                }

                Section("Sign-in") {
                    Picker("Sign-in", selection: $authChoice) {
                        ForEach(AuthChoice.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("addServer.auth")

                    switch authChoice {
                    case .none:
                        EmptyView()
                    case .basic:
                        TextField("Username", text: $username, prompt: Text("Username"))
                            .labelsHidden()
                            .textContentType(.username)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("addServer.username")
                        SecureField("Password", text: $password, prompt: Text("Password"))
                            .labelsHidden()
                            .textContentType(.password)
                            .accessibilityIdentifier("addServer.password")
                    case .token:
                        SecureField("Access token", text: $token, prompt: Text("tk_…"))
                            .labelsHidden()
                            .accessibilityIdentifier("addServer.token")
                    }
                }

                Section {
                    Button {
                        Task { await runTest() }
                    } label: {
                        HStack {
                            Text("Test Connection")
                            Spacer()
                            if isWorking { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(!canSubmit)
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
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("addServer.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { Task { await add() } }
                        .disabled(!canSubmit)
                        .accessibilityIdentifier("addServer.add")
                }
            }
            // A test describes the fields it ran with. Editing one makes the
            // result stale, and a stale "Connected" would be a lie.
            .onChange(of: address) { check = nil; problem = nil }
            .onChange(of: authChoice) { check = nil; problem = nil }
            .onChange(of: username) { check = nil; problem = nil }
            .onChange(of: password) { check = nil; problem = nil }
            .onChange(of: token) { check = nil; problem = nil }
            .navigationDestination(item: $addedServer) { server in
                PushSetupView(server: server)
                    // The server is saved; going back to its form would
                    // suggest it isn't.
                    .navigationBarBackButtonHidden()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                                .accessibilityIdentifier("pushSetup.done")
                        }
                    }
            }
        }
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

    static let noInstantPushText = "No instant push. Updates when the app is open or refreshes in the background."

    @discardableResult
    private func runTest() async -> ConnectionCheck? {
        isWorking = true
        defer { isWorking = false }
        do {
            let result = try await environment.subscriptionManager.testConnection(address: address, auth: auth)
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
        do {
            let added = try await environment.subscriptionManager.addServer(tested)
            if tested.isNtfySH { dismiss() } else { addedServer = added }
        } catch {
            problem = SyncProblem(error)
        }
    }
}
