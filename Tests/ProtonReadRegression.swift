import Foundation

// No Security.framework calls, disk mail cache, app entry point or window.
enum Keychain {
    private static let lock = NSLock()
    private static var values: [String: String] = [:]
    static var rejectingWrites = false
    static func warm() throws {}
    static func get(_ key: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }; return values[key]
    }
    @discardableResult static func set(_ key: String, _ value: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !rejectingWrites else { return false }
        values[key] = value.isEmpty ? nil : value
        return true
    }
    static func translationAPIKey() throws -> String? { nil }
    @discardableResult static func setTranslationAPIKey(_ value: String) -> Bool { false }
}
enum MailCache {
    static func load() -> [Mail] { [] }
    static func save(_ mails: [Mail]) {}
    static func saveChecked(_ mails: [Mail]) throws {}
    static func clear() {}
}
@MainActor enum MainWindow { static func show() { preconditionFailure("No windows in this test") } }

actor ReadRemote: ProtonSyncRemote {
    var failure: ProtonHelperError?
    var calls = 0
    var pause = false
    var failID: String?
    func configure(failure: ProtonHelperError? = nil, pause: Bool = false, failID: String? = nil) {
        self.failure = failure; self.pause = pause; self.failID = failID
    }
    func count() -> Int { calls }
    func markRead(id: String) async throws {
        calls += 1
        if pause { try await Task.sleep(for: .milliseconds(80)) }
        if let failure { throw failure }
        if id == failID { throw ProtonHelperError.network }
    }
    func latest() async throws -> String { throw ProtonHelperError.unknownMethod }
    func labels() async throws -> [ProtonLabel] { throw ProtonHelperError.unknownMethod }
    func snapshot(after: String) async throws -> [String] { throw ProtonHelperError.unknownMethod }
    func metadata(id: String) async throws -> ProtonSyncMetadata { throw ProtonHelperError.unknownMethod }
    func decrypt(id: String) async throws -> ProtonMessageBody { throw ProtonHelperError.unknownMethod }
    func events(cursor: String) async throws -> ProtonEventPage { throw ProtonHelperError.unknownMethod }
}

actor RacingReadRemote: ProtonSyncRemote {
    var fetchingBody = false
    var released = false
    var changed = false
    func waiting() -> Bool { fetchingBody }
    func release() { released = true }
    func emitChange() { changed = true }
    func markRead(id: String) async throws {}
    func latest() async throws -> String { "cursor" }
    func labels() async throws -> [ProtonLabel] { [] }
    func snapshot(after: String) async throws -> [String] { after.isEmpty ? ["a"] : [] }
    func metadata(id: String) async throws -> ProtonSyncMetadata {
        ProtonSyncMetadata(id: id, subject: "Synthetic", time: 1, unread: true, sender_name: "", sender_email: "", to: [], labels: ["0", "10"], size: 0)
    }
    func decrypt(id: String) async throws -> ProtonMessageBody {
        fetchingBody = true
        while !released { try await Task.sleep(for: .milliseconds(5)) }
        return ProtonMessageBody(body: "Synthetic", mimeType: "text/plain")
    }
    func events(cursor: String) async throws -> ProtonEventPage {
        defer { changed = false }
        return ProtonEventPage(cursor: cursor, more: false, reset: false, changes: changed ? [.init(id: "a", deleted: false)] : [])
    }
}

extension LocalEngine {
    func readFixture(_ email: String, remote: any ProtonSyncRemote) throws {
        if store == nil {
            store = try Store(path: ":memory:")
            for sql in Self.schema { try store!.run(sql) }
        }
        try db().run("INSERT OR IGNORE INTO accounts(email,kind) VALUES(?,'proton')", [.text(email)])
        protonSessions[email] = remote
        for id in ["a", "b"] {
            try db().run("INSERT OR REPLACE INTO messages(account,id,labels,unread,starred,status,seq) VALUES(?,?,?,1,1,'inbox',0)",
                         [.text(email), .text(id), .text(labelsJSON(["INBOX", "UNREAD", "STARRED", "proton:folder"]))])
        }
    }
    func unreadFixture(_ email: String, _ id: String = "a") throws -> Int {
        try db().query("SELECT unread FROM messages WHERE account=? AND id=?", [.text(email), .text(id)]).first?["unread"]?.int ?? -1
    }
    func readOnlyFixture(_ enabled: Bool) throws { try db().run("PRAGMA query_only=" + (enabled ? "ON" : "OFF")) }
    func corruptLabelsFixture(_ email: String) throws {
        try db().run("UPDATE messages SET labels='synthetic invalid JSON' WHERE account=? AND id='a'", [.text(email)])
    }
}

