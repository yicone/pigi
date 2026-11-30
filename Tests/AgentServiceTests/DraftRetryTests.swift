import XCTest
@testable import PigiCore

/// A drafts.create POST that fails ambiguously (5xx or a transport error) must
/// not be retried: the first attempt may already exist server-side. These tests
/// drive the REAL retry loop in `GmailSession.call` through a URLProtocol fake
/// on an ephemeral URLSession, so every request is answered in-process and
/// nothing can leave the machine. The refresh token comes from an in-memory
/// `CredentialStore`; `AccountConfiguration` opens mail.db only under the
/// isolated support directory, so these tests require the same
/// `CFFIXED_USER_HOME` isolation as the rest of the suite.
final class DraftRetryTests: XCTestCase {
    private let account = "me@example.test"

    /// Answers every request in-process and records what was sent.
    private final class FakeGmailURLProtocol: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var recorded: [URLRequest] = []
        nonisolated(unsafe) private static var responder: (URLRequest) throws -> (Int, Data) = { _ in (200, Data()) }

        static func reset(_ responder: @escaping (URLRequest) throws -> (Int, Data)) {
            lock.lock()
            recorded = []
            self.responder = responder
            lock.unlock()
        }
        static var requests: [URLRequest] {
            lock.lock(); defer { lock.unlock() }
            return recorded
        }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lock.lock()
            Self.recorded.append(request)
            let responder = Self.responder
            Self.lock.unlock()
            do {
                let (status, data) = try responder(request)
                let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                               httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        override func stopLoading() {}
    }

    /// Engine with a GmailSession wired to the URLProtocol fake: the retry loop,
    /// token refresh and credential lookup all run for real; only the wire is fake.
    private func makeEngine(responder: @escaping (URLRequest) throws -> (Int, Data)) async throws -> LocalEngine {
        FakeGmailURLProtocol.reset(responder)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeGmailURLProtocol.self]
        let session = GmailSession(
            email: account,
            credentials: CredentialStore(read: { _ in "synthetic-refresh" }, write: { _, _ in true }),
            refreshToken: { _ in GmailAuth.Token(accessToken: "synthetic-access", refreshToken: nil,
                                                 expiresAt: Date().addingTimeInterval(3600)) },
            urlSession: URLSession(configuration: config))
        let engine = LocalEngine()
        try await engine.useDraftStore()
        try await engine.run("INSERT INTO accounts(email,kind) VALUES(?,?)", [.text(account), .text("gmail")])
        await engine.useGmailSession(session, email: account)
        return engine
    }

    private func posts() -> [URLRequest] {
        FakeGmailURLProtocol.requests.filter { $0.httpMethod == "POST" }
    }

    private func assertNoSend(file: StaticString = #filePath, line: UInt = #line) {
        for request in FakeGmailURLProtocol.requests {
            let url = request.url?.absoluteString.lowercased() ?? ""
            XCTAssertFalse(url.contains("send"), "no request may go to a send endpoint: \(url)", file: file, line: line)
            if request.httpMethod == "POST" {
                XCTAssertEqual(request.url?.path, "/gmail/v1/users/me/drafts",
                               "every POST must be drafts.create", file: file, line: line)
            }
        }
    }

    func testServerErrorDraftPostIsNotRetried() async throws {
        var created = 0
        let engine = try await makeEngine { request in
            // The fake counts the POST as a stored draft: it exists server-side
            // even though the client saw a 500 — exactly why no retry is safe.
            if request.httpMethod == "POST" { created += 1 }
            return (500, Data("synthetic".utf8))
        }
        do {
            _ = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
            XCTFail("500 must throw")
        } catch { XCTAssertTrue(error is GmailDraftOutcomeUnknown) }
        XCTAssertEqual(created, 1, "the POST ran exactly once")
        XCTAssertEqual(posts().count, 1)
        let markers = try await engine.rows("SELECT * FROM agent_drafts")
        XCTAssertEqual(markers.count, 0)
        assertNoSend()
    }

    func testTransportErrorDraftPostIsNotRetried() async throws {
        var created = 0
        let engine = try await makeEngine { request in
            if request.httpMethod == "POST" { created += 1 }
            throw URLError(.timedOut)
        }
        do {
            _ = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
            XCTFail("timeout must throw")
        } catch { XCTAssertTrue(error is GmailDraftOutcomeUnknown) }
        XCTAssertEqual(created, 1)
        XCTAssertEqual(posts().count, 1)
        let markers = try await engine.rows("SELECT * FROM agent_drafts")
        XCTAssertEqual(markers.count, 0)
        assertNoSend()
    }

    func testUnauthorizedDraftPostRefreshesOnceAndRetries() async throws {
        var responses = [(401, Data("expired".utf8)),
                         (200, Data(#"{"id":"d1","message":{"id":"m1","threadId":"t1"}}"#.utf8))]
        let engine = try await makeEngine { _ in responses.removeFirst() }
        let result = try await engine.createGmailDraft(account: account, to: ["a@b.test"], text: "x")
        XCTAssertEqual(result.draftID, "d1")
        // 401 is a rejection, not ambiguity: one token refresh, then one more POST.
        XCTAssertEqual(posts().count, 2)
        let markers = try await engine.rows("SELECT * FROM agent_drafts")
        XCTAssertEqual(markers.count, 1)
        assertNoSend()
    }

    func testGetStillRetriesServerErrors() async throws {
        var calls = 0
        let engine = try await makeEngine { _ in
            calls += 1
            return calls == 1 ? (500, Data("synthetic".utf8)) : (200, Data(#"{"id":"m9"}"#.utf8))
        }
        let session = await engine.gmailSession(account)
        let gm = try XCTUnwrap(session)
        // GETs keep the old behavior: 500 is retried (one backoff ~1s).
        let data = try await gm.call("messages/whatever")
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(reply["id"] as? String, "m9")
        XCTAssertEqual(calls, 2)
        assertNoSend()
    }
}

private extension LocalEngine {
    func useDraftStore() throws {
        let memory = try Store(path: ":memory:")
        try LocalEngine.prepareDatabase(memory)
        store = memory
        translationCache = SQLiteTranslationCache(path: ":memory:")
    }
    func useGmailSession(_ session: GmailSession, email: String) {
        sessions[email] = session
    }
    func gmailSession(_ email: String) -> GmailSession? { sessions[email] }
    func run(_ sql: String, _ args: [SQLValue] = []) throws { _ = try db().run(sql, args) }
    func rows(_ sql: String, _ args: [SQLValue] = []) throws -> [SQLRow] { try db().query(sql, args) }
}
