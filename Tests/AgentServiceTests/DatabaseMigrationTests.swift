import XCTest
@testable import PigiCore

/// `LocalEngine.prepareDatabase` is the shared open contract used by `LocalEngine.db()`
/// and `AccountConfiguration.open()`. Under XCTest `db()` itself refuses the real
/// Application Support directory, so these tests call `prepareDatabase` on temp-file
/// stores — the exact call `db()` makes — plus `AccountConfiguration(path:)` for the
/// second open path. All data is synthetic under fresh temp directories.
final class DatabaseMigrationTests: XCTestCase {
    private var directory: URL!
    private var path: String { directory.appendingPathComponent("mail.db").path }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    /// The mail.db schema exactly as it was before the reply-chain / agent_drafts
    /// migration existed (copied verbatim from the pre-change `LocalEngine.schema`).
    private static let oldSchema = [
        "CREATE TABLE IF NOT EXISTS gmail_credential_aliases(account TEXT NOT NULL,identifier TEXT NOT NULL,priority INTEGER NOT NULL,PRIMARY KEY(account,identifier))",
        "CREATE TABLE IF NOT EXISTS gmail_legacy_state(account TEXT NOT NULL,identifier TEXT NOT NULL,metadata BLOB NOT NULL,PRIMARY KEY(account,identifier))",
        "CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v INTEGER)",
        "CREATE TABLE IF NOT EXISTS agent_permissions(account TEXT PRIMARY KEY, read INTEGER NOT NULL, draft INTEGER NOT NULL, organize INTEGER NOT NULL)",
        "CREATE TABLE IF NOT EXISTS agent_audit_key(id INTEGER PRIMARY KEY CHECK(id=1), key BLOB NOT NULL)",
        "CREATE TABLE IF NOT EXISTS agent_actions(ts INTEGER NOT NULL, tool TEXT NOT NULL, account TEXT, target TEXT, args_hash TEXT NOT NULL, result TEXT NOT NULL)",
        "INSERT OR IGNORE INTO meta VALUES('seq', 0)",
        """
        CREATE TABLE IF NOT EXISTS accounts(
          email TEXT PRIMARY KEY, history_id TEXT, page_token TEXT, backfill_done INTEGER DEFAULT 0,
          total INTEGER DEFAULT 0, last_sync INTEGER, last_error TEXT, last_error_kind TEXT, added_at INTEGER,
          kind TEXT DEFAULT 'gmail', imap_host TEXT, imap_port INTEGER)
        """,
        """
        CREATE TABLE IF NOT EXISTS messages(
          account TEXT NOT NULL, id TEXT NOT NULL, thread_id TEXT, date INTEGER, subject TEXT,
          from_name TEXT, from_email TEXT, to_addr TEXT, snippet TEXT, labels TEXT,
          unread INTEGER, starred INTEGER, status TEXT, has_att INTEGER, size INTEGER,
          signature_status TEXT, html BLOB, seq INTEGER, code TEXT, unsub_kind TEXT, unsub TEXT, PRIMARY KEY(account, id))
        """,
        "CREATE INDEX IF NOT EXISTS msg_seq ON messages(seq)",
        "CREATE INDEX IF NOT EXISTS msg_date ON messages(account, date)",
        """
        CREATE TABLE IF NOT EXISTS attachments(
          account TEXT, msg_id TEXT, part_id TEXT, filename TEXT, mime TEXT, size INTEGER, att_id TEXT,
          PRIMARY KEY(account, msg_id, part_id))
        """,
        """
        CREATE TABLE IF NOT EXISTS inline_images(
          account TEXT NOT NULL, msg_id TEXT NOT NULL, cid TEXT NOT NULL, mime TEXT NOT NULL, bytes BLOB NOT NULL,
          PRIMARY KEY(account, msg_id, cid))
        """,
        "CREATE TABLE IF NOT EXISTS account_labels(account TEXT, id TEXT, name TEXT, parent TEXT, type INTEGER, PRIMARY KEY(account,id))",
        "CREATE TABLE IF NOT EXISTS proton_snapshot(account TEXT, id TEXT, PRIMARY KEY(account,id))",
        "CREATE TABLE IF NOT EXISTS muted(account TEXT, sender TEXT, PRIMARY KEY(account, sender))",
        "CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(subject, sender, body, tokenize='trigram')",
    ]

