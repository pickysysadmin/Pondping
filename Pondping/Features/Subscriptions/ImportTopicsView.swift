//
//  ImportTopicsView.swift
//  Pondping
//

import SwiftUI

/// Subscribes to topics saved in the server's ntfy account (#79), so a topic
/// subscribed once in ntfy's web app isn't typed again on every device.
///
/// It lists the account's topics on this server that this device doesn't
/// have, all ticked, and subscribes only to what's still ticked when the
/// reader taps Subscribe. **Nothing is subscribed without that tap**: each
/// device chooses, so retention, mute and critical alerts stay per device.
/// Pondping never writes to the account.
///
/// Opened from the server's menu, it reads the account itself. As the step
/// after Add Server it's handed what Add Server already read, and `next`
/// carries on to Instant Push (or closes the sheet).
struct ImportTopicsView: View {

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    let serverID: UUID
    /// What Add Server read, or nil to read it here.
    var preloaded: AccountImport?
    /// Set when this is a step of Add Server: called after Subscribe or
    /// Skip, in place of closing a sheet of its own.
    var next: (() -> Void)?

    private enum Phase {
        case loading
        case loaded(AccountImport)
        case failed(SyncProblem)
    }

    @State private var phase = Phase.loading
    @State private var selected: Set<String> = []
    @State private var isWorking = false
    /// The import under way, so Cancel can stop it (F-84908525a8).
    @State private var work: Task<Void, Never>?
    @State private var failures: [ImportFailure] = []

    private var offered: [NtfyAccount.Entry] {
        if case .loaded(let found) = phase { found.topics } else { [] }
    }

    private var canSubmit: Bool {
        !isWorking && offered.contains { selected.contains($0.topic) }
    }

    var body: some View {
        if next != nil {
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
            switch phase {
            case .loading:
                Section {
                    HStack(spacing: Spacing.small) {
                        ProgressView().controlSize(.small)
                        Text("Reading your account…")
                            .foregroundStyle(Palette.secondaryText)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("importTopics.loading")
                }
            case .failed(let problem):
                Section {
                    problemLabel(problem.title, detail: problem.detail)
                        .accessibilityIdentifier("importTopics.error")
                }
            case .loaded(let found):
                if found.topics.isEmpty {
                    Section {
                        Text(Self.emptyText(found))
                            .foregroundStyle(Palette.secondaryText)
                            .accessibilityIdentifier("importTopics.empty")
                    } footer: {
                        footer(found)
                    }
                } else {
                    Section {
                        ForEach(found.topics, id: \.topic) { entry in
                            row(entry)
                        }
                    } header: {
                        HStack {
                            Text("Topics in Your Account")
                            Spacer()
                            Button(allSelected ? "Select None" : "Select All") {
                                selected = allSelected ? [] : Set(offered.map(\.topic))
                            }
                            .font(.callout)
                            .textCase(nil)
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("importTopics.selectAll")
                        }
                    } footer: {
                        footer(found)
                    }
                }
            }

            if !failures.isEmpty {
                Section {
                    ForEach(failures, id: \.topic) { failure in
                        problemLabel("Couldn't subscribe to \(failure.topic)", detail: failure.problem.detail)
                    }
                }
                .accessibilityIdentifier("importTopics.failures")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Import from Account")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                // In Add Server the server is already saved, so this step
                // is skipped, not cancelled.
                Button(next == nil ? "Cancel" : "Skip") {
                    work?.cancel()
                    finish()
                }
                .accessibilityIdentifier("importTopics.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Group {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Subscribe") { work = Task { await subscribe() } }
                            .disabled(!canSubmit)
                            .accessibilityIdentifier("importTopics.submit")
                    }
                }
                // This step can arrive under the second click of a double
                // click on Add, with every topic ticked (#138, F-c1f9d2a2c7).
                // Around both, so the wait doesn't start again when the button
                // comes back after a failed import.
                .ignoresArrivingClicks()
            }
        }
        .task { await load() }
        .onDisappear { work?.cancel() }
    }

    private var allSelected: Bool {
        offered.allSatisfy { selected.contains($0.topic) }
    }

    /// A checkbox row. A button rather than a `Toggle`, because iOS has no
    /// checkbox style and a column of switches reads as settings, not a
    /// choice of topics.
    private func row(_ entry: NtfyAccount.Entry) -> some View {
        let isOn = selected.contains(entry.topic)
        return Button {
            if isOn { selected.remove(entry.topic) } else { selected.insert(entry.topic) }
        } label: {
            HStack(spacing: Spacing.small) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn ? Color.accentColor : Palette.tertiaryText)
                    .imageScale(.large)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    // Plain text, never markdown: the name is the server's
                    // word (#54).
                    Text(verbatim: entry.displayName?.text ?? entry.topic)
                        .foregroundStyle(Palette.primaryText)
                    if entry.displayName != nil {
                        Text(verbatim: entry.topic)
                            .font(.callout)
                            .foregroundStyle(Palette.secondaryText)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("importTopics.row.\(entry.topic)")
    }

    @ViewBuilder
    private func footer(_ found: AccountImport) -> some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            Text("Topics you subscribe to in ntfy's web app while signed in are saved to your account. Each device picks its own, and Pondping never changes the account.")
            if found.elsewhere > 0 {
                Text(found.elsewhere == 1
                     ? "1 topic on another server isn't listed."
                     : "\(found.elsewhere) topics on other servers aren't listed.")
                    .accessibilityIdentifier("importTopics.elsewhere")
            }
        }
    }

    private func problemLabel(_ title: String, detail: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(Palette.secondaryText)
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .accessibilityElement(children: .combine)
    }

    nonisolated static func emptyText(_ found: AccountImport) -> String {
        found.alreadyHere > 0
            ? "Every topic in your account is already on this device."
            : "Your account has no saved topics on this server."
    }

    private func load() async {
        if let preloaded {
            show(preloaded)
            return
        }
        do {
            show(try await environment.subscriptionManager.accountImport(serverID: serverID))
        } catch {
            phase = .failed(error)
        }
    }

    private func show(_ found: AccountImport) {
        phase = .loaded(found)
        selected = Set(found.topics.map(\.topic))
    }

    private func finish() {
        if let next { next() } else { dismiss() }
    }

    private func subscribe() async {
        guard case .loaded(let found) = phase else { return }
        let chosen = found.topics.filter { selected.contains($0.topic) }
        isWorking = true
        defer { isWorking = false }
        do {
            failures = try await environment.subscriptionManager.importTopics(chosen, serverID: serverID)
        } catch {
            // Only a server removed meanwhile gets here.
            phase = .failed(SyncProblem(error))
            return
        }
        guard !failures.isEmpty else {
            finish()
            return
        }
        // What went in leaves the list; what failed stays ticked, for
        // another try once its access is sorted out.
        let failed = Set(failures.map(\.topic))
        let left = found.topics.filter { failed.contains($0.topic) || !selected.contains($0.topic) }
        phase = .loaded(AccountImport(
            topics: left,
            alreadyHere: found.alreadyHere + found.topics.count - left.count,
            elsewhere: found.elsewhere
        ))
        selected = failed
    }
}