@main @MainActor struct ProtonReadRegression {
    struct Failure: Error { let message: String }
    static func expect(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(message: message) }
    }
    static func fails(_ work: () async throws -> Void) async throws {
        do { try await work() } catch { return }
        throw Failure(message: "expected failure")
    }
    static func waitFor(_ predicate: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure(message: "bounded wait expired")
    }
    static func main() async throws {
        try AppSupport.assertProcessSupportIsIsolated()
        let email = "fixture" + "@example.test"
        UserDefaults.standard.setVolatileDomain([
            "gmailAccounts": [String](), "imapAccounts": [String](), "protonAccounts": [email],
            "hiddenAccounts": [String](), "protonProxyMode": "direct",
        ], forName: UserDefaults.argumentDomain)
        CorePreferences.defaults = UserDefaults.standard
        try await engineCases(email)
        try await sessionCases(email)
        try await appStateCases(email)
        print("PASS: headless synthetic Proton read; no real Proton synchronization claimed")
    }
    static func engineCases(_ email: String) async throws {
        let engine = LocalEngine(), remote = ReadRemote()
        try await engine.readFixture(email, remote: remote)
        let other = "other" + "@example.test", otherRemote = ReadRemote()
        try await engine.readFixture(other, remote: otherRemote)
        for (add, remove, trash) in [(["UNREAD"], [String](), false), (["STARRED"], [String](), false),
                                     ([String](), ["INBOX"], false), ([String](), ["UNREAD", "STARRED"], false),
                                     ([String](), ["UNREAD"], true)] {
            try await fails { try await engine.modify(account: email, ids: ["a"], add: add, remove: remove, trash: trash) }
        }
        try await fails { _ = try await engine.unsubscribe(account: email, id: "a") }
        try await fails { try await engine.mute(account: email, sender: "synthetic", id: "a") }
        try expect(await remote.count() == 0, "other mutations must never reach remote")
        await remote.configure(failure: .network)
        try await fails { try await engine.modify(account: email, ids: ["a"], add: [], remove: ["UNREAD"]) }
        try expect(try await engine.unreadFixture(email) == 1, "failed write changed local state")
        await remote.configure()
        try await engine.modify(account: email, ids: ["a", "a"], add: [], remove: ["UNREAD"])
        try expect(try await engine.unreadFixture(email) == 0, "retry did not update local read flag")
        let labels = await engine.storedLabels(email, "a")
        try expect(Set(labels) == Set(["INBOX", "STARRED", "proton:folder"]), "other labels changed")
        try expect(await remote.count() == 2, "duplicate IDs or automatic retry")
        try expect(try await engine.unreadFixture(email, "b") == 1, "another message changed")
        try expect(try await engine.unreadFixture(other) == 1, "another account changed")
        try expect(await otherRemote.count() == 0, "wrong account helper used")

        try await engine.readFixture(email, remote: remote)
        await remote.configure(failID: "b")
        try await fails { try await engine.modify(account: email, ids: ["a", "b"], add: [], remove: ["UNREAD"]) }
        try expect(try await engine.unreadFixture(email, "a") == 0, "confirmed partial success lost")
        try expect(try await engine.unreadFixture(email, "b") == 1, "failed batch item changed locally")
        await remote.configure()
        try await engine.modify(account: email, ids: ["a", "b"], add: [], remove: ["UNREAD"])
        try expect(try await engine.unreadFixture(email, "b") == 0, "batch retry failed")

        try await engine.readFixture(email, remote: remote)
        try await engine.readOnlyFixture(true)
        try await fails { try await engine.modify(account: email, ids: ["a"], add: [], remove: ["UNREAD"]) }
        try expect(try await engine.unreadFixture(email) == 1, "SQLite failure was hidden")
        try await engine.readOnlyFixture(false)
        try await engine.modify(account: email, ids: ["a"], add: [], remove: ["UNREAD"])
        try await engine.readFixture(email, remote: remote)
        try await engine.corruptLabelsFixture(email)
        do {
            try await engine.modify(account: email, ids: ["a"], add: [], remove: ["UNREAD"])
            throw Failure(message: "corrupt labels were replaced silently")
        } catch let error as ArchiveClient.Failure {
            try expect(error.message == "已读状态未保存，请刷新或重试", "local diagnostics leaked")
        }
        try expect(try await engine.unreadFixture(email) == 1, "corrupt state was committed")

        try await engine.readFixture(email, remote: remote)
        await remote.configure(pause: true)
        let previous = await remote.count()
        let write = Task { try await engine.modify(account: email, ids: ["a"], add: [], remove: ["UNREAD"]) }
        try await waitFor { await remote.count() > previous }
        let replacement = ReadRemote()
        try await engine.readFixture(email, remote: replacement)
        try await fails { try await write.value }
        try expect(try await engine.unreadFixture(email) == 1, "replaced session wrote local state")
        let racing = RacingReadRemote()
        try await engine.readFixture(email, remote: racing)
        let pull = Task { try await engine.pullProton(email, remote: racing) }
        try await waitFor { await racing.waiting() }
        try await engine.modify(account: email, ids: ["a"], add: [], remove: ["UNREAD"])
        await racing.release()
        try await pull.value
        try expect(try await engine.unreadFixture(email) == 0, "in-flight stale fetch undid confirmed read")
        try await engine.pullProton(email, remote: racing)
        try expect(try await engine.unreadFixture(email) == 0, "empty incremental poll changed read flag")
        await racing.emitChange()
        try await engine.pullProton(email, remote: racing)
        try expect(try await engine.unreadFixture(email) == 1, "later server unread event was ignored")
        print("PASS: narrow capability, failure/retry, labels, batch partial success, SQLite failure, stale session/fetch")
    }
    static func sessionCases(_ email: String) async throws {
        let helper = ProtonHelperClient(executable: URL(fileURLWithPath: CommandLine.arguments[1]))
        let session = ProtonSession(client: helper, email: email)
        do { try await session.markRead(id: "a"); throw Failure(message: "expected network fault") }
        catch let error as ProtonHelperError { try expect(error == .network, "network error not preserved") }
        var secret = try Keychain.get(ProtonSession.key(email)) ?? ""
        try expect(secret.contains("rotated-1"), "failed request lost rotated credentials")
        try await session.markRead(id: "a")
        secret = try Keychain.get(ProtonSession.key(email)) ?? ""
        try expect(secret.contains("rotated-2"), "success did not persist session")
        Keychain.rejectingWrites = true
        do { try await session.markRead(id: "a"); throw Failure(message: "expected credential fault") }
        catch let error as CredentialPersistenceError { try expect(error == .recoveryFailed, "credential failure hidden") }
        Keychain.rejectingWrites = false
        do { try await session.markRead(id: "a"); throw Failure(message: "false acknowledgement accepted") }
        catch let error as ProtonHelperError { try expect(error == .protocolViolation, "bad acknowledgement") }
        try await helper.logout()
        let oldHelper = ProtonHelperClient(executable: URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent().appendingPathComponent("old-helper"))
        let oldSession = ProtonSession(client: oldHelper, email: email)
        do { try await oldSession.markRead(id: "a"); throw Failure(message: "old helper accepted mutation") }
        catch let error as ProtonHelperError { try expect(error == .unsupportedVersion, "old helper capability was ignored") }
        try await oldHelper.logout()
        print("PASS: Swift private-pipe request, fixed errors, refresh persistence, credential failure, acknowledgement")
    }
    static func appStateCases(_ email: String) async throws {
        let remote = ReadRemote()
        try await LocalEngine.shared.readFixture(email, remote: remote)
        await remote.configure(failure: .network)
        let state = AppState()
        let mail = Mail(id: email + "#a", accountID: email, remoteID: "a", senderName: "Fixture", senderEmail: "",
                        subject: "Synthetic", snippet: "", body: "", date: Date(), isUnread: true,
                        isStarred: true, bodyLoaded: true, isHTML: false, labels: ["INBOX", "UNREAD"])
        state.mails = [mail]
        state.open(mail)
        try await waitFor { state.syncError != nil }
        try expect(state.mails[0].isUnread, "UI changed before server confirmation")
        try expect(try await LocalEngine.shared.unreadFixture(email) == 1, "failed UI write changed database")
        state.syncError = nil
        await remote.configure(pause: true)
        state.open(state.mails[0])
        state.open(state.mails[0])
        try expect(state.mails[0].isUnread, "pending UI write changed state")
        try await waitFor { !state.mails[0].isUnread }
        try expect(await remote.count() == 2, "reopening duplicated pending operation")
        state.toggleUnread(mail.id)
        state.toggleStar(mail.id)
        state.archive(mail.id)
        state.delete(mail.id)
        try await Task.sleep(for: .milliseconds(30))
        try expect(await remote.count() == 2 && !state.mails[0].isUnread && state.mails[0].isStarred,
                   "UI allowed another mutation")
        try await LocalEngine.shared.readFixture(email, remote: remote)
        state.mails = [mail]
        state.confirmMarkAllRead([mail])
        try expect(state.markAllReadIDs == [mail.id], "bulk confirmation excludes Proton")
        state.markAllRead(ids: [mail.id])
        try await waitFor { !state.mails[0].isUnread }
        try expect(try await LocalEngine.shared.unreadFixture(email) == 0, "bulk action did not reach engine")
        print("PASS: AppState open, failure, manual retry, pending deduplication, read-only actions, mark all read")
    }
}
