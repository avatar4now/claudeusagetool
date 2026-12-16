import XCTest
@testable import UsageCore

/// Several Claude accounts, kept in the keychain item that has always held one.
final class AccountListTests: XCTestCase {
    let personal = WidgetConfig(oauthToken: "token-a", generation: "gen-a")
    let work = WidgetConfig(sessionKey: "key-b", organizationId: "4f2b1c3d-0000-4000-8000-000000000001", generation: "gen-b")

    func ids(_ prefix: String = "id") -> () -> String {
        var count = 0
        return { count += 1; return "\(prefix)\(count)" }
    }

    // MARK: Moving from one account

    func testASingleSavedConfigBecomesTheMainAccountUnderItsOldStorageNames() throws {
        let list = try AccountList.decode(personal.encoded())
        XCTAssertEqual(list.accounts, [Account(id: "default", name: "Account 1", config: personal)])
        XCTAssertEqual(list.main?.id, "default")
        XCTAssertEqual(AccountStorage.historyFileName(for: "default"), "usage-history.jsonl", "history stays where it was")
        XCTAssertEqual(AccountStorage.stateItemAccount(for: "default"), "usage-state", "so does the widget's copy")
        XCTAssertEqual(AccountStorage.historyFileName(for: "x1"), "usage-history-x1.jsonl")
        XCTAssertEqual(AccountStorage.stateItemAccount(for: "x1"), "usage-state-x1")
    }

    func testNothingSavedMeansNoAccounts() throws {
        XCTAssertTrue(try AccountList.decode(Data(#"{"oauthToken":"  "}"#.utf8)).accounts.isEmpty)
        XCTAssertTrue(try AccountList.decode(Data("{}".utf8)).accounts.isEmpty)
    }

    // MARK: Saving

    func testSavedListsReadBackAndOlderVersionsStillFindTheMainAccount() throws {
        var list = AccountList()
        let next = ids()
        list.add(name: nil, config: personal, makeID: next)
        list.add(name: "Work", config: work, makeID: next)
        let data = try list.encoded()
        XCTAssertEqual(try AccountList.decode(data), list)
        XCTAssertEqual(try WidgetConfig.decode(data), personal, "version 1.7 reads the main account's fields at the top")
        list.makeMain("id2")
        XCTAssertEqual(try WidgetConfig.decode(list.encoded()), work)
        XCTAssertEqual(try AccountList.decode(list.encoded()).main?.name, "Work")
    }

    func testReadsDamagedListsAsWellAsItCan() throws {
        let data = Data("""
        {"schemaVersion":2,"mainID":"gone","accounts":[
          {"id":"a","name":" ","config":{"oauthToken":"t"}},
          {"id":"a","name":"Copy","config":{"oauthToken":"u"}},
          {"id":"","name":"No id","config":{}},
          {"id":"b","name":"Work","config":{"sessionKey":"  "}}]}
        """.utf8)
        let list = try AccountList.decode(data)
        XCTAssertEqual(list.accounts.map(\.id), ["a", "b"], "repeats and accounts without an id are dropped")
        XCTAssertEqual(list.accounts.map(\.name), ["Account 1", "Work"], "a blank name gets a default")
        XCTAssertEqual(list.main?.id, "a", "an unknown main account falls back to the first")
        XCTAssertNil(list.accounts[1].config.sessionKey, "blank values count as missing")
    }

    // MARK: Changing the list

    func testNewAccountsGetUniqueIDsAndTheFirstFreeDefaultName() {
        var list = AccountList()
        let first = list.add(name: "  ", config: personal, makeID: { "same" })
        let second = list.add(name: nil, config: work, makeID: { "same" })
        XCTAssertEqual(first.name, "Account 1")
        XCTAssertNotEqual(first.id, second.id, "a repeated id is never reused")
        XCTAssertEqual(second.name, "Account 2")
        list.remove(first.id)
        XCTAssertEqual(list.add(name: nil, config: personal, makeID: ids("n")).name, "Account 1")
        XCTAssertNotEqual(list.add(name: nil, config: personal, makeID: { "default" }).id, "default",
                          "only an account moved from an earlier version is called default")
    }

    func testRemovingTheMainAccountPromotesTheNextOne() {
        var list = AccountList()
        let next = ids()
        list.add(name: "A", config: personal, makeID: next)
        list.add(name: "B", config: work, makeID: next)
        list.remove("id1")
        XCTAssertEqual(list.main?.name, "B")
        list.remove("id2")
        XCTAssertNil(list.main)
        XCTAssertTrue(list.accounts.isEmpty)
    }

    func testMakingAnAccountMainMovesItFirst() {
        var list = AccountList()
        let next = ids()
        list.add(name: "A", config: personal, makeID: next)
        list.add(name: "B", config: work, makeID: next)
        list.makeMain("id2")
        XCTAssertEqual(list.accounts.map(\.name), ["B", "A"], "the main account leads every list")
        list.makeMain("missing")
        XCTAssertEqual(list.main?.name, "B")
    }

    func testRenamingTrimsAndIgnoresBlanks() {
        var list = AccountList()
        list.add(name: "A", config: personal, makeID: ids())
        list.rename("id1", to: "  Personal  ")
        XCTAssertEqual(list.main?.name, "Personal")
        list.rename("id1", to: "   ")
        XCTAssertEqual(list.main?.name, "Personal")
        list.rename("id1", to: String(repeating: "x", count: 80))
        XCTAssertEqual(list.main?.name.count, AccountList.maximumNameLength)
    }

    // MARK: One account's credentials

    func testEachAccountsCredentialsAreSavedOnTheirOwn() throws {
        let keychain = MemoryAccountListStore()
        let main = AccountCredentialStore(list: keychain, accountID: "default")
        try main.save(personal)
        XCTAssertEqual(try keychain.load().accounts.map(\.name), ["Account 1"], "saving to a new account adds it")
        let other = AccountCredentialStore(list: keychain, accountID: "w1")
        try other.save(work)
        XCTAssertEqual(try main.load(), personal)
        XCTAssertEqual(try other.load(), work)
        try other.delete()
        XCTAssertNil(try other.load()?.sessionKey, "clearing an account's fields keeps the account itself")
        XCTAssertEqual(try keychain.load().accounts.count, 2)
        XCTAssertEqual(try main.load(), personal)
    }

    func testRemovingTheLastAccountDeletesTheKeychainItem() throws {
        let keychain = MemoryAccountListStore()
        try AccountCredentialStore(list: keychain, accountID: "default").save(personal)
        var list = try keychain.load()
        list.remove("default")
        try keychain.save(list)
        XCTAssertNil(keychain.data, "nothing is left behind")
    }

    func testOnlyNamesReachTheWidgetsAccountPicker() throws {
        var list = AccountList()
        list.add(name: "Personal", config: personal, makeID: ids())
        XCTAssertEqual(list.summaries, [AccountSummary(id: "id1", name: "Personal", isMain: true)])
    }
}

/// Stands in for the keychain item in tests.
final class MemoryAccountListStore: AccountListStoring {
    var data: Data?

    func load() throws -> AccountList {
        try data.map(AccountList.decode) ?? AccountList()
    }

    func save(_ list: AccountList) throws {
        data = list.accounts.isEmpty ? nil : try list.encoded()
    }
}
