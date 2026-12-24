//
//  SettingsView.swift
//  Pondping
//

import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
import ServiceManagement
#endif

/// The settings pane (#9). A sheet on iOS and iPadOS, and the `Settings` scene
/// on macOS (⌘,), as in Pondscroll, whose layout this follows: an inset
/// grouped form, segmented pickers with their names drawn above them, and
/// grey footers.
///
/// Every section reads and writes `environment.settings`, except Servers,
/// which goes through `SubscriptionManager` like the sidebar's server menu.
/// Notifications is #12's: push status and the relay URL. Storage has #10's
/// attachment settings, and Retention and Usage are #11's.
///
/// It sits in a `NavigationStack` on both platforms, `SettingsSheet`'s on iOS
/// and the `Settings` scene's on the Mac, so Usage by Topic can be pushed (#63).
struct SettingsView: View {

    @Environment(AppEnvironment.self) private var environment

    @State private var isShowingAddServer = false
    @State private var isShowingAcknowledgements = false
    @State private var isShowingSupport = false
    @State private var pendingRemoval: SidebarModel.ServerSection?
    /// What `Attachments/` holds, measured when Settings opens.
    @State private var attachmentBytes: Int64?
    @State private var isConfirmingDeleteRead = false
    /// The relay URL being typed, saved on Return (#12).
    @State private var relayURLDraft = ""
    /// The server whose Instant Push sheet is open (#13).
    @State private var pushSetupServer: ServerSnapshot?
    /// The extension's last push, measured (#24).
    @State private var extensionMemory: ExtensionMemoryReport?
    #if os(macOS)
    /// Open at Login (#21), read from the system each time Settings opens.
    @State private var loginItem = LoginItem()
    #endif

