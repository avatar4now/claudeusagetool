import AppKit
import Combine
import Foundation

enum RefreshTrigger: String {
    case automatic
    case manual
    case connectionTest
}

/// Runs every account's monitor, keeps the settings they share, and sends alerts. Views read the main account through
/// the same names they always have (snapshot, error, ...), and every account through `accounts`.
@MainActor
final class UsageMonitor: ObservableObject {
    /// The main account first, then the others in the order they were added.
    @Published private(set) var accounts: [AccountMonitor] = []
    @Published private(set) var refreshSeconds: Int
    @Published private(set) var menuBarMetric: MenuBarMetric
    /// Ticks every 30 seconds so the menu bar label re-evaluates staleness and reset times between fetches.
    @Published private(set) var clock = Date()
    @Published private(set) var isHistoryEnabled: Bool
    /// How the app, menu bar, and widget look.
    @Published private(set) var appearance: Appearance
    @Published private(set) var alertSettings: AlertSettings
    /// The account the next setup assistant run connects: nil for the main account, or another account's id.
    @Published var setupAccountID: String?
    /// True when that account is a new one, added alongside the others.
    @Published var setupAddsAccount = false

    let accountList: KeychainAccountListStore
    private(set) var isTerminating = false
    private var clockTask: Task<Void, Never>?
    private var accountChanges: [String: AnyCancellable] = [:]
    /// Alerts already sent, by account id, so each fires once per window.
    private var sentAlerts: [String: [String: Date]]

    private static let refreshKey = "refreshSeconds"
    private static let metricKey = "menuBarMetric"
    private static let historyKey = "keepHistory"
    private static let appearanceKey = "appearance"
    private static let alertsKey = "alerts"
    private static let sentAlertsKey = "alertsSent"

