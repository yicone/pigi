import AppKit
import SwiftUI

#if !CACHE_DISK_REGRESSION
enum MailCache {
    static func load() -> [Mail] { [] }
    static func save(_ mails: [Mail]) {}
    static func saveChecked(_ mails: [Mail]) throws {}
    static func clear() {}
}
#endif
enum Keychain {
    private static var values: [String: String] = [:]
    private static let lock = NSLock()
    private static var rejectingWrites = false
    private static var failingReads = false
    struct FixtureReadError: Error {}
    static func rejectWrites(_ reject: Bool) { lock.lock(); defer { lock.unlock() }; rejectingWrites = reject }
    static func failReads(_ fail: Bool) { lock.lock(); defer { lock.unlock() }; failingReads = fail }
    static func warm() throws {}
    static func get(_ key: String) throws -> String? {
        lock.lock(); defer { lock.unlock() }
        if failingReads { throw FixtureReadError() }
        return values[key]
    }
    @discardableResult static func set(_ key: String, _ value: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !rejectingWrites else { return false }
        values[key] = value.isEmpty ? nil : value
        return true
    }
    static func translationAPIKey() throws -> String? { try get("translation-api-key") }
    @discardableResult static func setTranslationAPIKey(_ value: String) -> Bool { set("translation-api-key", value) }
}
@MainActor enum MainWindow { static func show() {} }

actor FixtureProton: ProtonSyncRemote {
    func markRead(id: String) async throws { throw ProtonHelperError.unknownMethod }
    var snapshotPages = ["": ["one", "two"], "two": [String]()]
    var rows: [String: ProtonSyncMetadata] = [:]
    var bodies: [String: ProtonMessageBody] = [:]
    var pages: [String: ProtonEventPage] = [:]
    var failing: String?
    var failureCode: ProtonHelperError = .key
    var latestID = "c0"
    var eventError: ProtonHelperError?
    var latestCalls = 0
    var snapshotCalls = 0
    func latest() async throws -> String { latestCalls += 1; return latestID }
    func labels() async throws -> [ProtonLabel] { [ProtonLabel(id: "custom", name: "Work", parent: "parent", type: 3)] }
    func snapshot(after: String) async throws -> [String] { snapshotCalls += 1; return snapshotPages[after] ?? [] }
    func metadata(id: String) async throws -> ProtonSyncMetadata {
        guard let row = rows[id] else { throw ProtonHelperError.notFound }
        return row
    }
    func decrypt(id: String) async throws -> ProtonMessageBody {
        if id == failing { throw failureCode }
        guard let body = bodies[id] else { throw ProtonHelperError.notFound }
        return body
    }
    func events(cursor: String) async throws -> ProtonEventPage {
        if let eventError { throw eventError }
        return pages[cursor] ?? ProtonEventPage(cursor: cursor, more: false, reset: false, changes: [])
    }
    func failEvents(_ code: ProtonHelperError?) { eventError = code }
    func callCounts() -> (Int, Int) { (latestCalls, snapshotCalls) }
    func put(_ id: String, unread: Bool = true, labels: [String] = ["0", "5", "custom"], text: String = "fixture plaintext", html: Bool = false, signature: String? = nil, to: [ProtonSyncAddress] = []) {
        rows[id] = ProtonSyncMetadata(id: id, subject: "Fixture \(id)", time: Int(Date().timeIntervalSince1970), unread: unread,
                                     sender_name: "Fixture sender", sender_email: "sender@example.test", to: to, labels: labels, size: 42)
        bodies[id] = ProtonMessageBody(body: text, mimeType: html ? "text/html" : "text/plain", signatureStatus: signature)
    }
    func mimeBody(_ id: String, body: String) { bodies[id] = ProtonMessageBody(body: body, mimeType: "multipart/mixed") }
    func failure(_ id: String?, code: ProtonHelperError = .key) { failing = id; failureCode = code }
    func event(_ cursor: String, next: String, changes: [(String, Bool)], reset: Bool = false, more: Bool = false) {
        pages[cursor] = ProtonEventPage(cursor: next, more: more, reset: reset, changes: changes.map { .init(id: $0.0, deleted: $0.1) })
    }
    func rescan(_ ids: [String], latest: String) { snapshotPages = ["": ids, ids.last ?? "last": []]; latestID = latest }
}

extension LocalEngine {
    func fixture(_ email: String, remote: any ProtonSyncRemote) throws {
        if store == nil {
            store = try Store(path: ":memory:")
            for statement in Self.schema { try store!.run(statement) }
        }
        try db().run("INSERT OR IGNORE INTO accounts(email,kind) VALUES(?,'proton')", [.text(email)])
        protonSessions[email] = remote
    }
    func fixtureAccount(_ email: String) throws {
        if store == nil {
            store = try Store(path: ":memory:")
            for statement in Self.schema { try store!.run(statement) }
        }
        try db().run("INSERT OR IGNORE INTO accounts(email,kind) VALUES(?,'proton')", [.text(email)])
    }
    func inspect(_ sql: String) throws -> [SQLRow] { try db().query(sql) }
    func cursor(_ email: String) throws -> String? { try account(email)?["history_id"]?.text }
    func offset(_ email: String) throws -> String? { try account(email)?["page_token"]?.text }
    func sequence() throws -> Int { try currentSeq() }
}