    var body: some View {
        @Bindable var settings = environment.settings

        Form {
            serversSection
            appearanceSection($settings)
            readingSection($settings)
            priorityInboxesSection($settings)
            notificationsSection
            #if os(macOS)
            macSection($settings)
            #endif
            storageSection($settings)
            retentionSection($settings)
            usageSection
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
        .sheet(isPresented: $isShowingSupport) {
            SupportView(store: environment.tips)
                .preferredColorScheme(settings.theme.colorScheme)
        }
        .sheet(item: $pushSetupServer) { server in
            PushSetupSheet(server: server)
                .preferredColorScheme(settings.theme.colorScheme)
        }
        // A removed server's check result would otherwise greet the same
        // address when it's added again (#13).
        .onAppear {
            guard environment.sidebar.hasLoaded else { return }
            environment.pushCheck.forgetServers(except: Set(environment.sidebar.sections.map(\.id)))
        }
        // Retention applies when Settings closes, not on each pick (#11).
        // See `AppSettings.messageRetention`.
        .onChange(of: settings.retentionRules) { environment.retentionDidChange() }
        .onDisappear { Task { await environment.pruner.pruneIfDue() } }
        .task { await measureUsage() }
        // Here rather than on the support screen, because its button only
        // exists once this has found something to sell (#65).
        .task { await environment.tips.loadOffers() }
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
                        Text(Self.serverDetail(section, pushCheck: environment.pushCheck.result(for: section.id)))
                            .font(.footnote)
                            .foregroundStyle(Palette.secondaryText)
                        // Here and not in the sidebar (#111): it's for whoever
                        // runs the server, and nothing is wrong for a reader.
                        if let time = environment.sync.slowCatchUps[section.id] {
                            Text(Self.slowText(time))
                                .font(.footnote)
                                .foregroundStyle(Palette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                                // The units in full, not "sec".
                                .accessibilityLabel(Self.slowText(time, width: .wide))
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.server.\(section.host)")
                    Spacer(minLength: Spacing.medium)
                    if !section.lacksInstantPush {
                        Button {
                            Task { pushSetupServer = try? await environment.store.server(id: section.id) }
                        } label: {
                            Image(systemName: "bolt.badge.checkmark")
                                // A bare glyph is under the 44-point minimum the
                                // accessibility audit checks (#17).
                                .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Instant push for \(section.host)")
                        .accessibilityIdentifier("settings.server.\(section.host).push")
                    }
                    Button(role: .destructive) {
                        pendingRemoval = section
                    } label: {
                        Image(systemName: "trash")
                            // A bare glyph is under the 44-point minimum the
                            // accessibility audit checks (#17).
                            .frame(minWidth: Metrics.tapTarget, minHeight: Metrics.tapTarget)
                            .contentShape(.rect)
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
            Text("Add topics and rename them from the sidebar. The bolt sets up and checks a server's instant push. Removing a server deletes its topics and messages from this device. Nothing changes on the server.")
        }
    }

    /// The row's second line: its topics, and its instant push as the last
    /// push check found it (#13).
    nonisolated static func serverDetail(_ section: SidebarModel.ServerSection, pushCheck: PushHealthCheck.Result? = nil) -> String {
        let count = section.topics.count
        let topics = count == 1 ? "1 topic" : "\(count) topics"
        if section.lacksInstantPush { return "\(topics) · No instant push" }
        let push = switch pushCheck?.outcome {
        case .working?: "working"
        case .notConfigured?: "not configured"
        default: "not checked"
        }
        return "\(topics) · Instant push \(push)"
    }

    /// "Slow to respond: last catch-up took 48 sec" (#111). The time, and no
    /// blame: the reader's own connection can be what's slow.
    nonisolated static func slowText(
        _ time: Duration,
        width: Duration.UnitsFormatStyle.UnitWidth = .abbreviated,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        let style = Duration.UnitsFormatStyle(allowedUnits: [.hours, .minutes, .seconds], width: width).locale(locale)
        return "Slow to respond: last catch-up took \(time.formatted(style))"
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

            Toggle("Sync Read Status with Server", isOn: settings.syncsReadState)
                .accessibilityIdentifier("settings.reading.syncsReadState")
                .onChange(of: environment.settings.syncsReadState) {
                    // Off empties the queue now rather than at the next read.
                    Task { await environment.readSync.send() }
                }

            Toggle("Sync Deletes with Server", isOn: settings.syncsDeletes)
                .accessibilityIdentifier("settings.reading.syncsDeletes")
                .onChange(of: environment.settings.syncsDeletes) {
                    // Off empties the queue now rather than at the next delete.
                    Task { await environment.deleteSync.send() }
                }
        } header: {
            Text("Reading")
        } footer: {
            Text("Oldest first reads a topic from the top down, like a thread. Either way, a topic opens where you stopped reading. With Mark Read When Opened off, a message stays unread until you mark it. Render Markdown formats messages sent as Markdown; off, they show as sent. Sync Read Status tells your ntfy server when you read a message, so the ntfy web app and your other devices mark it read too. Sync Deletes deletes a message you delete from the server as well, for everyone who reads the topic; off, a delete stays on this device. Both need write access to the topic, and ntfy 2.16 or later.")
        }
    }

    // MARK: - Priority inboxes (#41)

    /// One toggle per priority and no master switch, as #41 decided: the
    /// feature is off when all five are. Shared by iOS and the Mac's Settings
    /// window, like every section here.
    private func priorityInboxesSection(_ settings: Bindable<AppSettings>) -> some View {
        Section {
            ForEach(PriorityInbox.allCases) { inbox in
                Toggle(isOn: Binding(
                    get: { environment.settings.isPriorityInboxEnabled(inbox) },
                    set: { environment.settings.setPriorityInbox(inbox, enabled: $0) }
                )) {
                    Label(inbox.title, systemImage: inbox.symbol)
                }
                .accessibilityIdentifier("settings.priorityInbox.\(inbox.title.lowercased())")
            }
            Toggle("Include Muted Topics", isOn: settings.priorityInboxesIncludeMuted)
                .disabled(environment.settings.priorityInboxes.isEmpty)
                .accessibilityIdentifier("settings.priorityInbox.includeMuted")
        } header: {
            Text("Priority Inboxes")
        } footer: {
            Text("Each inbox you turn on appears under Unread and holds the unread messages of that priority from every topic. Muted topics are left out unless you include them. Unread always counts them.")
        }
    }

    // MARK: - Placeholders

    /// #12 and #13 fill this: the relay, permission, and per-topic sounds.
    /// Push status and the relay (#12). The relay URL is a text field rather
    /// than a fixed value because the relay is portable (#20): someone can
    /// run their own and point both their ntfy server and Pondping at it.
    private var notificationsSection: some View {
        Section {
            LabeledContent("Instant Push") {
                Text(pushStatusText)
                    .foregroundStyle(Palette.secondaryText)
                    .multilineTextAlignment(.trailing)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.notifications.status")

            #if os(iOS)
            if environment.push.authorization == .denied,
               let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                Link("Allow Notifications in Settings", destination: url)
                    .accessibilityIdentifier("settings.notifications.openSystemSettings")
            }
            #endif

            #if DEBUG
            // For the relay's `POST /v1/test-push` (Relay#3, #12), which needs
            // the token. Debug builds only: a release build never shows it.
            if let token = environment.push.token {
                LabeledContent("APNs Token (Debug)") {
                    Button("Copy") {
                        #if os(iOS)
                        UIPasteboard.general.string = token
                        #else
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(token, forType: .string)
                        #endif
                    }
                }
                .accessibilityIdentifier("settings.notifications.debugToken")
            }
            #endif

            TextField("Relay", text: $relayURLDraft, prompt: Text(RelayClient.defaultURL.absoluteString))
                .textContentType(.URL)
                .autocorrectionDisabled()
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .onSubmit(saveRelayURL)
                .accessibilityIdentifier("settings.notifications.relayURL")

            if !environment.settings.isRelayURLDefault {
                Button("Use the Pondping Relay") {
                    relayURLDraft = RelayClient.defaultURL.absoluteString
                    saveRelayURL()
                }
                .accessibilityIdentifier("settings.notifications.resetRelay")
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Messages from your own server arrive instantly through the Pondping relay. It sees a hash of each topic and a message ID, never the message itself, which Pondping fetches from your server. Your server's admin adds the relay as its upstream-base-url. Topics on ntfy.sh arrive while Pondping is open.")
        }
        .onAppear { relayURLDraft = environment.settings.relayURL.absoluteString }
    }

    #if os(macOS)
    // MARK: - Mac (#21)

    /// Open at Login and the menu bar extra. Both off until the reader turns
    /// them on.
    private func macSection(_ settings: Bindable<AppSettings>) -> some View {
        Section {
            Toggle("Open at Login", isOn: Binding(
                get: { loginItem.isEnabled },
                set: { loginItem.setEnabled($0) }
            ))
            .accessibilityIdentifier("settings.mac.opensAtLogin")

            if loginItem.requiresApproval {
                Button("Allow in Login Items…") {
                    SMAppService.openSystemSettingsLoginItems()
                }
                .accessibilityIdentifier("settings.mac.openLoginItems")
            }

            Toggle("Show in Menu Bar", isOn: settings.showsMenuBarExtra)
                .accessibilityIdentifier("settings.mac.showsMenuBarExtra")
                .onChange(of: environment.settings.showsMenuBarExtra) {
                    Task { await environment.refreshMenuBar() }
                }
        } header: {
            Text("Mac")
        } footer: {
            Text(macFooter)
        }
        .onAppear { loginItem.refresh() }
    }

    private var macFooter: String {
        var text = "Open at Login starts Pondping hidden when you log in, so ntfy.sh topics and background refresh keep up while the window is closed. Show in Menu Bar puts your unread count and newest messages in the menu bar."
        if loginItem.requiresApproval {
            text += " Pondping is turned off in System Settings ▸ General ▸ Login Items, so it won't open at login until you allow it there."
        }
        if let failure = loginItem.failure {
            text += " \(failure)"
        }
        return text
    }
    #endif

    private var pushStatusText: String {
        if environment.push.authorization == .denied { return "Notifications are off" }
        switch environment.push.status {
        case .waitingForToken: return environment.isPushEnabled ? "Connecting…" : "Off in test runs"
        case .registering: return "Registering…"
        case .registered(let count): return count == 1 ? "On for 1 topic" : "On for \(count) topics"
        case .atCapacity: return environment.push.status.problem() ?? ""
        case .failed(let message): return message
        }
    }

    /// Saves a valid URL and moves the registration to it. Anything else
    /// puts back what's saved, rather than leave a draft that looks applied.
    private func saveRelayURL() {
        let old = environment.settings.relayURL
        guard let url = RelayClient.normalizedURL(relayURLDraft) else {
            relayURLDraft = old.absoluteString
            return
        }
        relayURLDraft = url.absoluteString
        guard url != old else { return }
        environment.settings.relayURL = url
        Task { await environment.relayURLDidChange() }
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
            Text("Attachments on your own servers download when a message arrives, and stay on this device after the server's copy expires, until retention removes them. Files linked from other sites download only when you tap them. Wi-Fi Only waits out cellular and Low Data Mode. Automatic downloads stop when attachments reach \(AttachmentStorage.totalLimit.formatted(.byteCount(style: .file))) or the device runs low on space, and stop for one topic once it takes up more than \(AttachmentStorage.topicLimit.formatted(.byteCount(style: .file))). A tap still downloads.")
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
            Text("Messages are deleted by when the server received them. A topic can have its own setting: touch and hold it in the sidebar, where it then shows a clock. An attachment never outlasts its message, and a shorter attachment setting frees space sooner. With Keep Unread Messages on, nothing unread is deleted, attachments included. Whatever these settings say, a topic keeps at most its newest \(RetentionRules.defaultMessagesPerTopic.formatted()) messages: past that, the oldest go, read ones first, then unread. Changes apply when you close Settings.")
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

            // Its own page (#63), which measures itself, so a reader with
            // thirty topics doesn't scroll past them all to reach About.
            // Hidden with no topics, as the inline section was.
            if environment.sidebar.sections.contains(where: { !$0.topics.isEmpty }) {
                NavigationLink("Usage by Topic") {
                    UsageByTopicView()
                }
                .accessibilityIdentifier("settings.usage.byTopic")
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

    private func measureUsage() async {
        attachmentBytes = await environment.attachments.files?.measureStorage().usedBytes ?? 0
        extensionMemory = UserDefaultsSettingsStore(suiteName: PondpingSchema.appGroupIdentifier)
            .flatMap { ExtensionMemoryReport.load(from: $0) }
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
            LabeledContent("Built") {
                Text(AppVersion.built)
                    .monospacedDigit()
                    .foregroundStyle(Palette.secondaryText)
                    .accessibilityIdentifier("settings.about.built")
            }
            // So a release build's extension can be checked without a
            // debugger (#24). Only sizes; shown once a push has come in.
            if let extensionMemory {
                LabeledContent("Last Push Memory") {
                    Text("\(ExtensionMemoryReport.megabytes(extensionMemory.peak)) peak")
                        .monospacedDigit()
                        .foregroundStyle(Palette.secondaryText)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.about.extensionMemory")
            }
            // The address stays on screen for anyone with no mail app set up,
            // for whom the link opens nothing useful (#76).
            Link(destination: AppContact.feedbackURL()) {
                LabeledContent("Send Feedback", value: AppContact.email)
            }
            .accessibilityIdentifier("settings.about.feedback")
            // No products means no button (#65): that's what keeps the tip
            // jar invisible until the products are live, offline, and in a
            // storefront that doesn't sell them.
            if !environment.tips.offers.isEmpty {
                Button("Support Pondping") { isShowingSupport = true }
                    .accessibilityIdentifier("settings.about.support")
            }
            Link("Website", destination: AppContact.website)
                .accessibilityIdentifier("settings.about.website")
            Link("Privacy Policy", destination: AppContact.privacyPolicy)
                .accessibilityIdentifier("settings.about.privacy")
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
