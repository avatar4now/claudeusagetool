import Foundation

/// One Claude account the app watches.
struct Account: Codable, Equatable, Sendable, Identifiable {
    /// Random and not secret. Names the account's history file and the widget's copy of its numbers.
    var id: String
    var name: String
    var config: WidgetConfig
}

/// An account's id and name, which is all the widget's account picker ever sees.
struct AccountSummary: Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    let isMain: Bool
}

/// Every account, kept in the keychain item that held the one account before version 1.8.
///
/// The main account leads the list. Its credentials are also written at the top level of the item, where
/// version 1.7 and earlier look for them, so going back to an older version keeps the main account working.
struct AccountList: Equatable, Sendable {
    static let schemaVersion = 2
    /// The id of an account moved from an earlier version, so its history file and widget numbers keep their names.
    static let defaultID = "default"
    static let maximumNameLength = 40

    private(set) var accounts: [Account] = []

    init() {}

    var main: Account? { accounts.first }

    func account(_ id: String) -> Account? {
        accounts.first { $0.id == id }
    }

    var summaries: [AccountSummary] {
        accounts.map { AccountSummary(id: $0.id, name: $0.name, isMain: $0.id == main?.id) }
    }

    // MARK: Changes

    /// Adds an account with a fresh id. A blank name becomes the first free "Account N".
    @discardableResult
    mutating func add(name: String?, config: WidgetConfig, makeID: () -> String = AccountList.makeID) -> Account {
        var id = makeID()
        while id.isEmpty || id == Self.defaultID || account(id) != nil { id = Self.makeID() }
        return insert(id: id, name: name, config: config)
    }

    /// Adds an account under an id the caller chose, such as the one an older version's account moves into.
    @discardableResult
    mutating func insert(id: String, name: String?, config: WidgetConfig) -> Account {
        let account = Account(id: id, name: Self.cleanName(name) ?? nextDefaultName(), config: config)
        accounts.append(account)
        return account
    }

    mutating func remove(_ id: String) {
        accounts.removeAll { $0.id == id }
    }

    mutating func rename(_ id: String, to name: String) {
        guard let index = accounts.firstIndex(where: { $0.id == id }), let clean = Self.cleanName(name) else { return }
        accounts[index].name = clean
    }

    mutating func makeMain(_ id: String) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts.insert(accounts.remove(at: index), at: 0)
    }

    /// Replaces one account's credentials, adding the account if it isn't in the list yet.
    mutating func setConfig(_ config: WidgetConfig, for id: String) {
        if let index = accounts.firstIndex(where: { $0.id == id }) {
            accounts[index].config = config
        } else {
            insert(id: id, name: nil, config: config)
        }
    }

    /// "Account 1", "Account 2", ...: the first one not already taken.
    func nextDefaultName() -> String {
        let taken = Set(accounts.map(\.name))
        var number = 1
        while taken.contains("Account \(number)") { number += 1 }
        return "Account \(number)"
    }

    /// Eight random hex characters: enough to tell a handful of accounts apart, and nothing to do with the account.
    nonisolated static func makeID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }

    private static func cleanName(_ name: String?) -> String? {
        name?.trimmedNonEmpty.map { String($0.prefix(maximumNameLength)) }
    }

    // MARK: Saving

    /// Every field is optional, so one missing value can't make the whole list unreadable.
    private struct StoredAccount: Codable {
        var id: String?
        var name: String?
        var config: WidgetConfig?
    }

    private struct Stored: Codable {
        var schemaVersion: Int?
        var mainID: String?
        var accounts: [StoredAccount]?
        // The main account's credentials, for versions before 1.8.
        var oauthToken: String?
        var sessionKey: String?
        var organizationId: String?
        var generation: String?
    }

    func encoded() throws -> Data {
        let main = self.main?.config ?? WidgetConfig()
        let stored = Stored(schemaVersion: Self.schemaVersion, mainID: self.main?.id,
                            accounts: accounts.map { StoredAccount(id: $0.id, name: $0.name, config: $0.config) },
                            oauthToken: main.oauthToken, sessionKey: main.sessionKey,
                            organizationId: main.organizationId, generation: main.generation)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(stored)
    }

    /// Reads a saved list, or the single config an earlier version saved. Unknown keys are ignored, blank values
    /// count as missing, and repeated or nameless entries are tidied rather than rejected.
    static func decode(_ data: Data) throws -> AccountList {
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        var list = AccountList()
        guard let entries = stored.accounts else {
            let legacy = try WidgetConfig.decode(data)
            if !legacy.isEmpty || legacy.organizationId != nil {
                list.insert(id: defaultID, name: nil, config: legacy)
            }
            return list
        }
        for entry in entries {
            let id = entry.id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !id.isEmpty, list.account(id) == nil else { continue }
            let config = try WidgetConfig.decode(JSONEncoder().encode(entry.config ?? WidgetConfig()))
            list.insert(id: id, name: entry.name, config: config)
        }
        if let mainID = stored.mainID { list.makeMain(mainID) }
        return list
    }
}

/// Where each account keeps the things that aren't credentials.
enum AccountStorage {
    static func historyFileName(for id: String) -> String {
        id == AccountList.defaultID ? "usage-history.jsonl" : "usage-history-\(id).jsonl"
    }

    /// The keychain account of the item that passes the account's numbers to the widget.
    static func stateItemAccount(for id: String) -> String {
        id == AccountList.defaultID ? "usage-state" : "usage-state-\(id)"
    }
}

/// Reads and writes the whole account list.
protocol AccountListStoring {
    func load() throws -> AccountList
    /// Saving an empty list removes the stored item.
    func save(_ list: AccountList) throws
}

/// One account's credentials, read from and written into the shared list, so the setup assistant and Settings can
/// work on any account exactly as they did on the only one.
struct AccountCredentialStore: CredentialStoring {
    let list: AccountListStoring
    let accountID: String

    func load() throws -> WidgetConfig? {
        try list.load().account(accountID)?.config
    }

    func save(_ config: WidgetConfig) throws {
        var accounts = try list.load()
        accounts.setConfig(config, for: accountID)
        try list.save(accounts)
    }

    /// Clears the account's credentials but keeps the account, so it can be set up again or removed on purpose.
    func delete() throws {
        var accounts = try list.load()
        guard accounts.account(accountID) != nil else { return }
        accounts.setConfig(WidgetConfig(), for: accountID)
        try list.save(accounts)
    }
}