    init() {
        accountList = .forThisApp
        let defaults = UserDefaults.standard
        refreshSeconds = RefreshSchedule.sanitized(defaults.object(forKey: Self.refreshKey) as? Int)
        menuBarMetric = MenuBarMetric(rawValue: defaults.string(forKey: Self.metricKey) ?? "") ?? .auto
        isHistoryEnabled = defaults.object(forKey: Self.historyKey) as? Bool ?? true
        appearance = defaults.data(forKey: Self.appearanceKey).flatMap { try? JSONDecoder().decode(Appearance.self, from: $0) }
            ?? .standard
        alertSettings = defaults.data(forKey: Self.alertsKey).flatMap { try? JSONDecoder().decode(AlertSettings.self, from: $0) }
            ?? AlertSettings()
        sentAlerts = defaults.data(forKey: Self.sentAlertsKey)
            .flatMap { try? JSONDecoder().decode([String: [String: Date]].self, from: $0) } ?? [:]

        reloadAccounts()
        startClock()
        if alertSettings.isEnabled { AlertCenter.shared.requestPermissionIfNeeded() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appWillTerminate() }
        }
    }

    /// Clears the heartbeats so the widget starts fetching for itself as soon as the app quits.
    private func appWillTerminate() {
        isTerminating = true
        accounts.forEach { $0.appWillTerminate() }
    }

    private func startClock() {
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let monitor = self else { return }
                monitor.clock = Date()
            }
        }
    }

    // MARK: Accounts

    var main: AccountMonitor? { accounts.first }

    func account(_ id: String?) -> AccountMonitor? {
        guard let id else { return main }
        return accounts.first { $0.id == id }
    }

    var hasSeveralAccounts: Bool { accounts.count > 1 }

    /// Matches the monitors to the saved list: starts new accounts, stops removed ones, and follows renames and the
    /// main account. A keychain that can't be read leaves the monitors as they are.
    private func reloadAccounts() {
        var list: AccountList
        do {
            list = try accountList.load()
        } catch {
            if accounts.isEmpty {
                // Show the keychain's real error rather than a setup prompt.
                list = AccountList()
                list.insert(id: AccountList.defaultID, name: nil, config: WidgetConfig())
            } else {
                return
            }
        }
        var kept: [AccountMonitor] = []
        for account in list.accounts {
            if let existing = accounts.first(where: { $0.id == account.id }) {
                AccountMonitor.rename(existing, to: account.name)
                kept.append(existing)
            } else {
                let monitor = AccountMonitor(account: account, list: accountList, owner: self)
                accountChanges[account.id] = monitor.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
                kept.append(monitor)
                monitor.start()
            }
        }
        for removed in accounts where !kept.contains(where: { $0 === removed }) {
            accountChanges[removed.id] = nil
            removed.stopAndForget()
        }
        accounts = kept
    }

    /// Opens the setup assistant on a brand-new account. Its credentials are saved under this id.
    func beginAddingAccount() {
        // The first account keeps the storage names earlier versions used.
        setupAccountID = accounts.isEmpty ? nil : AccountList.makeID()
        setupAddsAccount = !accounts.isEmpty
    }

    /// Opens the setup assistant on an account that's already saved, to paste a new key for it.
    func beginReconnecting(_ id: String?) {
        setupAccountID = id == main?.id ? nil : id
        setupAddsAccount = false
    }

    /// The store the setup assistant saves into: a new account's, or the main account's.
    var setupStore: AccountCredentialStore {
        AccountCredentialStore(list: accountList, accountID: setupAccountID ?? main?.id ?? AccountList.defaultID)
    }

    func renameAccount(_ id: String, to name: String) {
        updateList { $0.rename(id, to: name) }
    }

    func makeMainAccount(_ id: String) {
        updateList { $0.makeMain(id) }
    }

    /// Removes the account, its credentials, its history, and the widget's copy of its numbers.
    func removeAccount(_ id: String) {
        updateList { $0.remove(id) }
        sentAlerts[id] = nil
        saveSentAlerts()
    }

    private func updateList(_ change: (inout AccountList) -> Void) {
        do {
            var list = try accountList.load()
            change(&list)
            try accountList.save(list)
        } catch {
            return
        }
        reloadAccounts()
    }

    // MARK: The main account, under the names the views already use

    var snapshot: UsageSnapshot? { main?.snapshot }
    var lastSuccessAt: Date? { main?.lastSuccessAt }
    var lastAttemptAt: Date? { main?.lastAttemptAt }
    var error: UsageError? { main?.error }
    var cooldown: Cooldown? { main?.cooldown }
    var isRefreshing: Bool { accounts.contains { $0.isRefreshing } }
    var historyRevision: Int { main?.historyRevision ?? 0 }
    var hasCredentials: Bool { main?.hasCredentials ?? false }
    var credentialsRevision: Int { main?.credentialsRevision ?? 0 }
    var history: UsageHistoryStore { main?.history ?? .forAccount(AccountList.defaultID) }
    var store: AccountCredentialStore { main?.store ?? AccountCredentialStore(list: accountList, accountID: AccountList.defaultID) }
    var isStale: Bool { main?.isStale ?? false }

    /// True when there's nothing to show because no account is connected yet.
    var needsSetup: Bool { main?.needsSetup ?? true }

    var headline: Headline {
        Headline.make(for: snapshot, metric: menuBarMetric, warningAt: Double(appearance.redAt))
    }

    // MARK: Settings

    /// Saves a new look and hands it to the widget, which redraws with it.
    func setAppearance(_ newValue: Appearance) {
        let value = newValue.sanitized()
        guard value != appearance else { return }
        appearance = value
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: Self.appearanceKey)
        }
        accounts.forEach { $0.publishToWidget() }
    }

    /// Changes how often both the menu bar and the widget refresh.
    func setRefreshInterval(_ seconds: Int) {
        let value = RefreshSchedule.sanitized(seconds)
        guard value != refreshSeconds else { return }
        refreshSeconds = value
        UserDefaults.standard.set(value, forKey: Self.refreshKey)
        accounts.forEach {
            $0.scheduleNextRefresh()
            $0.publishToWidget()
        }
    }

    /// Turns the usage history on or off. Turning it off keeps what's saved until Clear History is used.
    func setHistoryEnabled(_ enabled: Bool) {
        isHistoryEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.historyKey)
    }

    func clearHistory() {
        accounts.forEach { $0.clearHistory() }
    }

    func setMenuBarMetric(_ metric: MenuBarMetric) {
        menuBarMetric = metric
        UserDefaults.standard.set(metric.rawValue, forKey: Self.metricKey)
    }

    func setAlertSettings(_ newValue: AlertSettings) {
        let value = newValue.sanitized()
        guard value != alertSettings else { return }
        alertSettings = value
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: Self.alertsKey)
        }
        if value.isEnabled { AlertCenter.shared.requestPermissionIfNeeded() }
    }

    // MARK: Refreshing and credentials

    /// Refreshes every account. Each keeps its own cooldown.
    @discardableResult
    func refresh(trigger: RefreshTrigger) async -> Result<UsageReport, UsageError> {
        var mainResult: Result<UsageReport, UsageError> = .failure(.noCredentials)
        for account in accounts {
            let result = await account.refresh(trigger: trigger)
            if account === main { mainResult = result }
        }
        return mainResult
    }

    /// Call after credentials are saved or removed, in Settings or the setup assistant. Picks up a new account, then
    /// lets the changed account drop numbers fetched with its old credentials.
    func credentialsChanged(for id: String? = nil) {
        reloadAccounts()
        account(id ?? setupAccountID)?.credentialsChanged()
    }

    /// Takes a reading that setup already fetched with the credentials it just saved.
    func adopt(_ report: UsageReport, for id: String? = nil) {
        account(id ?? setupAccountID)?.adopt(report)
    }

    // MARK: Alerts

    /// Called by each account after a successful reading.
    func account(_ account: AccountMonitor, read snapshot: UsageSnapshot, previous: UsageSnapshot?) {
        let check = AlertPolicy.check(snapshot, previous: previous, settings: alertSettings,
                                      sent: sentAlerts[account.id] ?? [:],
                                      accountName: hasSeveralAccounts ? account.name : nil, now: Date())
        if check.sent != sentAlerts[account.id] ?? [:] {
            sentAlerts[account.id] = check.sent
            saveSentAlerts()
        }
        check.alerts.forEach { AlertCenter.shared.post($0) }
    }

    private func saveSentAlerts() {
        if let data = try? JSONEncoder().encode(sentAlerts) {
            UserDefaults.standard.set(data, forKey: Self.sentAlertsKey)
        }
    }
}

