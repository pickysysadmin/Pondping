//
//  SettingsView.swift
//  Pondping
//

import SwiftUI

/// The settings pane (#9). A sheet on iOS and iPadOS, and the `Settings` scene
/// on macOS (⌘,), as in Pondscroll, whose layout this follows: an inset
/// grouped form, segmented pickers with their names drawn above them, and
/// grey footers.
///
/// Every section reads and writes `environment.settings`, except Servers,
/// which goes through `SubscriptionManager` like the sidebar's server menu.
/// Notifications is a placeholder that #12 and #13 fill. Storage has #10's
/// attachment settings, and #11 adds retention to it.
struct SettingsView: View {

    @Environment(AppEnvironment.self) private var environment

    @State private var isShowingAddServer = false
    @State private var isShowingAcknowledgements = false
    @State private var pendingRemoval: SidebarModel.ServerSection?
    /// What `Attachments/` holds, measured when Settings opens.
    @State private var attachmentBytes: Int64?

    var body: some View {
        @Bindable var settings = environment.settings

        Form {
            serversSection
            appearanceSection($settings)
            readingSection($settings)
            notificationsSection
            storageSection($settings)
            aboutSection
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .accessibilityIdentifier("settings.root")
        .sheet(isPresented: $isShowingAddServer) {
            AddServerView()
                .preferredColorScheme(settings.theme.colorScheme)
        }
        .sheet(isPresented: $isShowingAcknowledgements) {
            AcknowledgementsView()
                .preferredColorScheme(settings.theme.colorScheme)
        }
        .alert(
            pendingRemoval.map { "Remove \($0.host)?" } ?? "",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            presenting: pendingRemoval
        ) { section in
            Button("Remove Server", role: .destructive) {
                Task { try? await environment.subscriptionManager.removeServer(id: section.id) }
            }
            .accessibilityIdentifier("settings.servers.confirmRemove")
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            // The sidebar's wording, so the two ways in say the same thing.
            Text("Its topics and their messages are deleted from this device, along with its sign-in.")
        }
    }

    // MARK: - Servers

    /// The servers the sidebar heads its sections with. Topics are added and
    /// renamed from the sidebar, where they're listed, so this section only
    /// adds and removes servers.
    private var serversSection: some View {
        Section {
            ForEach(environment.sidebar.sections) { section in
                HStack {
                    VStack(alignment: .leading, spacing: Spacing.tight) {
                        Text(section.host)
                            .foregroundStyle(Palette.primaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(Self.serverDetail(section))
                            .font(.footnote)
                            .foregroundStyle(Palette.secondaryText)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.server.\(section.host)")
                    Spacer(minLength: Spacing.medium)
                    Button(role: .destructive) {
                        pendingRemoval = section
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(section.host)")
                    .accessibilityIdentifier("settings.server.\(section.host).remove")
                }
            }

            Button("Add Server…") { isShowingAddServer = true }
                .accessibilityIdentifier("settings.servers.add")
        } header: {
            Text("Servers")
        } footer: {
            Text("Add topics and rename them from the sidebar. Removing a server deletes its topics and messages from this device. Nothing changes on the server.")
        }
    }

    nonisolated static func serverDetail(_ section: SidebarModel.ServerSection) -> String {
        let count = section.topics.count
        let topics = count == 1 ? "1 topic" : "\(count) topics"
        return section.lacksInstantPush ? "\(topics) · No instant push" : topics
    }

    // MARK: - Appearance

    private func appearanceSection(_ settings: Bindable<AppSettings>) -> some View {
        Group {
            Section {
                // A segmented picker in a `Form` hides its label on iOS, so the
                // name is drawn above it and the label is kept for VoiceOver
                // only (Pondscroll).
                VStack(alignment: .leading, spacing: Spacing.small) {
                    Text("App Theme")
                        .foregroundStyle(Palette.primaryText)
                    Picker("App Theme", selection: settings.theme) {
                        ForEach(AppTheme.allCases) { theme in
                            Text(theme.displayName).tag(theme)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.appearance.theme")
                }
            } header: {
                Text("Appearance")
            }

            // One section per setting, each headed by what it sets, rather than
            // two near-identical blocks in one section that only their order
            // tells apart.
            Section {
                TypographyControls(target: .list, showsTitle: false)
            } header: {
                Text(TypographyTarget.list.title)
            } footer: {
                Text("Also in the list's bar, behind the text button.")
            }

            Section {
                TypographyControls(target: .body, showsTitle: false)
            } header: {
                Text(TypographyTarget.body.title)
            } footer: {
                Text("The size of a message you've opened. Also in its toolbar, behind the text button. Both sizes grow with the system's text size.")
            }
        }
    }

    // MARK: - Reading

    private func readingSection(_ settings: Bindable<AppSettings>) -> some View {
        Section {
            Picker("Message Order", selection: settings.messageOrder) {
                ForEach(MessageOrder.allCases, id: \.self) { order in
                    Text(order.title).tag(order)
                }
            }
            .accessibilityIdentifier("settings.messageOrder")

            Toggle("Mark Read When Opened", isOn: settings.marksReadOnOpen)
                .accessibilityIdentifier("settings.reading.marksReadOnOpen")

            Toggle("Render Markdown", isOn: settings.rendersMarkdown)
                .accessibilityIdentifier("settings.reading.rendersMarkdown")
        } header: {
            Text("Reading")
        } footer: {
            Text("Oldest first reads a topic from the top down, like a thread. Either way, a topic opens where you stopped reading. With Mark Read When Opened off, a message stays unread until you mark it. Render Markdown formats messages sent as Markdown; off, they show as sent.")
        }
    }

    // MARK: - Placeholders

    /// #12 and #13 fill this: the relay, permission, and per-topic sounds.
    private var notificationsSection: some View {
        Section {
            Text("Not available yet")
                .foregroundStyle(Palette.secondaryText)
                .accessibilityIdentifier("settings.notifications.placeholder")
        } header: {
            Text("Notifications")
        } footer: {
            Text("New messages arrive while Pondping is open. Push notifications come in a later version.")
        }
    }

    // MARK: - Storage

    /// Attachments (#10). #11 adds retention here.
    private func storageSection(_ settings: Bindable<AppSettings>) -> some View {
        Section {
            Picker("Download Attachments", selection: settings.attachmentPolicy) {
                ForEach(AttachmentDownloadPolicy.allCases, id: \.self) { policy in
                    Text(policy.title).tag(policy)
                }
            }
            .accessibilityIdentifier("settings.storage.attachmentPolicy")

            Picker("Size Limit", selection: settings.attachmentSizeLimit) {
                ForEach(AttachmentSizeLimit.allCases, id: \.self) { limit in
                    Text(limit.title).tag(limit)
                }
            }
            .disabled(settings.wrappedValue.attachmentPolicy == .never)
            .accessibilityIdentifier("settings.storage.sizeLimit")

            LabeledContent("Downloaded Attachments") {
                Text(attachmentBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "…")
                    .monospacedDigit()
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityIdentifier("settings.storage.usage")
            }
        } header: {
            Text("Storage")
        } footer: {
            Text("Attachments on your own servers download when a message arrives, and stay on this device until the message is deleted, even after the server's copy expires. Files linked from other sites download only when you tap them. Wi-Fi Only waits out cellular and Low Data Mode. Messages are kept until you delete them; retention comes in a later version.")
        }
        .onChange(of: settings.wrappedValue.attachmentPreferences) {
            Task { await environment.attachments.preferencesDidChange() }
        }
        .task {
            attachmentBytes = environment.attachments.files?.totalSize() ?? 0
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        Section {
            LabeledContent("Version") {
                Text(AppVersion.short)
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityIdentifier("settings.about.version")
            }
            LabeledContent("Build") {
                Text(AppVersion.build)
                    .monospacedDigit()
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityIdentifier("settings.about.build")
            }
            Button("Acknowledgements") { isShowingAcknowledgements = true }
                .accessibilityIdentifier("settings.about.acknowledgements")
        } header: {
            Text("About")
        } footer: {
            Text("\(AppInfo.name) collects no analytics and keeps your messages on this device.")
        }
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