    /// Old-schema database holding synthetic messages, attachments and FTS rows.
    @discardableResult
    private func makeOldDatabase() throws -> Store {
        let store = try Store(path: path)
        for statement in Self.oldSchema { try store.run(statement) }
        try store.run("INSERT INTO accounts(email,kind,history_id,page_token,total,last_error) VALUES('g@example.test','gmail','h-7','p-3',42,'unable to connect'),('i@example.test','imap','uidv-1',NULL,7,NULL)")
        try store.run("""
            INSERT INTO messages(account,id,thread_id,date,subject,from_name,from_email,snippet,unread,starred,status,seq,html)
            VALUES('g@example.test','m1','t1',1000,'First','Sender','s@example.test','snip',1,0,'inbox',3,?)
            """, [.blob(Data("html-1".utf8))])
        try store.run("""
            INSERT INTO messages(account,id,date,subject,from_email,status,seq)
            VALUES('g@example.test','m2',2000,'Second','s2@example.test','archived',4)
            """)
        try store.run("INSERT INTO attachments(account,msg_id,part_id,filename,mime,size,att_id) VALUES('g@example.test','m1','p1','note.txt','text/plain',12,'ref-1')")
        for row in try store.query("SELECT rowid,id,subject,from_email FROM messages") {
            try store.run("INSERT INTO fts(rowid,subject,sender,body) VALUES(?,?,?,?)",
                          [row["rowid"] ?? .null, row["subject"] ?? .null, row["from_email"] ?? .null,
                           .text("body-\(row["id"]?.text ?? "")")])
        }
        try store.run("INSERT INTO agent_permissions VALUES('g@example.test',1,1,0)")
        return store
    }

    private func messageColumns(_ store: Store) throws -> Set<String> {
        Set(try store.query("PRAGMA table_info(messages)").compactMap { $0["name"]?.text })
    }

    private func userVersion(_ store: Store) throws -> Int {
        try store.query("PRAGMA user_version").first?["user_version"]?.int ?? -1
    }

    /// Serializes one SQLValue for snapshot comparison.
    private func cell(_ value: SQLValue?) -> String {
        switch value {
        case .none, .null: return "NULL"
        case .int(let int): return "i:\(int)"
        case .text(let text): return "t:\(text)"
        case .blob(let blob): return "b:\(blob.base64EncodedString())"
        }
    }