enum AppBundle {
    /// The widget extension embedded in this app. It is the only other program allowed to read the keychain items.
    static var widgetExtensionURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/PlugIns/ClaudeUsageWidgetExtension.appex")
    }
}

extension KeychainCredentialStore {
    static var forThisApp: KeychainCredentialStore {
        KeychainCredentialStore(trustedBundleURLs: [AppBundle.widgetExtensionURL])
    }
}

extension KeychainAccountListStore {
    static var forThisApp: KeychainAccountListStore {
        KeychainAccountListStore(item: .forThisApp)
    }
}

enum AppWindow {
    static let dashboard = "dashboard"
    static let settings = "settings"
    static let setup = "setup"
}

/// The tabs of the Settings window. The selected tab is remembered, and other windows can pick one before opening it.
enum SettingsTab: String, CaseIterable {
    case account
    case appearance
    case general
    case about

    static let storageKey = "settingsTab"
}

/// Shows the app in the Dock and app switcher while any of its windows is open, and hides it again when they close.
@MainActor
enum WindowPresence {
    private static var openCount = 0

    static func opened() {
        openCount += 1
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()
    }

    static func closed() {
        openCount = max(0, openCount - 1)
        if openCount == 0 { NSApplication.shared.setActivationPolicy(.accessory) }
    }
}

enum AppLaunch {
    /// The setup assistant opens by itself only when no account is connected yet. Worked out once, at launch,
    /// because it only decides which window opens first.
    static let needsSetup: Bool = {
        guard let list = try? KeychainAccountListStore.forThisApp.load() else { return false }
        return list.accounts.allSatisfy { $0.config.isEmpty }
    }()
}

enum AppVersion {
    /// The running app's version and the code it was built from, read from its own Info.plist.
    static let current = BuildInfo(infoDictionary: Bundle.main.infoDictionary)
}
