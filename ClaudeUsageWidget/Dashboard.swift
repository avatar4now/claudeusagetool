import AppKit
import SwiftUI

/// Connects the dashboard to the live monitor and loads the saved history.
struct Dashboard: View {
    @ObservedObject var monitor: UsageMonitor
    @Environment(\.openWindow) private var openWindow
    @AppStorage("dashboardRange") private var rangeRaw = HistoryRange.twoWeeks.rawValue
    @AppStorage(SettingsTab.storageKey) private var settingsTab = SettingsTab.account.rawValue
    @AppStorage("dashboardAccount") private var accountID = ""
    @State private var samples: [UsageSample] = []

    /// The chosen account, or the main one when the choice is gone.
    private var account: AccountMonitor? { monitor.account(accountID) ?? monitor.main }

    var body: some View {
        // Redraw every minute so "now", countdowns, and pace move between fetches.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            DashboardContent(
                snapshot: account?.snapshot,
                lastSuccessAt: account?.lastSuccessAt,
                error: account?.error,
                cooldown: account?.cooldown,
                isRefreshing: account?.isRefreshing ?? false,
                refreshSeconds: monitor.refreshSeconds,
                samples: samples,
                isHistoryEnabled: monitor.isHistoryEnabled,
                now: context.date,
                range: Binding(get: { HistoryRange(rawValue: rangeRaw) ?? .twoWeeks }, set: { rangeRaw = $0.rawValue }),
                appearance: monitor.appearance,
                needsSetup: account?.needsSetup ?? true,
                onSetUp: {
                    monitor.beginReconnecting(account?.id)
                    openWindow(id: AppWindow.setup)
                },
                onRefresh: { Task { await account?.refresh(trigger: .manual) } },
                onOpenSettings: { openWindow(id: AppWindow.settings) },
                onCustomize: {
                    settingsTab = SettingsTab.appearance.rawValue
                    openWindow(id: AppWindow.settings)
                },
                accounts: monitor.accounts.map { DashboardAccountChoice(id: $0.id, name: $0.name) },
                selectedAccount: Binding(get: { account?.id ?? "" }, set: { accountID = $0 })
            )
        }
        .frame(minWidth: 860, minHeight: 640, idealHeight: 860)
        .task(id: "\(account?.id ?? "")-\(account?.historyRevision ?? 0)") {
            samples = account?.history.load(now: Date()) ?? []
        }
        .enablesDashboardShortcut()
        .onAppear { WindowPresence.opened() }
        .onDisappear { WindowPresence.closed() }
    }
}