    /// A complete snapshot of the database: every sqlite_master row, the
    /// user_version and every row of every ordinary table (FTS5 shadow tables
    /// excluded; the `fts` virtual table's content is included). Used to prove
    /// that a rejected or rolled-back prepare leaves the file byte-for-byte
    /// equivalent at the schema/data level.
    private func snapshot(_ store: Store) throws -> String {
        var lines = ["user_version=\(try userVersion(store))"]
        let objects = try store.query("SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type,name")
        for object in objects {
            lines.append("object|\(cell(object["type"]))|\(cell(object["name"]))|\(cell(object["tbl_name"]))|\(cell(object["sql"]))")
        }
        let tables = objects.filter { $0["type"]?.text == "table" }
            .compactMap { $0["name"]?.text }
            .filter { !$0.hasPrefix("fts_") }
            .sorted()
        for table in tables {
            for row in try store.query("SELECT * FROM \"\(table)\" ORDER BY rowid") {
                let cells = row.keys.sorted().map { "\($0)=\(cell(row[$0]))" }.joined(separator: ",")
                lines.append("row|\(table)|\(cells)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private let newColumns: Set<String> = ["message_id", "in_reply_to", "references_hdr", "cc", "reply_to"]

    func testFreshDatabaseIsStampedAtCurrentVersion() throws {
        let store = try Store(path: path)
        try LocalEngine.prepareDatabase(store)
        XCTAssertEqual(try userVersion(store), 1)
        XCTAssertTrue(newColumns.isSubset(of: try messageColumns(store)))
        XCTAssertEqual(try store.query("SELECT name FROM sqlite_master WHERE name='agent_drafts'").count, 1)
        XCTAssertEqual(try store.query("SELECT name FROM sqlite_master WHERE name='agent_drafts_draft'").count, 1)
        // Re-opening is a no-op, not a second migration.
        try LocalEngine.prepareDatabase(store)
        XCTAssertEqual(try userVersion(store), 1)
    }

    func testOldDatabaseUpgradesPreservingAllDataThroughEnginePath() throws {
        let store = try makeOldDatabase()
        XCTAssertFalse(newColumns.contains(where: { (try? messageColumns(store))?.contains($0) == true }))
        try LocalEngine.prepareDatabase(store)
        XCTAssertEqual(try userVersion(store), 1)
        XCTAssertTrue(newColumns.isSubset(of: try messageColumns(store)))
        try assertDataPreserved(store)
        // Idempotent: a second prepare on the same connection changes nothing.
        try LocalEngine.prepareDatabase(store)
        XCTAssertEqual(try userVersion(store), 1)
        try assertDataPreserved(store)
    }

    func testOldDatabaseUpgradesThroughAccountConfigurationOpenPath() throws {
        let store = try makeOldDatabase()
        let config = AccountConfiguration(path: path)
        XCTAssertEqual(try config.emails(kind: "gmail"), ["g@example.test"])
        XCTAssertEqual(try config.emails(kind: "imap"), ["i@example.test"])
        XCTAssertEqual(try userVersion(store), 1)
        let columns = try messageColumns(store)
        XCTAssertTrue(newColumns.isSubset(of: columns))
        try assertDataPreserved(store)
        // The CLI-visible configuration surface is untouched by the upgrade.
        XCTAssertEqual(try config.gmailClientID(), "")
        try config.setGmailClientID("x.apps.googleusercontent.com")
        XCTAssertEqual(try config.gmailClientID(), "x.apps.googleusercontent.com")
        // A second open through the same path is a no-op.
        XCTAssertEqual(try AccountConfiguration(path: path).emails(kind: "gmail"), ["g@example.test"])
        XCTAssertEqual(try userVersion(store), 1)
    }

    private func assertDataPreserved(_ store: Store, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try store.query("SELECT * FROM messages").count, 2, file: file, line: line)
        XCTAssertEqual(try store.query("SELECT html FROM messages WHERE id='m1'").first?["html"]?.blob, Data("html-1".utf8), file: file, line: line)
        XCTAssertEqual(try store.query("SELECT * FROM fts").count, 2, file: file, line: line)
        XCTAssertEqual(try store.query("SELECT body FROM fts WHERE body='body-m1'").count, 1, file: file, line: line)
        XCTAssertEqual(try store.query("SELECT * FROM attachments").count, 1, file: file, line: line)
        XCTAssertEqual(try store.query("SELECT filename FROM attachments").first?["filename"]?.text, "note.txt", file: file, line: line)
        XCTAssertEqual(try store.query("SELECT history_id FROM accounts WHERE email='g@example.test'").first?["history_id"]?.text, "h-7", file: file, line: line)
        XCTAssertEqual(try store.query("SELECT page_token FROM accounts WHERE email='g@example.test'").first?["page_token"]?.text, "p-3", file: file, line: line)
        XCTAssertEqual(try store.query("SELECT * FROM agent_permissions").count, 1, file: file, line: line)
        XCTAssertEqual(try store.query("SELECT * FROM agent_drafts").count, 0, file: file, line: line)
        XCTAssertEqual(try store.query("SELECT last_error FROM accounts WHERE email='g@example.test'").first?["last_error"]?.text, "unable to connect", file: file, line: line)
    }

    func testForcedFailureRollsBackWholeMigration() throws {
        let store = try makeOldDatabase()
        let before = try snapshot(store)
        XCTAssertThrowsError(try LocalEngine.prepareDatabase(store, beforeCommit: {
            throw SQLError(message: "synthetic migration failure")
        }))
        // The whole open is one transaction: schema replay, fixups and the
        // versioned migration all roll back together.
        XCTAssertEqual(try snapshot(store), before)
        XCTAssertEqual(try userVersion(store), 0)
        for name in newColumns {
            XCTAssertFalse(try messageColumns(store).contains(name), name)
        }
        XCTAssertEqual(try store.query("SELECT name FROM sqlite_master WHERE name LIKE 'agent_drafts%'").count, 0)
        // Old rows are still readable and unchanged after the rollback.
        XCTAssertEqual(try store.query("SELECT * FROM messages").count, 2)
        XCTAssertEqual(try store.query("SELECT subject FROM messages WHERE id='m2'").first?["subject"]?.text, "Second")
        XCTAssertEqual(try store.query("SELECT * FROM fts").count, 2)
        XCTAssertEqual(try store.query("SELECT * FROM attachments").count, 1)
        // The next open retries the migration cleanly.
        try LocalEngine.prepareDatabase(store)
        XCTAssertEqual(try userVersion(store), 1)
        try assertDataPreserved(store)
    }

    func testNewerVersionDatabaseIsRejectedUntouched() throws {
        let store = try makeOldDatabase()
        try store.run("PRAGMA user_version=99")
        let before = try snapshot(store)
        XCTAssertThrowsError(try LocalEngine.prepareDatabase(store)) {
            XCTAssertTrue($0 is SQLError)
        }
        XCTAssertEqual(try userVersion(store), 99)
        // The version check precedes every write: not even the schema replay runs.
        XCTAssertEqual(try snapshot(store), before)
        XCTAssertFalse(newColumns.contains(where: { (try? messageColumns(store))?.contains($0) == true }))
        XCTAssertEqual(try store.query("SELECT name FROM sqlite_master WHERE name='agent_drafts'").count, 0)
        // AccountConfiguration.open() shares the same refusal.
        XCTAssertThrowsError(try AccountConfiguration(path: path).emails(kind: "gmail")) {
            XCTAssertTrue($0 is SQLError)
        }
        XCTAssertEqual(try userVersion(store), 99)
        XCTAssertEqual(try snapshot(store), before)
    }

    func testNewerVersionEmptyDatabaseIsRejectedUntouched() throws {
        let store = try Store(path: path)
        try store.run("PRAGMA user_version=99")
        let before = try snapshot(store)
        XCTAssertThrowsError(try LocalEngine.prepareDatabase(store)) {
            XCTAssertTrue($0 is SQLError)
        }
        // sqlite_master must still be empty: no schema replay ran at all.
        XCTAssertEqual(try store.query("SELECT * FROM sqlite_master").count, 0)
        XCTAssertEqual(try snapshot(store), before)
    }

    /// The abandoned 89e32e4 candidate keyed `agent_drafts` by (account, draft_id).
    /// It was never released — opening it must fail closed with zero writes.
    func testAbandonedDraftShapeIsRejectedUntouched() throws {
        let store = try makeOldDatabase()
        try store.run("""
            CREATE TABLE agent_drafts(account TEXT NOT NULL, draft_id TEXT NOT NULL, message_id TEXT NOT NULL,
            thread_id TEXT, created_at INTEGER NOT NULL, PRIMARY KEY(account, draft_id))
            """)
        try store.run("INSERT INTO agent_drafts VALUES('g@example.test','d1','m1','t1',1)")
        try store.run("PRAGMA user_version=1")
        let before = try snapshot(store)
        XCTAssertThrowsError(try LocalEngine.prepareDatabase(store)) {
            XCTAssertTrue($0 is SQLError)
        }
        // Nothing was written: no schema replay, no index, no state table, version untouched.
        XCTAssertEqual(try snapshot(store), before)
        XCTAssertEqual(try store.query("SELECT name FROM sqlite_master WHERE name='agent_draft_state'").count, 0)
        XCTAssertEqual(try store.query("SELECT * FROM agent_drafts").count, 1)
        // AccountConfiguration.open() refuses identically and writes nothing either.
        XCTAssertThrowsError(try AccountConfiguration(path: path).emails(kind: "gmail")) {
            XCTAssertTrue($0 is SQLError)
        }
        XCTAssertEqual(try snapshot(store), before)
        // And it never silently converts or repairs the table on a retry.
        XCTAssertThrowsError(try LocalEngine.prepareDatabase(store))
        XCTAssertEqual(try snapshot(store), before)
    }

    /// The 9ef9614 release shape (PK(account, message_id), no state table) opens
    /// normally: the state table arrives via the plain idempotent schema replay.
    func testReleasedDraftShapeWithoutStateTableOpens() throws {
        let store = try Store(path: path)
        for statement in LocalEngine.schema where statement != LocalEngine.agentDraftStateTable {
            try store.run(statement)
        }
        try store.run("INSERT INTO agent_drafts VALUES('g@example.test','d1','m1','t1',1)")
        try store.run("PRAGMA user_version=1")
        try LocalEngine.prepareDatabase(store)
        XCTAssertEqual(try userVersion(store), 1)
        XCTAssertEqual(try store.query("SELECT name FROM sqlite_master WHERE name='agent_draft_state'").count, 1)
        // Marker rows are preserved verbatim.
        let rows = try store.query("SELECT * FROM agent_drafts")
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["draft_id"]?.text, "d1")
        XCTAssertEqual(rows[0]["message_id"]?.text, "m1")
        // Re-opening is idempotent.
        let after = try snapshot(store)
        try LocalEngine.prepareDatabase(store)
        XCTAssertEqual(try snapshot(store), after)
    }
}
