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
/// attachment settings, and Retention and Usage are #11's.
struct SettingsView: View {

    @Environment(AppEnvironment.self) private var environment

    @State private var isShowingAddServer = false
    @State private var isShowingAcknowledgements = false
    @State private var pendingRemoval: SidebarModel.ServerSection?
    /// What `Attachments/` holds, measured when Settings opens.
    @State private var attachmentBytes: Int64?
    /// Usage by topic (#11), measured when Settings opens and after a delete.
    @State private var usage: [TopicStorageUsage] = []
    @State private var isConfirmingDeleteRead = false

    var body: some View {
        @Bindable var settings = environment.settings

        Form {
            serversSection
            appearanceSection($settings)
            readingSection($settings)
            notificationsSection
            storageSection($settings)
            retentionSection($settings)
            usageSection
            usageByTopicSection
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
        // Retention applies when Settings closes, not on each pick (#11).
        // See `AppSettings.messageRetention`.
        .onChange(of: settings.retentionRules) { environment.retentionDidChange() }
        .onDisappear { Task { await environment.pruner.pruneIfDue() } }
        .task { await measureUsage() }
        .confirmationDialog(
            "Delete all read messages?",
            isPresented: $isConfirmingDeleteRead,
            titleVisibility: .visible
        ) {
            Button("Delete Read Messages", role: .destructive) {
                Task {
                    await environment.pruner.deleteAllRead()
                    await measureUsage()
                }
            }
            .accessibilityIdentifier("settings.usage.confirmDeleteRead")
        } message: {
            Text("This deletes every read message in every topic, with its downloaded attachment. Unread messages stay. It can't be undone.")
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

    /// Attachments (#10).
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
        } header: {
            Text("Storage")
        } footer: {
            Text("Attachments on your own servers download when a message arrives, and stay on this device after the server's copy expires, until retention removes them. Files linked from other sites download only when you tap them. Wi-Fi Only waits out cellular and Low Data Mode.")
        }
        .onChange(of: settings.wrappedValue.attachmentPreferences) {
            Task { await environment.attachments.preferencesDidChange() }
        }
    }

    // MARK: - Retention

    /// Retention (#11), labelled as ntfy's web app labels it.
    private func retentionSection(_ settings: Bindable<AppSettings>) -> some View {
        Section {
            Picker("Delete Messages After", selection: settings.messageRetention) {
                ForEach(MessageRetention.allCases) { retention in
                    Text(retention.title).tag(retention)
                }
            }
            .accessibilityIdentifier("settings.retention.messages")

            Picker("Delete Attachments After", selection: settings.attachmentRetention) {
                ForEach(AttachmentRetention.allCases) { retention in
                    Text(retention.title).tag(retention)
                }
            }
            .accessibilityIdentifier("settings.retention.attachments")

            Toggle("Keep Unread Messages", isOn: settings.keepsUnread)
                .accessibilityIdentifier("settings.retention.keepsUnread")
        } header: {
            Text("Retention")
        } footer: {
            Text("Messages are deleted by when the server received them. A topic can have its own setting: touch and hold it in the sidebar. An attachment never outlasts its message, and a shorter attachment setting frees space sooner. With Keep Unread Messages on, nothing unread is deleted, attachments included. Changes apply when you close Settings.")
        }
    }

    // MARK: - Usage

    private var usageSection: some View {
        Section {
            LabeledContent("Downloaded Attachments") {
                Text(attachmentBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "…")
                    .monospacedDigit()
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityIdentifier("settings.storage.usage")
            }

            Button("Delete All Read Now", role: .destructive) {
                isConfirmingDeleteRead = true
            }
            .accessibilityIdentifier("settings.usage.deleteRead")
        } header: {
            Text("Usage")
        } footer: {
            Text("Deleting read messages also deletes their downloaded attachments.")
        }
    }

    /// One row per topic (#11). Its own section rather than a disclosure
    /// group: a reader with a handful of topics sees them at once, and an
    /// identifier on a disclosure group overrode its rows' own.
    @ViewBuilder
    private var usageByTopicSection: some View {
        if !usage.isEmpty {
            Section("Usage by Topic") {
                ForEach(usage) { topic in
                    LabeledContent {
                        Text(topic.summary)
                            .monospacedDigit()
                            .foregroundStyle(Palette.secondaryText)
                    } label: {
                        Text(topic.title)
                        Text(topic.host)
                    }
                    // One label with everything in it. A combined row put the
                    // summary in `label` on iOS and dropped it on the Mac,
                    // where the row is a plain element and AppKit doesn't
                    // expose `accessibilityValue` on those.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(topic.title), \(topic.host), \(topic.summary)")
                    .accessibilityIdentifier("settings.usage.topic.\(topic.title)")
                }
            }
        }
    }

    private func measureUsage() async {
        usage = await TopicStorageUsage.load(
            subscriptions: environment.store,
            messages: environment.store,
            files: environment.attachments.files
        )
        attachmentBytes = environment.attachments.files?.totalSize() ?? 0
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
