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
        } catch { XCTAssertTrue(error is GmailDraftOutcomeUnknown) }
        let afterRemoteError = try await markers(engine)
        XCTAssertTrue(afterRemoteError.isEmpty)
        // A definitive rejection is not ambiguous and stays a GmailFailure.
        transport.responder = { _, _, _ in throw GmailFailure(status: 400, detail: "synthetic") }
        do {
            _ = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
            XCTFail("client failure must throw")
        } catch { XCTAssertTrue(error is GmailFailure) }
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

    // MARK: response id validation

    func testBlankResponseIdsAreRejectedWithoutMarker() async throws {
        let (engine, transport) = try await makeEngine()
        for reply in [
            #"{"id":"","message":{"id":"x"}}"#,
            #"{"id":"d","message":{"id":"  "}}"#,
            #"{"id":" \n","message":{"id":""}}"#,
            #"{"id":"d"}"#,
        ] {
            transport.responder = { _, _, _ in Data(reply.utf8) }
            do {
                _ = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
                XCTFail("blank/missing ids must throw: \(reply)")
            } catch { XCTAssertTrue(error is SQLError) }
        }
        XCTAssertEqual(transport.posts.count, 4)
        let noMarkers = try await markers(engine)
        XCTAssertTrue(noMarkers.isEmpty)
        // A blank threadId is not an id: it becomes nil, the draft is still marked.
        transport.responder = { _, _, _ in Data(#"{"id":"d","message":{"id":"m2","threadId":"  "}}"#.utf8) }
        let result = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
        XCTAssertNil(result.threadID)
        let rows = try await markers(engine)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows[0]["thread_id"]?.text)
        transport.assertDraftsOnly()
    }

    // MARK: address validation

    func testSingleAddressValidation() {
        for accepted in ["a@x.test", "Name <a@x.test>", " a@x.test "] {
            XCTAssertTrue(LocalEngine.isSingleAddress(accepted), accepted)
        }
        for rejected in [
            "Name <a@x.test>, b@x.test", "a@x.test, b@x.test", "a@x.test b@x.test",
            "<a@x.test> junk", "Name <a@x.test> <b@x.test>", "a@x.test>", "<a@x.test",
            "a@@x", "@x", "a@", "a@x.test;b@x.test", "", "  ", "\"Q\" <a@x.test>",
            "a@x.test\nb@x.test", "a@x.test\r\nBcc: e@x.test", "a@x.test\te@x.test",
        ] {
            XCTAssertFalse(LocalEngine.isSingleAddress(rejected), rejected)
        }
    }

    func testMultiAddressReplyToFailsClosedWithoutNetwork() async throws {
        let (engine, transport) = try await makeEngine()
        try await seedParent(engine, replyTo: "A <a@x.test>, b@x.test")
        do {
            _ = try await engine.createGmailDraft(account: account, replyTo: "parent", text: "x")
            XCTFail("multi-address Reply-To must fail")
        } catch { assertFailure(error, "invalid_request") }
        XCTAssertTrue(transport.paths.isEmpty, "no network call may happen")
        // An explicit to still works: the unusable default is just skipped.
        _ = try await engine.createGmailDraft(account: account, replyTo: "parent", to: ["a@b.test"], text: "x")
        XCTAssertEqual(transport.paths, ["drafts"])
        transport.assertDraftsOnly()
    }

    // MARK: marker lifecycle (reconcile)

    func testReconcileTracksNewMessageIDsForKnownDrafts() async throws {
        let (engine, transport) = try await makeEngine()
        let session = await engine.gmailSession(account)
        let gm = try XCTUnwrap(session)
        transport.responder = { _, _, _ in Data(#"{"id":"D","message":{"id":"M1","threadId":"t-1"}}"#.utf8) }
        let result = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
        XCTAssertEqual(result.draftID, "D")
        // Gmail-side edit: same draft id, new message id.
        transport.responder = { _, _, _ in Data(#"{"id":"D","message":{"id":"M2","threadId":"t-1"}}"#.utf8) }
        try await engine.reconcileAgentDrafts(gm, account: account)
        let markedM1 = try await engine.isAgentDraft(account: account, messageID: "M1")
        let markedM2 = try await engine.isAgentDraft(account: account, messageID: "M2")
        XCTAssertTrue(markedM1)
        XCTAssertTrue(markedM2)
        let rows = try await markers(engine)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map { $0["draft_id"]?.text }), ["D"])
        XCTAssertEqual(Set(rows.map { $0["thread_id"]?.text }), ["t-1"])
        // Idempotent: a second reconcile inserts nothing.
        try await engine.reconcileAgentDrafts(gm, account: account)
        let recount = try await markers(engine)
        XCTAssertEqual(recount.count, 2)
        XCTAssertEqual(transport.paths.filter { $0.hasPrefix("drafts/") }, ["drafts/D", "drafts/D"])
        transport.assertDraftsOnly()
    }

    func testReconcileLeavesRowsWhenDraftIsGone() async throws {
        let (engine, transport) = try await makeEngine()
        let session = await engine.gmailSession(account)
        let gm = try XCTUnwrap(session)
        try await engine.run("INSERT INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,1)",
                             [.text(account), .text("D"), .text("M1"), .text("t")])
        transport.responder = { _, _, _ in throw GmailFailure(status: 404, detail: "synthetic") }
        try await engine.reconcileAgentDrafts(gm, account: account)
        let kept = try await markers(engine)
        XCTAssertEqual(kept.count, 1)
        let keptMarked = try await engine.isAgentDraft(account: account, messageID: "M1")
        XCTAssertTrue(keptMarked)
        // Non-404 failures propagate to the caller (sync swallows them itself).
        transport.responder = { _, _, _ in throw GmailFailure(status: 500, detail: "synthetic") }
        do {
            try await engine.reconcileAgentDrafts(gm, account: account)
            XCTFail("non-404 must rethrow")
        } catch { XCTAssertTrue(error is GmailFailure) }
        transport.assertDraftsOnly()
    }

    func testReconcileOnlyTouchesTheCalledAccount() async throws {
        let (engine, transport) = try await makeEngine()
        let session = await engine.gmailSession(account)
        let gm = try XCTUnwrap(session)
        try await engine.run("INSERT INTO accounts(email,kind) VALUES('other@example.test','gmail')")
        try await engine.run("INSERT INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,1)",
                             [.text(account), .text("DA"), .text("MA"), .text("t")])
        try await engine.run("INSERT INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,1)",
                             [.text("other@example.test"), .text("DB"), .text("MB"), .text("t")])
        transport.responder = { path, _, _ in Data(#"{"id":"DA","message":{"id":"MX","threadId":"t2"}}"#.utf8) }
        try await engine.reconcileAgentDrafts(gm, account: account)
        // Only this account's draft ids were read, and only via GET.
        XCTAssertEqual(transport.paths, ["drafts/DA"])
        XCTAssertTrue(transport.posts.isEmpty)
        let rows = try await markers(engine)
        XCTAssertEqual(rows.count, 3)
        let other = rows.filter { $0["account"]?.text == "other@example.test" }
        XCTAssertEqual(other.count, 1)
        XCTAssertEqual(other[0]["draft_id"]?.text, "DB")
        transport.assertDraftsOnly()
    }

    // MARK: reconcile wiring inside incremental sync

    private static func gmailMessageJSON(id: String, threadID: String = "t-1", labels: [String]) -> Data {
        let body = Data("draft body".utf8).base64EncodedString()
        let labelList = labels.map { "\"\($0)\"" }.joined(separator: ",")
        let json = """
            {"id":"\(id)","threadId":"\(threadID)","internalDate":"1700000000000","snippet":"s","labelIds":[\(labelList)],"payload":{"mimeType":"text/plain","headers":[{"name":"From","value":"me@example.test"}],"body":{"data":"\(body)"}}}
            """
        return Data(json.utf8)
    }

    func testIncrementalSyncReconcilesAfterDraftActivity() async throws {
        let (engine, transport) = try await makeEngine()
        let session = await engine.gmailSession(account)
        let gm = try XCTUnwrap(session)
        // Marker for draft D's old message id M1; Gmail edited it into M2.
        try await engine.run("INSERT INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,1)",
                             [.text(account), .text("D"), .text("M1"), .text("t-1")])
        transport.responder = { path, _, _ in
            switch path {
            case "history":
                return Data(#"{"history":[{"messagesDeleted":[{"message":{"id":"M1"}}],"messagesAdded":[{"message":{"id":"M2"}}]}],"historyId":"h9"}"#.utf8)
            case "messages/M2":
                return Self.gmailMessageJSON(id: "M2", labels: ["DRAFT"])
            case "drafts/D":
                return Data(#"{"id":"D","message":{"id":"M2","threadId":"t-1"}}"#.utf8)
            default:
                return Data("{}".utf8)
            }
        }
        let progressed = try await engine.incremental(gm, account, startHistory: "h0")
        XCTAssertTrue(progressed)
        let keptM1 = try await engine.isAgentDraft(account: account, messageID: "M1")
        let keptM2 = try await engine.isAgentDraft(account: account, messageID: "M2")
        XCTAssertTrue(keptM1)
        XCTAssertTrue(keptM2)
        XCTAssertEqual(transport.paths.filter { $0.hasPrefix("drafts/") }, ["drafts/D"])
        transport.assertDraftsOnly()
    }

    func testIncrementalWithoutDraftActivityNeverReadsDrafts() async throws {
        let (engine, transport) = try await makeEngine()
        let session = await engine.gmailSession(account)
        let gm = try XCTUnwrap(session)
        // The account has a marker, but this cycle involves no draft activity.
        try await engine.run("INSERT INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,1)",
                             [.text(account), .text("D"), .text("M1"), .text("t-1")])
        transport.responder = { path, _, _ in
            switch path {
            case "history":
                return Data(#"{"history":[{"messagesAdded":[{"message":{"id":"M9"}}]}],"historyId":"h9"}"#.utf8)
            case "messages/M9":
                return Self.gmailMessageJSON(id: "M9", labels: ["INBOX"])
            default:
                return Data("{}".utf8)
            }
        }
        let progressed = try await engine.incremental(gm, account, startHistory: "h0")
        XCTAssertTrue(progressed)
        XCTAssertTrue(transport.paths.filter { $0.hasPrefix("drafts/") }.isEmpty)
        transport.assertDraftsOnly()
    }

    func testReconcileErrorInsideSyncDoesNotFailTheSync() async throws {
        let (engine, transport) = try await makeEngine()
        let session = await engine.gmailSession(account)
        let gm = try XCTUnwrap(session)
        try await engine.run("INSERT INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,1)",
                             [.text(account), .text("D"), .text("M1"), .text("t-1")])
        transport.responder = { path, _, _ in
            switch path {
            case "history":
                return Data(#"{"history":[{"messagesDeleted":[{"message":{"id":"M1"}}]}],"historyId":"h9"}"#.utf8)
            case "drafts/D":
                throw GmailFailure(status: 500, detail: "synthetic")
            default:
                return Data("{}".utf8)
            }
        }
        let progressed = try await engine.incremental(gm, account, startHistory: "h0")
        XCTAssertTrue(progressed, "a failing reconcile must not fail the sync")
        let history = try await engine.rows("SELECT history_id FROM accounts WHERE email=?", [.text(account)])
        XCTAssertEqual(history.first?["history_id"]?.text, "h9")
        transport.assertDraftsOnly()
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
    @discardableResult
    func useGmailFixture(_ transport: DraftTests.GmailTransport, email: String) -> GmailSession {
        let session = GmailSession(email: email, bodyFixture: { path, query, body in
            try transport.call(path, query, body)
        })
        sessions[email] = session
        return session
    }
    func useGmailSession(_ session: GmailSession, email: String) {
        sessions[email] = session
    }
    func gmailSession(_ email: String) -> GmailSession? { sessions[email] }
    func run(_ sql: String, _ args: [SQLValue] = []) throws { _ = try db().run(sql, args) }
    func rows(_ sql: String, _ args: [SQLValue] = []) throws -> [SQLRow] { try db().query(sql, args) }
}
