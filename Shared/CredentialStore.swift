import Foundation
import Security

/// Where the widget's credentials live. The app and widget use the keychain; tests use an in-memory stand-in.
protocol CredentialStoring {
    func load() throws -> WidgetConfig?
    func save(_ config: WidgetConfig) throws
    func delete() throws
}

/// Keeps the credentials in one item in your login keychain.
///
/// Who can read it: the item's access list names exactly two programs, this app and its widget.
/// Any other program, even one running under your account, gets a macOS password prompt instead of the secret.
/// Trust is tied to each program's code signature (bundle ID plus signing certificate), so rebuilding
/// or moving the app keeps working.
///
/// Why the classic login keychain rather than the newer "data protection" keychain: sharing a
/// data-protection item between an app and its widget needs a provisioning profile, which a free
/// Personal Team can't provide (tested 2026-09-14, it fails with -34018 "missing entitlement").
/// The access-list functions below are marked deprecated by Apple but remain the only way to share
/// a classic keychain item between two programs without prompting.
struct KeychainCredentialStore: CredentialStoring {
    var service = "dev.huan.ClaudeUsageWidget"
    var account = "widget-config"
    /// Programs besides the caller that may read the item, such as the widget extension inside the app.
    var trustedBundleURLs: [URL] = []

    static let label = "Claude Usage Widget"

    /// Makes keychain calls fail with an error instead of showing a dialog.
    /// The widget runs in the background, where a dialog would be confusing or invisible.
    static func preventKeychainDialogs() {
        _ = SecKeychainSetUserInteractionAllowed(false)
    }

    private var baseQuery: [String: Any] {
        keychainQuery(service: service, account: account)
    }

    func load() throws -> WidgetConfig? {
        guard let data = try readKeychainData(baseQuery) else { return nil }
        do {
            return try WidgetConfig.decode(data)
        } catch {
            throw UsageError.keychain(errSecDecode)
        }
    }

    func save(_ config: WidgetConfig) throws {
        try saveData(config.encoded())
    }

    /// The item's raw contents, which since version 1.8 hold the account list.
    func loadData() throws -> Data? {
        try readKeychainData(baseQuery)
    }

    func saveData(_ data: Data) throws {
        // Build the access list first, so a problem there leaves the existing item untouched.
        let access = try makeKeychainAccess(label: Self.label, trusting: trustedBundleURLs)
        try delete()
        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccess as String] = access
        query[kSecAttrLabel as String] = Self.label
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw UsageError.keychain(status) }
    }

    func delete() throws {
        try deleteKeychainItem(baseQuery)
    }
}

/// Every account, in the item that held the single account before version 1.8. See AccountList.
struct KeychainAccountListStore: AccountListStoring {
    var item: KeychainCredentialStore

    func load() throws -> AccountList {
        guard let data = try item.loadData() else { return AccountList() }
        do {
            return try AccountList.decode(data)
        } catch {
            throw UsageError.keychain(errSecDecode)
        }
    }

    func save(_ list: AccountList) throws {
        if list.accounts.isEmpty {
            try item.delete()
        } else {
            try item.saveData(list.encoded())
        }
    }
}

/// The latest usage numbers and refresh interval, passed from the app to the widget.
///
/// These aren't secret. They live in the keychain only because it is the one store both sandboxed programs
/// can reach without a provisioning profile, and they use the same two-program access list as the credentials.
struct KeychainUsageStateStore {
    var service = "dev.huan.ClaudeUsageWidget"
    var account = "usage-state"
    var trustedBundleURLs: [URL] = []

    static let label = "Claude Usage Widget (latest usage)"

    private var baseQuery: [String: Any] {
        keychainQuery(service: service, account: account)
    }

    /// Returns nil when there is nothing usable, so the widget falls back to fetching for itself.
    func load() -> SharedUsageState? {
        guard let data = try? readKeychainData(baseQuery) else { return nil }
        return try? SharedUsageState.decode(data)
    }

    /// Updates the item in place when it exists, which is cheaper than rebuilding its access list every refresh.
    func save(_ state: SharedUsageState) throws {
        let data = try state.encoded()
        let updated = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw UsageError.keychain(updated) }

        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccess as String] = try makeKeychainAccess(label: Self.label, trusting: trustedBundleURLs)
        query[kSecAttrLabel as String] = Self.label
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw UsageError.keychain(status) }
    }

    func delete() throws {
        try deleteKeychainItem(baseQuery)
    }
}

// MARK: - Keychain helpers

private func keychainQuery(service: String, account: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: service,
     kSecAttrAccount as String: account]
}

/// The item's data, or nil when there is no such item.
private func readKeychainData(_ baseQuery: [String: Any]) throws -> Data? {
    var query = baseQuery
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else { throw UsageError.keychain(status) }
    return data
}

private func deleteKeychainItem(_ baseQuery: [String: Any]) throws {
    let status = SecItemDelete(baseQuery as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw UsageError.keychain(status) }
}

/// An access list that trusts the calling program plus every bundle in `bundleURLs`.
private func makeKeychainAccess(label: String, trusting bundleURLs: [URL]) throws -> SecAccess {
    var applications: [SecTrustedApplication] = []
    var selfApplication: SecTrustedApplication?
    var status = SecTrustedApplicationCreateFromPath(nil, &selfApplication)
    guard status == errSecSuccess, let selfApplication else { throw UsageError.keychain(status) }
    applications.append(selfApplication)

    for url in bundleURLs {
        var application: SecTrustedApplication?
        status = SecTrustedApplicationCreateFromPath(url.path, &application)
        guard status == errSecSuccess, let application else { throw UsageError.keychain(status) }
        applications.append(application)
    }

    var access: SecAccess?
    status = SecAccessCreate(label as CFString, applications as CFArray, &access)
    guard status == errSecSuccess, let access else { throw UsageError.keychain(status) }
    return access
}