@main @MainActor struct ProtonSyncRegression {
    static func main() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 40) { fputs("FAIL: Proton sync timeout\n", stderr); _exit(124) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        CorePreferences.defaults = UserDefaults.standard
        UserDefaults.standard.setVolatileDomain([
            "gmailAccounts": [String](), "imapAccounts": [String](), "protonAccounts": ["fixture@example.test"],
            "hiddenAccounts": [String](), "sidebarGroups": Data(), "protonProxyMode": "direct",
        ], forName: UserDefaults.argumentDomain)
        Task { @MainActor in
            do { try await run(); exit(0) }
            catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
        }
        app.run()
    }
    static func run() async throws {
        try AppSupport.assertProcessSupportIsIsolated()
        #if CACHE_DISK_REGRESSION
        try await diskPrivacyCases()
        #else
        try await credentialFailureCases()
        try await eventRecoveryCases()
        try await timeoutRecoveryCases()
        try await errorKindCases()
        try await networkSettingCases()
        try await recipientCases()
        let email = "fixture@example.test", other = "other@example.test"
        let engine = LocalEngine(), remote = FixtureProton()
        await remote.put("one", signature: "verified")
        await remote.put("two", text: "<p>HTML fixture</p>", html: true, signature: "failed")
        try await engine.fixture(email, remote: remote)
        try await engine.pullProton(email, remote: remote)
        let initialCursor = try await engine.cursor(email), initialOffset = try await engine.offset(email)
        precondition(initialCursor == "c0" && initialOffset == "two")
        let plain = try await engine.body(account: email, id: "one"), html = try await engine.body(account: email, id: "two")
        precondition(plain.signatureStatus == "verified" && html.signatureStatus == "failed")
        precondition(plain.text == "fixture plaintext" && html.html == "<p>HTML fixture</p>")
        let labels = try await engine.protonLabels(email)
        precondition(labels.first?.name == "Work" && labels.first?.parent == "parent" && labels.first?.type == 3)
        let initialRows = try await engine.inspect("SELECT * FROM messages")
        precondition(initialRows.count == 2 && initialRows.allSatisfy { $0["unread"]?.int == 1 })
        precondition(initialRows.allSatisfy { $0["labels"]?.text?.contains("proton:custom") == true })
        print("PASS: snapshot, label/folder mapping, local plaintext/HTML and unread preservation")

        try await engine.pullProton(email, remote: remote)
        let seq = try await engine.sequence()
        try await engine.pullProton(email, remote: remote)
        let repeated = try await engine.sequence()
        precondition(seq == repeated)
        print("PASS: repeated empty incremental polls are idempotent")

        await remote.put("one", unread: false, labels: ["6", "5", "10"], text: "replacement searchable body")
        await remote.put("three")
        await remote.event("c0", next: "c1", changes: [("one", false), ("three", false), ("two", true)])
        for code: ProtonHelperError in [.key, .keyMissing, .keyFormat, .keyDecryption, .network, .timeout, .rateLimited, .proxy, .apiVersion, .humanVerificationRequired] {
            await remote.failure("three", code: code)
            do { try await engine.pullProton(email, remote: remote); fatalError("failure swallowed") }
            catch let error as ProtonHelperError { precondition(error == code) }
            let failedCursor = try await engine.cursor(email)
            precondition(failedCursor == "c0")
        }
        await remote.failure(nil)
        try await engine.pullProton(email, remote: remote)
        let updatedCursor = try await engine.cursor(email)
        precondition(updatedCursor == "c1")
        let rows = try await engine.inspect("SELECT * FROM messages ORDER BY id")
        precondition(rows.count == 3 && rows.first?["unread"]?.int == 0 && rows.first?["starred"]?.int == 1)
        precondition(rows.first?["status"]?.text == "archived" && rows.last?["status"]?.text == "deleted")
        let updatedBody = try await engine.body(account: email, id: "one")
        precondition(updatedBody.text == "replacement searchable body")
        let hits = try await engine.search("replacement", account: email)
        precondition(hits.count == 1)
        let fts = try await engine.inspect("SELECT count(*) AS n FROM fts")
        precondition(fts.first?["n"]?.int == 3)
        print("PASS: cursor stays on failure; replay updates body/FTS/flags and deletion without duplicates")

        let distinctErrors: [ProtonHelperError] = [.keyMissing, .keyFormat, .keyDecryption, .network, .timeout, .rateLimited, .proxy, .apiVersion]
        precondition(Set(distinctErrors.map { $0.localizedDescription }).count == distinctErrors.count)
        let privacy = try await engine.inspect("PRAGMA secure_delete")
        precondition(privacy.first?["secure_delete"]?.int == 1)
        let otherRemote = FixtureProton()
        await otherRemote.put("one", text: "isolated account")
        await otherRemote.rescan(["one"], latest: "o0")
        try await engine.fixture(other, remote: otherRemote)
        try await engine.pullProton(other, remote: otherRemote)
        let otherBody = try await engine.body(account: other, id: "one")
        precondition(otherBody.text == "isolated account")
        print("PASS: identical remote IDs remain isolated across accounts")

        await remote.event("c1", next: "expired", changes: [], reset: true)
        await remote.rescan(["three"], latest: "fresh")
        try await engine.pullProton(email, remote: remote)
        try await engine.pullProton(email, remote: remote)
        try await engine.pullProton(email, remote: remote)
        let fresh = try await engine.cursor(email)
        precondition(fresh == "fresh")
        let rescanned = try await engine.inspect("SELECT id,status FROM messages WHERE account='fixture@example.test' ORDER BY id")
        precondition(rescanned.first?["status"]?.text == "deleted")
        let preservedOther = try await engine.body(account: other, id: "one")
        precondition(preservedOther.text == "isolated account")
        let deletedHits = try await engine.search("replacement", account: email)
        precondition(deletedHits.isEmpty)
        print("PASS: expired event reset rebuilds snapshot and reconciles vanished mail per account")

        for operation in 0..<3 {
            do {
                switch operation {
                case 0: try await engine.modify(account: email, ids: ["three"], add: ["UNREAD"], remove: [])
                case 1: _ = try await engine.unsubscribe(account: email, id: "three")
                default: try await engine.mute(account: email, sender: "sender@example.test", id: "three")
                }
                fatalError("Proton write allowed")
            } catch let error as ArchiveClient.Failure { precondition(error.message == "Proton 仅支持标为已读，不支持其他邮件修改") }
        }
        let muted = try await engine.inspect("SELECT count(*) AS n FROM muted")
        precondition(muted.first?["n"]?.int == 0)
        print("PASS: engine rejects mark-unread, unsubscribe and mute before side effects")

        try await engine.deleteAccount(other)
        for table in ["accounts", "messages", "attachments", "inline_images", "account_labels", "proton_snapshot", "muted"] {
            let column = table == "accounts" ? "email" : "account"
            let remaining = try await engine.inspect("SELECT count(*) AS n FROM \(table) WHERE \(column)='other@example.test'")
            precondition(remaining.first?["n"]?.int == 0)
        }
        let removedSearch = try await engine.search("isolated", account: other)
        precondition(removedSearch.isEmpty)
        let keptBody = try await engine.body(account: email, id: "three")
        precondition(!keptBody.text.isEmpty)
        print("PASS: cache deletion removes account tables and search while preserving another account")
        let state = AppState()
        var mail = fixtureMail()
        state.mails = [mail]
        state.open(mail)
        state.toggleUnread(mail.id)
        state.toggleStar(mail.id)
        state.archive(mail.id)
        state.delete(mail.id)
        state.markAllRead()
        precondition(state.mails.count == 1 && state.mails[0].isUnread && !state.mails[0].isStarred)
        precondition(state.accounts(of: .proton).count == 1 && state.sidebarGroups.contains { $0.id == AccountGroup.protonID })
        state.select(.account(email))
        state.selectedProtonLabel = "proton:custom"
        precondition(state.visibleMails.count == 1)
        state.selectedProtonLabel = "SPAM"
        precondition(state.visibleMails.isEmpty)
        mail.labels = ["SPAM"]
        state.mails = [mail]
        precondition(state.visibleMails.count == 1)
        precondition(state.unreadTotal == 0 && state.unreadCount(.account(email)) == 0)
        state.select(.all)
        precondition(state.visibleMails.isEmpty)
        print("PASS: Proton UI open/actions preserve state; account group and label filtering work")

        // Remove a live account; a stale in-flight task must not resurrect it.
        try await engine.deleteAccount(email)
        do { try await engine.pullProton(email, remote: remote); fatalError("deleted account resumed") }
        catch is CancellationError {}
        let remaining = try await engine.accounts()
        precondition(remaining.isEmpty)
        print("PASS: removal clears local labels/mail and stale sync cannot resurrect account")
        let mimeEngine = LocalEngine(), mimeRemote = FixtureProton()
        await mimeRemote.put("one")
        await mimeRemote.put("two")
        let pixel = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        await mimeRemote.mimeBody("one", body: """
        Content-Type: multipart/related; boundary="fixture-boundary"

        --fixture-boundary
        Content-Type: text/plain; charset=utf-8
        Content-Transfer-Encoding: base64

        c3ludGhldGljIE1JTUUgdGV4dA==
        --fixture-boundary
        Content-Type: text/html; charset=utf-8

        <p>synthetic MIME HTML</p><img src="cid:Pixel%40Example.Test">
        --fixture-boundary
        Content-Type: image/png
        Content-ID: <Pixel@Example.Test>
        Content-Transfer-Encoding: base64

        iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=
        --fixture-boundary--
        """)
        try await mimeEngine.fixture(email, remote: mimeRemote)
        try await mimeEngine.pullProton(email, remote: mimeRemote)
        let mimeBody = try await mimeEngine.body(account: email, id: "one")
        precondition(mimeBody.text == "synthetic MIME text" && mimeBody.html == "<p>synthetic MIME HTML</p><img src=\"cid:Pixel%40Example.Test\">")
        precondition(mimeBody.html?.contains("data:image") != true)
        precondition(mimeBody.inlineImages.count == 1 && mimeBody.inlineImages[0].data == pixel)
        let shown = InlineImages.embed(mimeBody.html ?? "", images: mimeBody.inlineImages)
        precondition(shown.contains("data:image/png;base64,") && !shown.contains("cid:"))
        let kept = try await mimeEngine.inspect("SELECT filename FROM attachments WHERE msg_id='one'")
        precondition(kept.contains { $0["filename"]?.text == "inline-pixel@example.test" })
        print("PASS: decrypted PGP/MIME maps decoded plaintext, HTML and cid image bytes")
        try await sessionPersistence()
        if CommandLine.arguments.count > 1 { try renderEvidence(state, to: URL(fileURLWithPath: CommandLine.arguments[1])) }
        #endif
    }

    // A server-side timeout fault is a bounded call failure, not a keychain
    // problem: the compensating secret export must not report recoveryFailed,
    // and the helper process stays usable for the next call.
    static func timeoutRecoveryCases() async throws {
        let email = "fixture@example.test"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("proton-timeout-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func fixture(_ name: String, _ source: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try ("#!/usr/bin/python3\nimport json,sys\n" + source).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        }
        // session reports not_authenticated after the helper restart that a
        // network failure used to cause; every sync method times out.
        let offline = try fixture("helper-offline", """
        for line in sys.stdin:
            r=json.loads(line)
            if r['method']=='hello':
                result={'protocol':1,'helper_version':'fixture','max_frame_bytes':8388608,'methods':['configure_network','login','list','decrypt','logout','session','resume','latest','labels','snapshot','metadata','events']}
            elif r['method']=='configure_network':
                result={'configured':True}
            elif r['method']=='session':
                print(json.dumps({'version':1,'id':r['id'],'error':{'code':'not_authenticated'}}),flush=True)
                continue
            elif r['method'] in ('resume','latest','labels'):
                print(json.dumps({'version':1,'id':r['id'],'error':{'code':'timeout'}}),flush=True)
                continue
            else:
                result={'logged_out':True}
            print(json.dumps({'version':1,'id':r['id'],'result':result}),flush=True)
        """)
        let client = ProtonHelperClient(executable: offline)
        let session = ProtonSession(client: client, email: email,
                                    initialSecret: .init(uid: "synthetic", access: "synthetic", refresh: "synthetic", salted: "synthetic", email: email))
        do { try await session.resume(); fatalError("timeout hidden") }
        catch { precondition(error as? ProtonHelperError == .timeout, "resume: expected .timeout, got \(error)") }
        do { _ = try await session.latest(); fatalError("timeout hidden") }
        catch { precondition(error as? ProtonHelperError == .timeout, "latest: expected .timeout, got \(error)") }
        let engine = LocalEngine()
        try await engine.fixture(email, remote: session)
        let delay = await engine.syncProton(email)
        let account = try await engine.inspect("SELECT * FROM accounts WHERE email='\(email)'").first
        precondition(delay == 120, "timeout sync must retry later")
        precondition(account?["last_error"]?.text == ProtonHelperError.timeout.localizedDescription,
                     "sync error: \(account?["last_error"]?.text ?? "nil")")
        precondition(account?["last_error_kind"]?.text == AccountErrorKind.network.rawValue,
                     "sync error kind: \(account?["last_error_kind"]?.text ?? "nil")")
        let listed = try await engine.accounts()
        let state = AppState()
        state.updateCredentialErrors(from: listed)
        precondition(listed.first?.lastErrorKind == AccountErrorKind.network.rawValue)
        precondition(state.serverCredentialError == nil && state.displayedCredentialError == nil,
                     "a network timeout must not raise the credential banner")
        precondition(state.networkErrorSummary == "1 个 Proton 账号暂时无法连接，将自动重试",
                     "summary: \(state.networkErrorSummary ?? "nil")")
        print("PASS: helper timeout surfaces as a retryable network error, never a credential failure")

        // A timeout fault frame leaves the helper alive: no restart, and the
        // next call succeeds on the same process.
        let hellos = root.appendingPathComponent("hellos.log")
        let kept = try fixture("helper-kept", """
        for line in sys.stdin:
            r=json.loads(line)
            if r['method']=='hello':
                open('\(hellos.path)','a').write('hello\\n')
                result={'protocol':1,'helper_version':'fixture','max_frame_bytes':8388608,'methods':['configure_network','login','list','decrypt','logout','session','labels']}
            elif r['method']=='configure_network':
                result={'configured':True}
            elif r['method']=='labels':
                print(json.dumps({'version':1,'id':r['id'],'error':{'code':'timeout'}}),flush=True)
                continue
            elif r['method']=='session':
                result={'uid':'synthetic','access':'synthetic','refresh':'synthetic','salted':'synthetic','email':'\(email)'}
            else:
                result={'logged_out':True}
            print(json.dumps({'version':1,'id':r['id'],'result':result}),flush=True)
        """)
        let keptClient = ProtonHelperClient(executable: kept)
        let keptSession = ProtonSession(client: keptClient, email: email)
        do { let _: [ProtonLabel] = try await keptClient.syncRequest("labels", ProtonSession.Empty()); fatalError("timeout hidden") }
        catch { precondition(error as? ProtonHelperError == .timeout, "labels: expected .timeout, got \(error)") }
        try await keptSession.saveSecret()
        let saved = try Keychain.get(ProtonSession.key(email))
        precondition(saved?.contains("synthetic") == true, "session export after timeout failed")
        let log = (try? String(contentsOf: hellos, encoding: .utf8)) ?? ""
        precondition(log.split(separator: "\n").count == 1, "helper restarted after a timeout fault: \(log)")
        print("PASS: a timeout fault frame keeps the helper process and session usable")
    }

    // Stored sync failures carry a kind so a temporary outage never looks like
    // a credential problem, and old databases gain the column with a backfill.
    static func errorKindCases() async throws {
        // A missing or undecodable stored session is an auth hint, not a banner.
        let missingEngine = LocalEngine()
        try await missingEngine.fixtureAccount("missing@example.test")
        do { _ = try ProtonSession.fromKeychain("missing@example.test"); fatalError("missing session hidden") }
        catch { precondition(error as? ProtonHelperError == .sessionMissing, "fromKeychain: expected .sessionMissing, got \(error)") }
        precondition(ProtonHelperError.sessionMissing.kind == .auth)
        let missingDelay = await missingEngine.syncProton("missing@example.test")
        let missingRow = try await missingEngine.inspect("SELECT last_error,last_error_kind FROM accounts WHERE email='missing@example.test'").first
        precondition(missingDelay == 120)
        precondition(missingRow?["last_error"]?.text == ProtonHelperError.sessionMissing.localizedDescription)
        precondition(missingRow?["last_error_kind"]?.text == AccountErrorKind.auth.rawValue)
        let missingState = AppState()
        missingState.updateCredentialErrors(from: try await missingEngine.accounts())
        precondition(missingState.serverCredentialError == nil && missingState.displayedCredentialError == nil)
        precondition(missingState.networkErrorSummary == nil)
        print("PASS: a missing stored session asks for re-login without the credential banner")

        // A keychain read failure is a credential failure: red banner, kind keychain.
        Keychain.failReads(true)
        defer { Keychain.failReads(false) }
        do { _ = try ProtonSession.fromKeychain("read@example.test"); fatalError("read failure hidden") }
        catch { precondition(error as? CredentialPersistenceError == .readFailed, "fromKeychain: expected .readFailed, got \(error)") }
        let readEngine = LocalEngine()
        try await readEngine.fixtureAccount("read@example.test")
        let readDelay = await readEngine.syncProton("read@example.test")
        let readRow = try await readEngine.inspect("SELECT last_error,last_error_kind FROM accounts WHERE email='read@example.test'").first
        precondition(readDelay == 120)
        precondition(readRow?["last_error"]?.text == CredentialPersistenceError.readFailed.localizedDescription)
        precondition(readRow?["last_error_kind"]?.text == AccountErrorKind.keychain.rawValue)
        let readState = AppState()
        readState.updateCredentialErrors(from: try await readEngine.accounts())
        precondition(readState.serverCredentialError == CredentialPersistenceError.readFailed.localizedDescription)
        precondition(readState.displayedCredentialError == CredentialPersistenceError.readFailed.localizedDescription)
        precondition(readState.networkErrorSummary == nil)
        print("PASS: a keychain read failure raises the credential banner as kind keychain")

        let offlineProton = ArchiveAccount(email: "p@e.test", backfillDone: 1, total: 0, lastSync: nil,
                                         lastError: ProtonHelperError.timeout.localizedDescription, stored: 0, kind: "proton",
                                         lastErrorKind: AccountErrorKind.network.rawValue)
        let offlineIMAP = ArchiveAccount(email: "i@e.test", backfillDone: 1, total: 0, lastSync: nil,
                                       lastError: "连接超时", stored: 0, kind: "imap",
                                       lastErrorKind: AccountErrorKind.network.rawValue)
        let mixed = AppState()
        mixed.updateCredentialErrors(from: [offlineProton, offlineIMAP])
        precondition(mixed.networkErrorSummary == "2 个邮箱暂时无法连接，将自动重试")
        precondition(mixed.displayedCredentialError == nil)
        let cleared = AppState()
        cleared.updateCredentialErrors(from: [])
        precondition(cleared.networkErrorSummary == nil && cleared.displayedCredentialError == nil)
        // Rows written before the kind column still match by message.
        let legacy = AppState()
        legacy.updateCredentialErrors(from: [ArchiveAccount(email: "old@e.test", backfillDone: 1, total: 0, lastSync: nil,
                                                          lastError: CredentialPersistenceError.recoveryFailed.localizedDescription,
                                                          stored: 0, kind: "proton")])
        precondition(legacy.displayedCredentialError == CredentialPersistenceError.recoveryFailed.localizedDescription)
        print("PASS: offline summary counts mailboxes and legacy rows still raise the banner")

        // Databases from before the kind column gain it and a classified backfill.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pigi-migration-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store(path: root.appendingPathComponent("mail.db").path)
        try store.run("""
            CREATE TABLE accounts(
              email TEXT PRIMARY KEY, history_id TEXT, page_token TEXT, backfill_done INTEGER DEFAULT 0,
              total INTEGER DEFAULT 0, last_sync INTEGER, last_error TEXT, added_at INTEGER,
              kind TEXT DEFAULT 'gmail', imap_host TEXT, imap_port INTEGER)
            """)
        let legacyRows: [(String, String?, String?)] = [
            ("w@e.test", CredentialPersistenceError.writeFailed.localizedDescription, AccountErrorKind.keychain.rawValue),
            ("r@e.test", CredentialPersistenceError.recoveryFailed.localizedDescription, AccountErrorKind.keychain.rawValue),
            ("n1@e.test", "无法连接 Proton，请检查网络与系统代理后重试", AccountErrorKind.network.rawValue),
            ("n2@e.test", ProtonHelperError.timeout.localizedDescription, AccountErrorKind.network.rawValue),
            ("n3@e.test", "Proton 同步未完成，将重试", AccountErrorKind.network.rawValue),
            ("n4@e.test", ProtonHelperError.proxy.localizedDescription, AccountErrorKind.network.rawValue),
            ("n5@e.test", ProtonHelperError.rateLimited.localizedDescription, AccountErrorKind.network.rawValue),
            ("a1@e.test", ProtonHelperError.notAuthenticated.localizedDescription, AccountErrorKind.auth.rawValue),
            ("a2@e.test", ProtonHelperError.credentials.localizedDescription, AccountErrorKind.auth.rawValue),
            ("a3@e.test", ProtonHelperError.sessionMissing.localizedDescription, AccountErrorKind.auth.rawValue),
            ("o@e.test", ProtonHelperError.upstream.localizedDescription, AccountErrorKind.other.rawValue),
            ("g@e.test", GmailRevoked().errorDescription, AccountErrorKind.other.rawValue),
            ("ok@e.test", nil, nil),
        ]
        for (email, message, _) in legacyRows {
            try store.run("INSERT INTO accounts(email,last_error) VALUES(?,?)", [.text(email), .opt(message)])
        }
        try LocalEngine.migrate(store)
        let info = try store.query("PRAGMA table_info(accounts)")
        precondition(info.contains { $0["name"]?.text == "last_error_kind" }, "column not added")
        func kind(_ store: Store, _ email: String) throws -> String? {
            try store.query("SELECT last_error_kind FROM accounts WHERE email=?", [.text(email)]).first?["last_error_kind"]?.text
        }
        for (email, _, expected) in legacyRows {
            let actual = try kind(store, email)
            precondition(actual == expected, "\(email): \(actual ?? "nil") != \(expected ?? "nil")")
        }
        try LocalEngine.migrate(store)
        for (email, _, expected) in legacyRows {
            let actual = try kind(store, email)
            precondition(actual == expected, "\(email): second migrate changed kind")
        }
        print("PASS: last_error_kind migration adds the column and backfills message-classified kinds idempotently")
    }

    // to_addr holds the message's real To recipients, never the account address.
    static func recipientCases() async throws {
        func wire(_ to: String?) -> Data {
            let field = to.map { #""to":\#($0),"# } ?? ""
            return Data(#"{"id":"w","subject":"s","time":1,"unread":false,"sender_name":"","sender_email":"sender@example.test",\#(field)"labels":[],"size":1}"#.utf8)
        }
        precondition(String(decoding: wire(nil), as: UTF8.self).contains(#""to""#) == false)
        for (label, to) in [("omitted", nil), ("null", "null"), ("empty", "[]")] as [(String, String?)] {
            let decoded = try JSONDecoder().decode(ProtonSyncMetadata.self, from: wire(to))
            precondition(decoded.to.isEmpty && decoded.toHeader.isEmpty, "\(label) to must decode as no recipients")
        }
        let valid = try JSONDecoder().decode(ProtonSyncMetadata.self, from: wire(#"[{"name":"Wire","email":"wire@example.test"},{"name":"","email":"plain@example.test"}]"#))
        precondition(valid.toHeader == "Wire <wire@example.test>, plain@example.test", "wire decode: \(valid.toHeader)")
        let missingLabels = Data(#"{"id":"w","subject":"s","time":1,"unread":false,"sender_name":"","sender_email":"sender@example.test","size":1}"#.utf8)
        precondition((try? JSONDecoder().decode(ProtonSyncMetadata.self, from: missingLabels)) == nil, "other fields stay required")
        struct PreRecipientMetadata: Decodable {
            let id: String, subject: String, time: Int, unread: Bool, sender_name: String, sender_email: String, labels: [String], size: Int
        }
        let legacy = try JSONDecoder().decode(PreRecipientMetadata.self, from: wire(#"[{"name":"Wire","email":"wire@example.test"}]"#))
        precondition(legacy.id == "w" && legacy.sender_email == "sender@example.test")
        print("PASS: metadata decodes omitted/null/empty/valid to; pre-recipient decoders accept the new field")

        let email = "recipients@example.test"
        let engine = LocalEngine(), remote = FixtureProton()
        await remote.put("sent", labels: ["2", "5"], to: [ProtonSyncAddress(name: "Sent Recipient", email: "sent-to@example.test")])
        await remote.put("multi", to: [
            ProtonSyncAddress(name: "First", email: "first@example.test"),
            ProtonSyncAddress(name: "", email: "second@example.test"),
            ProtonSyncAddress(name: "Last, Name", email: "third@example.test"),
            ProtonSyncAddress(name: "same@example.test", email: "same@example.test"),
            ProtonSyncAddress(name: "Blank", email: " "),
        ])
        await remote.put("none")
        await remote.rescan(["multi", "none", "sent"], latest: "r0")
        try await engine.fixture(email, remote: remote)
        try await engine.pullProton(email, remote: remote)
        func stored(_ id: String) async throws -> (to: String?, labels: String?) {
            let row = try await engine.inspect("SELECT to_addr,labels FROM messages WHERE account='\(email)' AND id='\(id)'").first
            return (row?["to_addr"]?.text, row?["labels"]?.text)
        }
        let sent = try await stored("sent")
        precondition(sent.to == "Sent Recipient <sent-to@example.test>" && sent.labels?.contains("SENT") == true, "sent: \(sent.to ?? "nil")")
        let multi = try await stored("multi")
        precondition(multi.to == #"First <first@example.test>, second@example.test, "Last, Name" <third@example.test>, same@example.test"#,
                     "multi: \(multi.to ?? "nil")")
        let none = try await stored("none")
        precondition(none.to == "", "missing recipients must stay empty, got \(none.to ?? "nil")")
        print("PASS: Proton to_addr stores real sent/multiple recipients and stays empty without falling back to the account")

        await remote.put("none", to: [ProtonSyncAddress(name: "Later", email: "later@example.test")])
        await remote.put("sent", labels: ["2", "5"])
        await remote.event("r0", next: "r1", changes: [("none", false), ("sent", false)])
        try await engine.pullProton(email, remote: remote)
        try await engine.pullProton(email, remote: remote)
        let updated = try await stored("none"), cleared = try await stored("sent")
        precondition(updated.to == "Later <later@example.test>" && cleared.to == "", "event replay: \(updated.to ?? "nil") / \(cleared.to ?? "nil")")
        print("PASS: event replay rewrites to_addr from current Proton metadata")
        try await helperRecipientWireCases()
    }

    // The same protocol 1 / 0.4.0 handshake is announced by helpers with and
    // without `to`; sync through the real pipe client must still store mail.
    static func helperRecipientWireCases() async throws {
        let email = "wire-recipients@example.test"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("proton-recipients-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("helper")
        let source = """
        #!/usr/bin/python3
        import json,sys
        for line in sys.stdin:
            r=json.loads(line)
            m=r['method']
            p=r.get('params') or {}
            if m=='hello':
                result={'protocol':1,'helper_version':'0.4.0','max_frame_bytes':8388608,'methods':['configure_network','login','list','decrypt','logout','snapshot','metadata','labels','latest','events','session','resume']}
            elif m=='configure_network':
                result={'configured':True}
            elif m=='session':
                result={'uid':'synthetic','access':'synthetic','refresh':'synthetic','salted':'c3ludGhldGlj','email':'\(email)'}
            elif m=='latest':
                result={'cursor':'w0'}
            elif m=='labels':
                result=[]
            elif m=='snapshot':
                result=['empty','multi','null','omitted'] if p['after']=='' else []
            elif m=='metadata':
                result={'id':p['id'],'subject':'Fixture','time':1,'unread':False,'sender_name':'Fixture sender','sender_email':'sender@example.test','labels':['2','5'],'size':1}
                if p['id']=='null':
                    result['to']=None
                elif p['id']=='empty':
                    result['to']=[]
                elif p['id']=='multi':
                    result['to']=[{'name':'First','email':'first@example.test'},{'name':'Last, Name','email':'third@example.test'}]
            elif m=='decrypt':
                result={'body':'synthetic body','mime_type':'text/plain','signature_status':'unverified'}
            elif m=='events':
                result={'cursor':p['cursor'],'more':False,'reset':False,'changes':[]}
            else:
                result={'logged_out':True}
            print(json.dumps({'version':1,'id':r['id'],'result':result}),flush=True)
        """
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let session = ProtonSession(client: ProtonHelperClient(executable: executable), email: email)
        let engine = LocalEngine()
        try await engine.fixture(email, remote: session)
        try await engine.pullProton(email, remote: session)
        let rows = try await engine.inspect("SELECT id,to_addr,labels FROM messages WHERE account='\(email)' ORDER BY id")
        let stored = Dictionary(uniqueKeysWithValues: rows.map { ($0["id"]?.text ?? "", $0["to_addr"]?.text) })
        precondition(rows.count == 4 && rows.allSatisfy { $0["labels"]?.text?.contains("SENT") == true }, "wire rows: \(rows.count)")
        precondition(stored["omitted"] == "" && stored["null"] == "" && stored["empty"] == "", "missing recipients must store empty")
        precondition(stored["multi"] == #"First <first@example.test>, "Last, Name" <third@example.test>"#, "multi: \(stored["multi"].flatMap { $0 } ?? "nil")")
        try await session.client.logout()
        print("PASS: helper without to (omitted/null) and with to (empty/multi) syncs through the pipe; to_addr empty or real, never the account")
    }

    static func restoreProxyDefaults() {
        UserDefaults.standard.setVolatileDomain([
            "gmailAccounts": [String](), "imapAccounts": [String](), "protonAccounts": ["fixture@example.test"],
            "hiddenAccounts": [String](), "sidebarGroups": Data(), "protonProxyMode": "direct",
        ], forName: UserDefaults.argumentDomain)
    }

    static func networkSettingCases() async throws {
        defer { restoreProxyDefaults(); Keychain.rejectWrites(false) }
        precondition(LocalEngine.syncErrorKind(ProtonHelperError.credentials) == .auth)
        precondition(LocalEngine.syncErrorKind(ProtonProxyConfigurationError.make(ProtonNetworkSelection(mode: .manual, resolution: .invalid))) == .network)
        UserDefaults.standard.setVolatileDomain([
            "gmailAccounts": [String](), "imapAccounts": [String](), "protonAccounts": ["fixture@example.test"],
            "hiddenAccounts": [String](), "sidebarGroups": Data(),
            "protonProxyMode": "manual", "protonProxyManualScheme": "http",
            "protonProxyManualHost": "127.0.0.1", "protonProxyManualPort": 9,
        ], forName: UserDefaults.argumentDomain)
        let email = "proxy@example.test"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("proton-proxy-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("helper")
        let source = """
        #!/usr/bin/python3
        import json,sys
        for line in sys.stdin:
            r=json.loads(line)
            if r['method']=='hello':
                result={'protocol':1,'helper_version':'fixture','max_frame_bytes':8388608,'methods':['configure_network','login','list','decrypt','logout','labels','session']}
            elif r['method']=='configure_network':
                result={'configured':True}
            elif r['method']=='labels':
                print(json.dumps({'version':1,'id':r['id'],'error':{'code':'network'}}),flush=True)
                continue
            elif r['method']=='session':
                result={'uid':'synthetic','access':'synthetic','refresh':'synthetic','salted':'c3ludGhldGlj','email':'\(email)'}
            else:
                result={'logged_out':True}
            print(json.dumps({'version':1,'id':r['id'],'result':result}),flush=True)
        """
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let session = ProtonSession(client: ProtonHelperClient(executable: executable), email: email)
        let engine = LocalEngine()
        try await engine.fixture(email, remote: session)
        let delay = await engine.syncProton(email)
        let account = try await engine.inspect("SELECT last_error,last_error_kind FROM accounts WHERE email='\(email)'").first
        let expected = ProtonHelperError.network.protonSyncMessage(mode: .manual, resolution: .proxy(scheme: "http", host: "127.0.0.1", port: 9))
        precondition(delay == 120)
        precondition(account?["last_error"]?.text == expected, "sync error: \(account?["last_error"]?.text ?? "nil")")
        precondition(account?["last_error_kind"]?.text == AccountErrorKind.network.rawValue)
        let state = AppState()
        state.updateCredentialErrors(from: try await engine.accounts())
        precondition(state.displayedCredentialError == nil && state.serverCredentialError == nil,
                     "a dead proxy must not raise the credential banner")
        try await session.saveSecret()
        Keychain.rejectWrites(true)
        await engine.resetProtonSessionsForNetworkChange()
        let cached = await engine.protonSessions[email]
        precondition(cached == nil, "network change kept the old Proton session")
        try await session.saveSecret()
        print("PASS: manual proxy failure names host:port, stays a network error, and drops the session")
    }

    static func sessionPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("proton-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("helper")
        let source = """
        #!/usr/bin/python3
        import json,sys
        for line in sys.stdin:
            r=json.loads(line)
            if r['method']=='hello':
                result={'protocol':1,'helper_version':'fixture','max_frame_bytes':8388608,'methods':['configure_network','login','list','decrypt','logout','session']}
            elif r['method']=='configure_network':
                result={'configured':True}
            elif r['method']=='session':
                result={'uid':'synthetic-uid','access':'synthetic-access','refresh':'synthetic-refresh','salted':'c3ludGhldGlj','email':'fixture@example.test'}
            elif r['method']=='resume':
                result={'authenticated':True}
            elif r['method']=='latest':
                result={'cursor':'fixture-cursor'}
            elif r['method']=='labels':
                result=[]
            else:
                result={'logged_out':True}
            print(json.dumps({'version':1,'id':r['id'],'result':result}),flush=True)
        """
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let client = ProtonHelperClient(executable: executable)
        let session = ProtonSession(client: client, email: "fixture@example.test")
        try await session.saveSecret()
        let key = ProtonSession.key("fixture@example.test")
        let savedSecret = try Keychain.get(key)
        precondition(savedSecret?.contains("synthetic-refresh") == true)
        Keychain.rejectWrites(true)
        do { try await session.saveSecret(); fatalError("failed save was hidden") }
        catch CredentialPersistenceError.writeFailed {}
        do { _ = try await session.latest(); fatalError("failed request save was hidden") }
        catch CredentialPersistenceError.recoveryFailed {}
        let resumed = ProtonSession(client: client, email: "fixture@example.test",
                                    initialSecret: .init(uid: "synthetic", access: "synthetic", refresh: "synthetic", salted: "synthetic", email: "fixture@example.test"))
        do { try await resumed.resume(); fatalError("failed resume save was hidden") }
        catch CredentialPersistenceError.recoveryFailed {}
        let engine = LocalEngine()
        try await engine.fixture("fixture@example.test", remote: session)
        let delay = await engine.syncProton("fixture@example.test")
        let account = try await engine.accounts().first
        let cached = await engine.protonSessions["fixture@example.test"]
        precondition(delay == 120 && cached == nil)
        precondition(account?.lastError == CredentialPersistenceError.recoveryFailed.localizedDescription)
        precondition(account?.lastErrorKind == AccountErrorKind.keychain.rawValue,
                     "recovery save failure must be classified keychain")
        let state = AppState()
        state.updateCredentialErrors(from: account.map { [$0] } ?? [])
        precondition(state.sidebarError == account?.lastError && state.displayedCredentialError == account?.lastError)
        Keychain.rejectWrites(false)
        print("PASS: Proton save, request, resume and background sync surface failed writes and failed recovery saves")
        session.deactivate()
        Keychain.set(key, "new session")
        try await session.saveSecret()
        let replacedSecret = try Keychain.get(key)
        precondition(replacedSecret == "new session")
        Keychain.set(key, "")
        try await session.saveSecret()
        let removedSecret = try Keychain.get(key)
        precondition(removedSecret == nil)
        let mismatch = ProtonSession(client: client, email: "other@example.test")
        do { try await mismatch.saveSecret(); fatalError("cross-account session persisted") }
        catch ProtonHelperError.credentials {}
        try await client.logout()
        print("PASS: pipe session export persists only to the fixture Keychain; deactivated sessions cannot overwrite or resurrect secrets")
    }

    static func credentialFailureCases() async throws {
        let state = AppState()
        let before = GmailStore.emails
        Keychain.rejectWrites(true)
        defer { Keychain.rejectWrites(false) }
        await state.addGmailAccount(signIn: {
            ("credential-fixture@example.test", GmailAuth.Token(accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .distantFuture))
        })
        let message = CredentialPersistenceError.writeFailed.localizedDescription
        precondition(GmailStore.emails == before && state.gmailAccounts.isEmpty)
        precondition(state.displayedCredentialError == message && state.sidebarError == message)
        state.syncError = nil
        precondition(state.sidebarError == message, "refresh erased the credential failure")
        do {
            try await state.reportCredentialFailure { throw CredentialPersistenceError.recoveryFailed }
            fatalError("credential error was not rethrown to the settings sheet")
        } catch CredentialPersistenceError.recoveryFailed {}
        precondition(state.displayedCredentialError == CredentialPersistenceError.recoveryFailed.localizedDescription)
        precondition(state.sidebarError == state.displayedCredentialError)
        do {
            try await state.reportCredentialFailure { throw CredentialPersistenceError.deleteFailed }
            fatalError("credential deletion failure was not rethrown to the settings sheet")
        } catch CredentialPersistenceError.deleteFailed {}
        precondition(state.displayedCredentialError == CredentialPersistenceError.deleteFailed.localizedDescription)
        precondition(state.sidebarError == state.displayedCredentialError)
        try await state.reportCredentialFailure {}
        precondition(state.displayedCredentialError == nil && state.sidebarError == nil, "successful recovery kept a stale error")
        let account = ArchiveAccount(email: "credential-fixture@example.test", backfillDone: 1, total: 0,
                                     lastSync: nil, lastError: message, stored: 0, kind: "proton")
        state.updateCredentialErrors(from: [account])
        precondition(state.displayedCredentialError == message && state.sidebarError == message)
        state.updateCredentialErrors(from: [])
        precondition(state.displayedCredentialError == nil)
        print("PASS: failed Gmail save never adds an account; settings and sidebar retain redacted credential failures until recovery")
    }

    // Go's loopback tests establish HTTP -> wire classification; here exercise
    // the real sync catch/state/presentation path rather than failing a body fetch.
    static func eventRecoveryCases() async throws {
        let engine = LocalEngine(), remote = FixtureProton(), email = "events@example.test"
        await remote.rescan([], latest: "c0")
        try await engine.fixture(email, remote: remote)
        try await engine.pullProton(email, remote: remote)
        let baseline = await remote.callCounts()
        let sequence = try await engine.sequence()
        for code: ProtonHelperError in [.apiVersion, .humanVerificationRequired, .upstream, .notFound] {
            await remote.failEvents(code)
            let delay = await engine.syncProton(email)
            let cursor = try await engine.cursor(email)
            let counts = await remote.callCounts()
            let account = try await engine.inspect("SELECT backfill_done,page_token,last_error FROM accounts WHERE email='events@example.test'").first!
            let afterSequence = try await engine.sequence()
            precondition(delay == 120 && cursor == "c0" && account["backfill_done"]?.int == 1)
            precondition(account["page_token"]?.text == nil && afterSequence == sequence)
            precondition(counts == baseline, "event failure incorrectly sampled latest or started a snapshot")
            precondition(account["last_error"]?.text == code.localizedDescription)
        }
        precondition(ProtonHelperError.apiVersion.localizedDescription != ProtonHelperError.humanVerificationRequired.localizedDescription)
        print("PASS: events version/HV/upstream/404 failures retain cursor and distinct safe hints without snapshot/latest calls")

        await remote.failEvents(nil)
        await remote.event("c0", next: "fresh", changes: [], reset: true)
        await remote.rescan([], latest: "fresh")
        try await engine.pullProton(email, remote: remote)
        let resetCursor = try await engine.cursor(email)
        let resetAccount = try await engine.inspect("SELECT backfill_done FROM accounts WHERE email='events@example.test'").first!
        let resetCounts = await remote.callCounts()
        precondition(resetCursor == "fresh" && resetAccount["backfill_done"]?.int == 0)
        precondition(resetCounts.0 == baseline.0 + 1 && resetCounts.1 == baseline.1)
        try await engine.pullProton(email, remote: remote)
        let complete = try await engine.inspect("SELECT backfill_done FROM accounts WHERE email='events@example.test'").first!
        let completeCounts = await remote.callCounts()
        precondition(complete["backfill_done"]?.int == 1 && completeCounts.1 == baseline.1 + 1)
        print("PASS: explicit invalidated-state reset alone rebases cursor and rebuilds snapshot")
    }

    static func renderEvidence(_ state: AppState, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func capture<V: View>(_ view: V, _ name: String, width: CGFloat, height: CGFloat) throws {
            let hosting = NSHostingView(rootView: view.frame(width: width, height: height).background(Color.white).foregroundStyle(Color.black).environment(\.colorScheme, .light))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = hosting
            hosting.frame = window.contentView!.bounds
            hosting.layoutSubtreeIfNeeded()
            guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { fatalError("no bitmap") }
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else { fatalError("no PNG") }
            try data.write(to: directory.appendingPathComponent(name))
            window.close()
        }
        try capture(AddProtonSheet().environment(state), "proton-login.png", width: 460, height: 360)
        state.credentialError = CredentialPersistenceError.writeFailed.localizedDescription
        try capture(AccountsPage().environment(state), "credential-settings.png", width: 600, height: 600)
        let layout = LayoutState()
        layout.sidebarWidth = 250
        try capture(SidebarView().environment(state).environment(layout), "credential-sidebar.png", width: 250, height: 600)
        state.credentialError = nil
        state.mails = [fixtureMail()]
        state.select(.account("fixture@example.test"))
        try capture(MailListView().environment(state), "proton-inbox.png", width: 480, height: 500)
        try capture(MailDetailContent(mail: fixtureMail()).environment(state), "proton-signature.png", width: 900, height: 500)
        for status in ["verified", "failed", "unverified"] {
            var mail = fixtureMail()
            mail.signatureStatus = status
            try capture(MailDetailContent(mail: mail).environment(state), "proton-signature-\(status).png", width: 900, height: 500)
        }
        print("PASS: synthetic Proton login, inbox and all signature states UI rendered")
    }

    static func fixtureMail() -> Mail {
        Mail(id: "fixture@example.test#three", accountID: "fixture@example.test", remoteID: "three", senderName: "Fixture", senderEmail: "sender@example.test",
             subject: "Fixture", snippet: "", body: "", date: Date(), isUnread: true, isStarred: false, bodyLoaded: true, isHTML: false,
             labels: ["INBOX", "ALL", "proton:custom"])
    }
}
