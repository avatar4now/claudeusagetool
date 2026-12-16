import AppKit
import KeyboardShortcuts
import SwiftUI
import WidgetKit
import os

/// Logs outcomes only, never credential values.
private let logger = Logger(subsystem: "dev.huan.ClaudeUsageWidget", category: "app")

struct SettingsView: View {
    @ObservedObject var monitor: UsageMonitor
    @ObservedObject var loginItem: LoginItemController
    @ObservedObject var updates: UpdateChecker

    @State private var sessionKey = ""
    /// Notices a pasted key, so the clipboard can be cleared once it's saved.
    @State private var paste = PasteTracker()
    /// The key as loaded from the keychain; showing it isn't a paste.
    @State private var loadedKey = ""
    @State private var organizationId = ""
    @State private var oauthToken = ""
    /// What the keychain held when the fields were last filled in.
    @State private var savedConfig: WidgetConfig?
    @State private var statusMessage = ""
    @State private var isSuccess = false
    @State private var isChecking = false
    @State private var confirmingClearHistory = false
    @State private var historySummary = ""
    /// The account whose credentials the fields show. Empty means the main account. Saved, so a click on a widget
    /// with a problem can open Settings on that widget's account.
    @AppStorage("settingsAccount") private var editingAccountID = ""
    @State private var renaming: AccountMonitor?
    @State private var newName = ""
    @State private var removing: AccountMonitor?
    @ObservedObject private var alertCenter = AlertCenter.shared

    /// The account being edited, or the main one when it's gone.
    private var editingAccount: AccountMonitor? { monitor.account(editingAccountID) ?? monitor.main }
    private var editingStore: AccountCredentialStore { editingAccount?.store ?? monitor.store }

    private static let organizationsURL = URL(string: "https://claude.ai/api/organizations")!

    @AppStorage(SettingsTab.storageKey) private var tab = SettingsTab.account.rawValue
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        TabView(selection: $tab) {
            accountTab
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
                .tag(SettingsTab.account.rawValue)
            AppearanceSettings(monitor: monitor)
                .tabItem { Label("Appearance", systemImage: "paintpalette") }
                .tag(SettingsTab.appearance.rawValue)
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(SettingsTab.general.rawValue)
            aboutTab
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag(SettingsTab.about.rawValue)
        }
        .padding(.top, 6)
        .frame(minWidth: 640, minHeight: 640, idealHeight: 820)
        .enablesDashboardShortcut()
        .onAppear {
            loadConfig()
            loginItem.refresh()
            updateHistorySummary()
            WindowPresence.opened()
        }
        .onDisappear {
            WindowPresence.closed()
        }
        .onChange(of: monitor.historyRevision) { updateHistorySummary() }
        // Setup can save new credentials while this window is open; show them, so Save can't bring back old ones.
        .onChange(of: editingAccount?.credentialsRevision) { loadConfig() }
        .onChange(of: editingAccountID) {
            statusMessage = ""
            loadConfig()
        }
        .onChange(of: monitor.accounts.map(\.id)) {
            if monitor.account(editingAccountID) == nil { editingAccountID = "" }
        }
        .alert("Rename Account", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") {
                if let renaming { monitor.renameAccount(renaming.id, to: newName) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("Remove \u{201C}\(removing?.name ?? "")\u{201D}?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove Account", role: .destructive) {
                if let removing { monitor.removeAccount(removing.id) }
                removing = nil
                editingAccountID = ""
            }
        } message: {
            Text("Its saved key and usage history are deleted from this Mac, and widgets showing it switch to your main account. This can't be undone.")
        }
        .onChange(of: sessionKey) { old, new in
            if new != loadedKey { paste.noteChange(from: old, to: new) }
        }
    }

    // MARK: Account

