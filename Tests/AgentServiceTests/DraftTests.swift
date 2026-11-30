import XCTest
@testable import PigiCore

/// Engine-level `createGmailDraft` tests. All transport goes through a recording
/// `bodyFixture` — nothing here can reach real Gmail, the real keychain or a real
/// mail.db. Every assertion group ends by proving no path ever contained "send"
/// and every POST went to exactly "drafts".
final class DraftTests: XCTestCase {
    private let account = "me@example.test"

    final class GmailTransport: @unchecked Sendable {
        struct Recorded {
            let path: String
            let query: [(String, String)]
            let body: [String: Any]?
        }
        private let lock = NSLock()
        private var records: [Recorded] = []
        var responder: @Sendable (String, [(String, String)], [String: Any]?) throws -> Data = { _, _, _ in
            Data(#"{"id":"draft-1","message":{"id":"msg-1","threadId":"thread-1"}}"#.utf8)
        }
        func call(_ path: String, _ query: [(String, String)], _ body: [String: Any]?) throws -> Data {
            lock.lock()
            records.append(Recorded(path: path, query: query, body: body))
            lock.unlock()
            return try responder(path, query, body)
        }
        var calls: [Recorded] {
            lock.lock(); defer { lock.unlock() }
            return records
        }
        var paths: [String] { calls.map(\.path) }
        var posts: [Recorded] { calls.filter { $0.body != nil } }
        /// The drafts.create guarantee: zero "send" anywhere, every POST to "drafts".
        func assertDraftsOnly(file: StaticString = #filePath, line: UInt = #line) {
            for path in paths {
                XCTAssertFalse(path.lowercased().contains("send"), "path must never send: \(path)", file: file, line: line)
            }
            for post in posts {
                XCTAssertEqual(post.path, "drafts", "every POST must be drafts.create", file: file, line: line)
            }
        }
        /// Decoded RFC 5322 source of the most recent captured drafts.create body.
        func rawDraftMessage(file: StaticString = #filePath, line: UInt = #line) throws -> String {
            let post = try XCTUnwrap(posts.last, "expected a drafts POST", file: file, line: line)
            let message = try XCTUnwrap(post.body?["message"] as? [String: Any], file: file, line: line)
            let raw = try XCTUnwrap(message["raw"] as? String, file: file, line: line)
            var base64 = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            let data = try XCTUnwrap(Data(base64Encoded: base64), "draft raw must be base64url", file: file, line: line)
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func makeEngine(kind: String = "gmail", account: String? = nil) async throws -> (LocalEngine, GmailTransport) {
        let engine = LocalEngine()
        try await engine.useDraftStore()
        let email = account ?? self.account
        try await engine.run("INSERT INTO accounts(email,kind) VALUES(?,?)", [.text(email), .text(kind)])
        let transport = GmailTransport()
        await engine.useGmailFixture(transport, email: email)
        return (engine, transport)
    }

    private func seedParent(_ engine: LocalEngine, account: String? = nil, id: String = "parent",
                            subject: String = "Original", from: String = "them@example.test",
                            replyTo: String? = nil, threadID: String = "thread-1", status: String = "inbox",
                            messageID: String? = "<parent@example.test>", inReplyTo: String? = nil,
                            references: String? = nil) async throws {
        try await engine.run("""
            INSERT INTO messages(account,id,thread_id,subject,from_email,reply_to,status,message_id,in_reply_to,references_hdr)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            """, [.text(account ?? self.account), .text(id), .opt(threadID), .text(subject), .text(from),
                  .opt(replyTo), .text(status), .opt(messageID), .opt(inReplyTo), .opt(references)])
    }

    private func markers(_ engine: LocalEngine) async throws -> [SQLRow] {
        try await engine.rows("SELECT * FROM agent_drafts ORDER BY account,draft_id")
    }

    private func headerValue(_ raw: String, _ name: String) -> String? {
        for line in raw.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix(name.lowercased() + ":") {
                return String(line.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty { break }
        }
        return nil
    }

    private func assertFailure(_ error: Error, _ code: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual((error as? AgentProtocol.Failure)?.code, code, file: file, line: line)
    }

    // MARK: reply-chain persistence (save)

    func testSavePersistsReplyChainHeadersOnInsertAndUpdate() async throws {
        let engine = LocalEngine()
        try await engine.useDraftStore()
        try await engine.run("INSERT INTO accounts(email,kind) VALUES(?,'gmail')", [.text(account)])
        func gmailMessage(id: String, headers: [[String: Any]]) -> [String: Any] {
            ["id": id, "threadId": "t", "internalDate": "1700000000000", "snippet": "s", "labelIds": ["INBOX"],
             "payload": ["headers": headers, "mimeType": "text/plain",
                         "body": ["data": Data("plain".utf8).base64EncodedString()]]]
        }
        try await engine.storeGmail(account, gmailMessage(id: "g1", headers: [
            ["name": "From", "value": "Sender <s@example.test>"],
            ["name": "Message-ID", "value": "<g1@example.test>"],
            ["name": "In-Reply-To", "value": "<p@example.test>"],
            ["name": "References", "value": "<a@x.test> <b@y.test>"],
            ["name": "Cc", "value": "=?utf-8?Q?C=C3=A9?= <c@example.test>"],
            ["name": "Reply-To", "value": "reply@example.test"],
        ]))
        var fetched = try await engine.rows("SELECT * FROM messages WHERE id='g1'")
        var row = try XCTUnwrap(fetched.first)
        XCTAssertEqual(row["message_id"]?.text, "<g1@example.test>")
        XCTAssertEqual(row["in_reply_to"]?.text, "<p@example.test>")
        XCTAssertEqual(row["references_hdr"]?.text, "<a@x.test> <b@y.test>")
        XCTAssertEqual(row["cc"]?.text, "Cé <c@example.test>")
        XCTAssertEqual(row["reply_to"]?.text, "reply@example.test")
        // UPDATE path rewrites the same columns.
        try await engine.storeGmail(account, gmailMessage(id: "g1", headers: [
            ["name": "Message-ID", "value": "<g1b@example.test>"],
            ["name": "References", "value": "<z@x.test>"],
        ]))
        fetched = try await engine.rows("SELECT * FROM messages WHERE id='g1'")
        row = try XCTUnwrap(fetched.first)
        XCTAssertEqual(row["message_id"]?.text, "<g1b@example.test>")
        XCTAssertEqual(row["references_hdr"]?.text, "<z@x.test>")
        XCTAssertNil(row["in_reply_to"]?.text)
        XCTAssertNil(row["cc"]?.text)
        XCTAssertNil(row["reply_to"]?.text)
    }

    // MARK: drafts.create

    func testReplyDraftPostsOnceToDraftsWithThreadingHeaders() async throws {
        let (engine, transport) = try await makeEngine()
        try await seedParent(engine, subject: "Quarterly plan", replyTo: "back@example.test",
                             references: "<r1@x.test> <r2@x.test>")
        let result = try await engine.createGmailDraft(account: account, replyTo: "parent", text: "answer body")
        XCTAssertEqual(result.draftID, "draft-1")
        XCTAssertEqual(result.messageID, "msg-1")
        XCTAssertEqual(result.threadID, "thread-1")
        XCTAssertEqual(transport.paths, ["drafts"])
        let post = try XCTUnwrap(transport.posts.first)
        let message = try XCTUnwrap(post.body?["message"] as? [String: Any])
        XCTAssertEqual(message["threadId"] as? String, "thread-1")
        let raw = try transport.rawDraftMessage()
        let stripped = raw.replacingOccurrences(of: "\r\n", with: "")
        XCTAssertFalse(stripped.contains("\n"), "no bare LF")
        XCTAssertFalse(stripped.contains("\r"), "no bare CR")
        XCTAssertEqual(headerValue(raw, "From"), account)
        XCTAssertEqual(headerValue(raw, "To"), "back@example.test")
        XCTAssertEqual(headerValue(raw, "Subject"), "Re: Quarterly plan")
        XCTAssertEqual(headerValue(raw, "In-Reply-To"), "<parent@example.test>")
        XCTAssertEqual(headerValue(raw, "References"), "<r1@x.test> <r2@x.test> <parent@example.test>")
        XCTAssertEqual(headerValue(raw, "MIME-Version"), "1.0")
        XCTAssertEqual(headerValue(raw, "Content-Type"), "text/plain; charset=UTF-8")
        XCTAssertEqual(headerValue(raw, "Content-Transfer-Encoding"), "base64")
        let body = try XCTUnwrap(raw.components(separatedBy: "\r\n\r\n").last)
        let decoded = try XCTUnwrap(Data(base64Encoded: body.replacingOccurrences(of: "\r\n", with: "")))
        XCTAssertEqual(String(decoding: decoded, as: UTF8.self), "answer body")
        XCTAssertLessThanOrEqual(body.components(separatedBy: "\r\n").map(\.count).max() ?? 0, 76)
        // Marker row is keyed by draft id for this account only.
        let rows = try await markers(engine)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["account"]?.text, account)
        XCTAssertEqual(rows[0]["draft_id"]?.text, "draft-1")
        XCTAssertEqual(rows[0]["message_id"]?.text, "msg-1")
        XCTAssertEqual(rows[0]["thread_id"]?.text, "thread-1")
        let marked = try await engine.isAgentDraft(account: account, messageID: "msg-1")
        let markedOther = try await engine.isAgentDraft(account: "other@example.test", messageID: "msg-1")
        XCTAssertTrue(marked)
        XCTAssertFalse(markedOther)
        transport.assertDraftsOnly()
    }

    func testReplyUsesParentReferencesOrFallsBackToInReplyToAndKeepsRePrefix() async throws {
        let (engine, transport) = try await makeEngine()
        // No stored References: chain falls back to the parent's In-Reply-To.
        try await seedParent(engine, id: "p1", inReplyTo: "<earlier@x.test>")
        _ = try await engine.createGmailDraft(account: account, replyTo: "p1", to: ["a@b.test"], text: "x")
        var raw = try transport.rawDraftMessage()
        XCTAssertEqual(headerValue(raw, "In-Reply-To"), "<parent@example.test>")
        XCTAssertEqual(headerValue(raw, "References"), "<earlier@x.test> <parent@example.test>")
        // "Re:" is not doubled, and a duplicated parent id is not repeated in References.
        transport.responder = { _, _, _ in Data(#"{"id":"d2","message":{"id":"m2","threadId":"thread-1"}}"#.utf8) }
        try await seedParent(engine, id: "p2", subject: "re: already", references: "<parent@example.test>")
        _ = try await engine.createGmailDraft(account: account, replyTo: "p2", text: "x")
        raw = try transport.rawDraftMessage()
        XCTAssertEqual(headerValue(raw, "Subject"), "re: already")
        XCTAssertEqual(headerValue(raw, "References"), "<parent@example.test>")
        transport.assertDraftsOnly()
    }

    func testReplyBackfillsMissingParentHeadersThroughOneMetadataFetch() async throws {
        let (engine, transport) = try await makeEngine()
        try await seedParent(engine, id: "old", messageID: nil)
        transport.responder = { path, query, _ in
            if path == "messages/old" {
                let names = query.filter { $0.0 == "metadataHeaders" }.map(\.1)
                XCTAssertEqual(Set(names), ["Message-ID", "In-Reply-To", "References", "Cc", "Reply-To"])
                XCTAssertTrue(query.contains { $0 == ("format", "metadata") })
                return Data(#"{"payload":{"headers":[{"name":"Message-ID","value":"<fetched@example.test>"},{"name":"references","value":"<old-ref@x.test>"},{"name":"Reply-To","value":"fetched-reply@example.test"},{"name":"Cc","value":"cc@example.test"}]}}"#.utf8)
            }
            return Data(#"{"id":"draft-9","message":{"id":"msg-9","threadId":"thread-1"}}"#.utf8)
        }
        _ = try await engine.createGmailDraft(account: account, replyTo: "old", text: "x")
        XCTAssertEqual(transport.paths, ["messages/old", "drafts"])
        let oldRows = try await engine.rows("SELECT * FROM messages WHERE id='old'")
        let row = try XCTUnwrap(oldRows.first)
        XCTAssertEqual(row["message_id"]?.text, "<fetched@example.test>")
        XCTAssertEqual(row["references_hdr"]?.text, "<old-ref@x.test>")
        XCTAssertEqual(row["cc"]?.text, "cc@example.test")
        XCTAssertEqual(row["reply_to"]?.text, "fetched-reply@example.test")
        let raw = try transport.rawDraftMessage()
        XCTAssertEqual(headerValue(raw, "To"), "fetched-reply@example.test")
        XCTAssertEqual(headerValue(raw, "In-Reply-To"), "<fetched@example.test>")
        XCTAssertEqual(headerValue(raw, "References"), "<old-ref@x.test> <fetched@example.test>")
        transport.assertDraftsOnly()
    }

    func testNonReplyDraftOmitsThreadingHeaders() async throws {
        let (engine, transport) = try await makeEngine()
        let result = try await engine.createGmailDraft(
            account: account, to: ["A <a@example.test>"], cc: ["c@example.test"],
            subject: "新功能", text: "body")
        XCTAssertEqual(result.draftID, "draft-1")
        let post = try XCTUnwrap(transport.posts.first)
        XCTAssertEqual(transport.paths, ["drafts"])
        let message = try XCTUnwrap(post.body?["message"] as? [String: Any])
        XCTAssertNil(message["threadId"])
        let raw = try transport.rawDraftMessage()
        XCTAssertNil(headerValue(raw, "In-Reply-To"))
        XCTAssertNil(headerValue(raw, "References"))
        XCTAssertEqual(headerValue(raw, "To"), "A <a@example.test>")
        XCTAssertEqual(headerValue(raw, "Cc"), "c@example.test")
        let subject = try XCTUnwrap(headerValue(raw, "Subject"))
        XCTAssertTrue(subject.hasPrefix("=?UTF-8?B?"), subject)
        transport.assertDraftsOnly()
    }

    func testCapabilityDenialsAndUnknownAccountMakeNoCalls() async throws {
        let (engine, transport) = try await makeEngine()
        try await seedParent(engine)
        try await engine.setAgentPermissions(account: account, permissions: .init(read: true, draft: false, organize: false))
        do {
            _ = try await engine.createGmailDraft(account: account, text: "x")
            XCTFail("draft revoked must fail")
        } catch { assertFailure(error, "permission_denied") }
        // A reply additionally requires read: draft alone is not enough.
        try await engine.setAgentPermissions(account: account, permissions: .init(read: false, draft: true, organize: false))
        do {
            _ = try await engine.createGmailDraft(account: account, replyTo: "parent", text: "x")
            XCTFail("read revoked reply must fail")
        } catch { assertFailure(error, "permission_denied") }
        // The same non-reply draft works without read.
        _ = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
        do {
            _ = try await engine.createGmailDraft(account: "ghost@example.test", to: ["a@b.test"], text: "x")
            XCTFail("unknown account must fail")
        } catch { assertFailure(error, "permission_denied") }
        XCTAssertEqual(transport.paths, ["drafts"], "denied calls must not reach the transport")
        transport.assertDraftsOnly()
    }

    func testParentFromAnotherAccountIsRejectedWithoutNetwork() async throws {
        let (engine, transport) = try await makeEngine()
        try await seedParent(engine, account: "other@example.test", id: "shared")
        do {
            _ = try await engine.createGmailDraft(account: account, replyTo: "shared", text: "x")
            XCTFail("cross-account parent must fail")
        } catch { assertFailure(error, "not_found") }
        XCTAssertTrue(transport.paths.isEmpty)
        transport.assertDraftsOnly()
    }

    func testNonGmailAndInvalidInputsAreRejectedWithoutNetwork() async throws {
        let (imap, imapTransport) = try await makeEngine(kind: "imap", account: "imap@example.test")
        do {
            _ = try await imap.createGmailDraft(account: "imap@example.test", to: ["a@b.test"], text: "x")
            XCTFail("IMAP account must fail")
        } catch { XCTAssertTrue(error is SQLError) }
        let (engine, transport) = try await makeEngine()
        try await seedParent(engine)
        do {
            _ = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "   ")
            XCTFail("empty body must fail")
        } catch { assertFailure(error, "invalid_request") }
        do {
            _ = try await engine.createGmailDraft(account: account, to: ["a@b.test"],
                                                  text: String(repeating: "x", count: 256 * 1024 + 1))
            XCTFail("oversized body must fail")
        } catch { assertFailure(error, "too_large") }
        do {
            _ = try await engine.createGmailDraft(account: account, text: "x")
            XCTFail("no recipients must fail")
        } catch { assertFailure(error, "invalid_request") }
        do {
            _ = try await engine.createGmailDraft(account: account, replyTo: "ghost", text: "x")
            XCTFail("missing parent must fail")
        } catch { assertFailure(error, "not_found") }
        try await seedParent(engine, id: "gone", status: "deleted")
        do {
            _ = try await engine.createGmailDraft(account: account, replyTo: "gone", text: "x")
            XCTFail("deleted parent must fail")
        } catch { assertFailure(error, "not_found") }
        // The one valid call proves the checks above rejected before the transport.
        _ = try await engine.createGmailDraft(account: account, replyTo: "parent", to: ["a@b.test"], subject: "x", text: "x")
        for (to, cc, subject) in [
            (["a@b.test\nBcc: evil@x.test"], [] as [String], "ok"),
            (["not-an-address"], [] as [String], "ok"),
            ([] as [String], ["a@b.test\rc"], "ok"),
            (["a@b.test"], [] as [String], "ok\r\nBcc: evil@x.test"),
        ] {
            do {
                _ = try await engine.createGmailDraft(account: account, to: to, cc: cc, subject: subject, text: "x")
                XCTFail("injection must fail: \(to) \(cc) \(subject)")
            } catch { assertFailure(error, "invalid_request") }
        }
        XCTAssertEqual(transport.paths, ["drafts"], "only the valid call may reach the transport")
        transport.assertDraftsOnly()
        imapTransport.assertDraftsOnly()
    }

    func testNoMarkerOnRemoteErrorOrMalformedReply() async throws {
        let (engine, transport) = try await makeEngine()
        transport.responder = { _, _, _ in throw GmailFailure(status: 500, detail: "synthetic") }
        do {
            _ = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
            XCTFail("remote failure must throw")
        } catch { XCTAssertTrue(error is GmailFailure) }
        let afterRemoteError = try await markers(engine)
        XCTAssertTrue(afterRemoteError.isEmpty)
        transport.responder = { _, _, _ in Data(#"{"unexpected":true}"#.utf8) }
        do {
            _ = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
            XCTFail("malformed reply must throw")
        } catch { XCTAssertTrue(error is SQLError) }
        let afterMalformed = try await markers(engine)
        XCTAssertTrue(afterMalformed.isEmpty)
        let markedFailed = try await engine.isAgentDraft(account: account, messageID: "msg-1")
        XCTAssertFalse(markedFailed)
        transport.assertDraftsOnly()
    }

    func testDeleteAccountRemovesOnlyItsOwnMarkers() async throws {
        var secrets: [String: String] = [:]
        let credentials = CredentialStore(read: { secrets[$0] }, write: { key, value in
            secrets[key] = value.isEmpty ? nil : value; return true
        })
        let engine = LocalEngine(credentials: credentials)
        try await engine.useDraftStore()
        try await engine.run("INSERT INTO accounts(email,kind) VALUES('a@example.test','gmail'),('b@example.test','gmail')")
        for account in ["a@example.test", "b@example.test"] {
            try await engine.run("INSERT INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,1)",
                                 [.text(account), .text("d-\(account)"), .text("m-\(account)"), .opt("t")])
        }
        let privacy = await MainActor.run {
            TranslationPrivacySettings(defaults: UserDefaults(suiteName: "pigi.draft.tests.\(UUID().uuidString)")!)
        }
        try await engine.deleteAccount("a@example.test", privacy: privacy)
        let rows = try await markers(engine)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["account"]?.text, "b@example.test")
    }
}

private extension LocalEngine {
    /// Same prepare contract as `db()`, on an in-memory store.
    func useDraftStore() throws {
        let memory = try Store(path: ":memory:")
        try LocalEngine.prepareDatabase(memory)
        store = memory
        translationCache = SQLiteTranslationCache(path: ":memory:")
    }
    func useGmailFixture(_ transport: DraftTests.GmailTransport, email: String) {
        sessions[email] = GmailSession(email: email, bodyFixture: { path, query, body in
            try transport.call(path, query, body)
        })
    }
    func run(_ sql: String, _ args: [SQLValue] = []) throws { _ = try db().run(sql, args) }
    func rows(_ sql: String, _ args: [SQLValue] = []) throws -> [SQLRow] { try db().query(sql, args) }
}
