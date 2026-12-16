import Foundation

/// A place in the app that a click on the widget opens. Carries no credentials, only which account to show.
enum AppLink: Equatable, Sendable {
    /// The dashboard, on this account, or on the main one when nil.
    case dashboard(account: String?)
    /// Settings, on the Account tab, with this account picked.
    case settings(account: String?)

    static let scheme = "claudeusage"

    var url: URL {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        switch self {
        case .dashboard(let account):
            parts.host = "dashboard"
            parts.queryItems = account.map { [URLQueryItem(name: "account", value: $0)] }
        case .settings(let account):
            parts.host = "settings"
            parts.queryItems = account.map { [URLQueryItem(name: "account", value: $0)] }
        }
        return parts.url ?? URL(string: "\(Self.scheme)://dashboard")!
    }

    init?(url: URL) {
        guard url.scheme == Self.scheme, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let account = parts.queryItems?.first { $0.name == "account" }?.value.flatMap { $0.isEmpty ? nil : $0 }
        switch parts.host {
        case "dashboard": self = .dashboard(account: account)
        case "settings": self = .settings(account: account)
        default: return nil
        }
    }
}