    private var accountTab: some View {
        ScrollView {
            VStack(spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "wand.and.stars")
                        .font(.title2)
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Setting up or adding accounts?")
                            .font(.headline)
                        Text("The setup assistant walks you through it and finds your organization for you.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        Button("Set Up Assistant…") {
                            monitor.beginReconnecting(editingAccount?.id)
                            openWindow(id: AppWindow.setup)
                        }
                        Button("Add Another Account…") {
                            monitor.beginAddingAccount()
                            openWindow(id: AppWindow.setup)
                        }
                        .disabled(monitor.accounts.isEmpty)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04)))

                if monitor.hasSeveralAccounts {
                    accountList
                }

                GroupBox("Session Key (recommended)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("On claude.ai, open your browser's Developer Tools, go to Application → Cookies, and copy the sessionKey value.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        SecureField("Session Key (sk-ant-sid01-...)", text: $sessionKey)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                        HStack(spacing: 4) {
                            Text("Organization ID: copy the \"uuid\" shown at")
                                .foregroundStyle(.secondary)
                            Link("claude.ai/api/organizations", destination: Self.organizationsURL)
                        }
                        .font(.caption)
                        TextField("Organization ID (uuid)", text: $organizationId)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }
                    .padding(8)
                }

                GroupBox("OAuth Token (optional)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Tokens from claude setup-token can't read usage, so leave this blank unless you have a token that can.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        SecureField("OAuth Bearer Token", text: $oauthToken)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }
                    .padding(8)
                }

                if !statusMessage.isEmpty {
                    HStack(spacing: 6) {
                        if isChecking {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            // The icon carries the color and the meaning; the words stay readable.
                            Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(isSuccess ? Color.green : Color.red)
                        }
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(isChecking ? Color.secondary : Color.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal)
                }

                HStack {
                    Button("Save Configuration") {
                        saveConfig()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isChecking)

                    Button("Test Connection") {
                        Task { await checkConnection(afterSave: false) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isChecking || hasUnsavedChanges)
                }

                if hasUnsavedChanges {
                    Text("You have unsaved changes. Saving tests them too.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("Stored in your login keychain. Only this app and its widget can read it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
        }
    }

    /// Every account, with the one whose key is shown below picked out. Shown only when there's more than one.
    private var accountList: some View {
        GroupBox("Accounts") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(monitor.accounts) { account in
                    let isEditing = account.id == editingAccount?.id
                    HStack(spacing: 10) {
                        Image(systemName: isEditing ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(isEditing ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(account.name)
                                if account.id == monitor.main?.id {
                                    Text("Main")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                                }
                            }
                            Text(accountStatus(account))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Menu {
                            Button("Rename…") {
                                newName = account.name
                                renaming = account
                            }
                            Button("Make Main Account") { monitor.makeMainAccount(account.id) }
                                .disabled(account.id == monitor.main?.id)
                            Divider()
                            Button("Remove…", role: .destructive) { removing = account }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityLabel("Options for \(account.name)")
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .onTapGesture { editingAccountID = account.id }
                    .accessibilityAddTraits(isEditing ? [.isSelected, .isButton] : .isButton)
                    if account.id != monitor.accounts.last?.id { Divider() }
                }
                Text("The menu bar and the Claude Usage widget follow the main account. To show another account on the desktop, add the Claude Usage for One Account widget, then right-click it and choose Edit Widget.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
        }
    }

    private func accountStatus(_ account: AccountMonitor) -> String {
        if account.needsSetup { return "Not connected" }
        if let error = account.error { return ProblemCause(error).title }
        if let snapshot = account.snapshot {
            return ConnectionSummary.metricsLine(snapshot)
        }
        return "Loading…"
    }

    /// Test Connection uses the saved credentials, so it can't speak for fields that differ from them.
    private var hasUnsavedChanges: Bool {
        ConfigEditor.hasUnsavedChanges(oauthToken: oauthToken, sessionKey: sessionKey, organizationId: organizationId,
                                       saved: savedConfig)
    }

    // MARK: General

    private var generalTab: some View {
        Form {
            Section("Refresh") {
                Picker("Refresh usage every", selection: Binding(get: { monitor.refreshSeconds },
                                                                 set: { monitor.setRefreshInterval($0) })) {
                    ForEach(RefreshSchedule.choices, id: \.self) { seconds in
                        Text(RefreshSchedule.label(for: seconds)).tag(seconds)
                    }
                }
                Text("Applies to the menu bar and the widget.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            alertsSection

            Section {
                LabeledContent("Show the dashboard") {
                    KeyboardShortcuts.Recorder(for: .showDashboard)
                }
            } header: {
                Text("Keyboard shortcut")
            } footer: {
                Text("Press it in any app to bring up the dashboard. Leave it empty for no shortcut.")
                    .foregroundStyle(.secondary)
            }

            Section("Startup") {
                Toggle("Open at login", isOn: Binding(get: { loginItem.state == .on || loginItem.state == .needsApproval },
                                                      set: { loginItem.setEnabled($0) }))
                    .disabled(!loginItem.isInstalledCopy)
                loginStatus
            }

            Section("Usage history") {
                Toggle("Keep a history of readings for the dashboard", isOn: Binding(get: { monitor.isHistoryEnabled },
                                                                                   set: { monitor.setHistoryEnabled($0) }))
                Text("Percentages and reset times only, saved on this Mac for 90 days. Nothing is sent anywhere.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(historySummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear History…") { confirmingClearHistory = true }
                }
            }

            Section {
                HStack {
                    Spacer()
                    Button("Quit Claude Usage Widget") {
                        NSApplication.shared.terminate(nil)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Clear all saved usage history?", isPresented: $confirmingClearHistory) {
            Button("Clear History", role: .destructive) {
                monitor.clearHistory()
                updateHistorySummary()
            }
        } message: {
            Text("The dashboard's charts start again from the next reading. This can't be undone.")
        }
    }

    // MARK: Alerts

    private static let firstWarningChoices = [50, 60, 70, 75, 80, 85, 90]
    private static let secondWarningChoices = [90, 95, 98, 100]

    private var alertsSection: some View {
        let settings = monitor.alertSettings
        func update(_ change: (inout AlertSettings) -> Void) {
            var copy = settings
            change(&copy)
            monitor.setAlertSettings(copy)
        }
        // Two pickers stand in for the list of thresholds: the lowest is the first warning, the highest the second.
        let first = settings.thresholds.count > 1 ? settings.thresholds.first : settings.thresholds.first.flatMap { $0 < 90 ? $0 : nil }
        let second = settings.thresholds.count > 1 ? settings.thresholds.last : settings.thresholds.first.flatMap { $0 >= 90 ? $0 : nil }
        return Section {
            Toggle("Send alerts", isOn: Binding(get: { settings.isEnabled }, set: { value in update { $0.isEnabled = value } }))
            Group {
                Picker("First warning", selection: Binding(get: { first ?? 0 }, set: { value in
                    update { $0.thresholds = [value, second ?? 0].filter { $0 > 0 } }
                })) {
                    Text("Off").tag(0)
                    ForEach(Self.firstWarningChoices, id: \.self) { Text("At \($0)%").tag($0) }
                }
                Picker("Second warning", selection: Binding(get: { second ?? 0 }, set: { value in
                    update { $0.thresholds = [first ?? 0, value].filter { $0 > 0 } }
                })) {
                    Text("Off").tag(0)
                    ForEach(Self.secondWarningChoices, id: \.self) { Text("At \($0)%").tag($0) }
                }
                Toggle("When usage credits start paying", isOn: Binding(get: { settings.creditsStarted },
                                                                       set: { value in update { $0.creditsStarted = value } }))
                Toggle("When a limit past the first warning resets", isOn: Binding(get: { settings.limitReset },
                                                                                  set: { value in update { $0.limitReset = value } }))
            }
            .disabled(!settings.isEnabled)
            if alertCenter.isBlocked {
                HStack {
                    Label {
                        Text("Notifications for this app are off in System Settings.")
                    } icon: {
                        Image(systemName: "bell.slash").foregroundStyle(.orange)
                    }
                    Spacer()
                    Button("Open Notification Settings") { alertCenter.openSystemSettings() }
                }
                .font(.caption)
            }
            HStack {
                Spacer()
                Button("Send Test Alert") { alertCenter.sendTest() }
            }
        } header: {
            Text("Alerts")
        } footer: {
            Text("Each alert comes once per limit window, for every account and model limit.")
                .foregroundStyle(.secondary)
        }
        .task { await alertCenter.refreshPermission() }
    }

    private func updateHistorySummary() {
        let samples = monitor.accounts.flatMap { $0.history.load(now: Date()) }
        if let first = samples.min(by: { $0.at < $1.at }) {
            historySummary = "\(samples.count) readings since \(first.at.formatted(date: .abbreviated, time: .omitted))"
        } else {
            historySummary = "No readings saved yet"
        }
    }

    // MARK: About

    /// Which version is running and which code it was built from.
    private var aboutTab: some View {
        let build = AppVersion.current
        return Form {
            Section {
                LabeledContent("Version", value: "\(build.version) (\(build.build))")
                LabeledContent("Built", value: build.builtText())
                LabeledContent("Commit") {
                    if let commit = build.displayCommit {
                        HStack(spacing: 6) {
                            Text(commit)
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                            if build.isModified {
                                Text("includes uncommitted changes")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text("—").foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Branch", value: build.branch ?? "—")
            } header: {
                Text("Claude Usage Widget")
            } footer: {
                Text("Your usage history and settings stay on this Mac. Your session key is kept in your login keychain and sent only to claude.ai.")
                    .foregroundStyle(.secondary)
            }
            updatesSection
        }
        .formStyle(.grouped)
    }

    /// Whether a newer version is out, and how to get it.
    @ViewBuilder
    private var updatesSection: some View {
        Section {
            if let repository = updates.repository {
                LabeledContent("Status") {
                    if updates.isChecking {
                        ProgressView().controlSize(.small)
                    } else if let available = updates.available {
                        Label("Version \(available.version) is available", systemImage: "arrow.down.circle.fill")
                            .foregroundStyle(.tint)
                    } else if let problem = updates.problem {
                        Text(problem).foregroundStyle(.secondary)
                    } else if updates.lastChecked == nil {
                        Text("Not checked yet").foregroundStyle(.secondary)
                    } else {
                        Text("Up to date").foregroundStyle(.secondary)
                    }
                }
                if let lastChecked = updates.lastChecked {
                    LabeledContent("Last checked", value: lastChecked.formatted(.relative(presentation: .named)))
                }
                if let available = updates.available {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("To update, open Terminal in the folder you cloned and run:")
                        HStack {
                            Text(Self.updateCommand)
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer()
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(Self.updateCommand, forType: .string)
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                        Text("Or ask Claude Code to update Claude Usage Widget. Your settings, history, and saved key carry over.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let page = available.page ?? Optional(repository.releasesPage) {
                            Link("What's new in \(available.version)", destination: page)
                        }
                    }
                }
                HStack {
                    Toggle("Check for new versions once a day", isOn: Binding(get: { updates.isEnabled },
                                                                              set: { updates.setEnabled($0) }))
                    Spacer()
                    Button("Check Now") { Task { await updates.checkNow() } }
                        .disabled(updates.isChecking)
                }
            } else {
                Text("This copy wasn't built from a GitHub clone, so it can't check for new versions.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Updates")
        } footer: {
            if let repository = updates.repository {
                Text("Checks the latest release of github.com/\(repository.path). It sends no account details or usage.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static let updateCommand = "scripts/update-app.sh --pull"

    @ViewBuilder
    private var loginStatus: some View {
        Group {
            if !loginItem.isInstalledCopy {
                Text("This copy runs from a build folder. Install it with scripts/update-app.sh, then turn this on.")
            } else if loginItem.state == .needsApproval {
                HStack {
                    Text("Approve Claude Usage Widget in System Settings → General → Login Items.")
                    Button("Open Login Items") { loginItem.openLoginItemsSettings() }
                        .controlSize(.small)
                }
            } else if loginItem.state == .on {
                Text("Starts automatically when you log in.")
            } else if loginItem.state == .unavailable {
                Text("macOS can't register this copy as a login item.")
            }
            if let lastError = loginItem.lastError {
                Text("Couldn't change the login item: \(lastError)")
                    .foregroundStyle(.red)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    func saveConfig() {
        do {
            let outcome = try ConfigEditor.save(oauthToken: oauthToken, sessionKey: sessionKey,
                                                organizationId: organizationId, store: editingStore)
            logger.notice("Save: \(String(describing: outcome), privacy: .public)")
            loadConfig()
            monitor.credentialsChanged(for: editingStore.accountID)
            WidgetCenter.shared.reloadAllTimelines()
            switch outcome {
            case .saved:
                _ = paste.clearIfUnchanged()
                Task { await checkConnection(afterSave: true) }
            case .cleared:
                statusMessage = "Credentials removed from your keychain."
                isSuccess = true
                Task { await editingAccount?.refresh(trigger: .manual) }
            }
        } catch let error as ConfigValidationError {
            statusMessage = error.message
            isSuccess = false
        } catch let error as UsageError {
            logger.error("Save failed: \(error.message, privacy: .public)")
            statusMessage = error.message
            isSuccess = false
        } catch {
            statusMessage = "Couldn't finish saving: \(error.localizedDescription)"
            isSuccess = false
        }
    }

    /// Fetches usage now with the saved credentials and says what worked or what to fix.
    /// A rate-limit cooldown is honored even here; the check waits rather than retrying early.
    func checkConnection(afterSave: Bool) async {
        isChecking = true
        statusMessage = afterSave ? "Saved. Checking the connection…" : "Checking the connection…"
        let account = editingAccount
        let result = await account?.refresh(trigger: .connectionTest) ?? .failure(.noCredentials)
        var line = ConnectionSummary.message(for: result)
        if case .failure(.rateLimited) = result, let until = account?.cooldown?.until {
            let prefix = afterSave ? "Saved. " : ""
            line = ConnectionSummary.Line(
                text: "\(prefix)The usage service asked the app to wait. Next try at \(until.formatted(date: .omitted, time: .shortened)).",
                isSuccess: afterSave)
        }
        logger.notice("Connection check: \(line.isSuccess ? "ok" : "failed", privacy: .public)")
        statusMessage = line.text
        isSuccess = line.isSuccess
        isChecking = false
    }

    func loadConfig() {
        do {
            let config = try editingStore.load() ?? WidgetConfig()
            savedConfig = config
            oauthToken = config.oauthToken ?? ""
            loadedKey = config.sessionKey ?? ""
            sessionKey = loadedKey
            organizationId = config.organizationId ?? ""
        } catch let error as UsageError {
            statusMessage = error.message
            isSuccess = false
        } catch {
            statusMessage = "Couldn't read the keychain."
            isSuccess = false
        }
    }
}
