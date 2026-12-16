import XCTest
import CryptoKit
import Darwin
@testable import PigiCore

private extension LocalEngine {
    func seedTokenFixtures(path: String = ":memory:") throws {
        let s = try Store(path: path)
        try Self.prepareDatabase(s)
        store = s
        translationCache = SQLiteTranslationCache(path: ":memory:")
        for account in ["a@example.invalid", "b@example.invalid"] {
            try s.run("INSERT INTO accounts(email,kind) VALUES(?,'synthetic')", [.text(account)])
            try s.run("INSERT INTO messages(account,id,date,subject,status,code) VALUES(?,'m',?,'PRIVATE_SUBJECT','inbox','123456')", [.text(account), .int(Self.agentNow)])
            try s.run("INSERT INTO fts(rowid,subject,body) SELECT rowid,subject,'PRIVATE_BODY' FROM messages WHERE account=?", [.text(account)])
        }
    }
    func reopenTokenFixtures(path: String) throws {
        let s = try Store(path: path)
        try Self.prepareDatabase(s)
        store = s
    }
    func tokenSQL(_ sql: String, _ args: [SQLValue] = []) throws -> [SQLRow] { try db().query(sql, args) }
    func expireToken(_ kid: String) throws { try db().run("UPDATE agent_tokens SET expires_at=1 WHERE kid=?", [.text(kid)]) }
    func breakTokenAudit(finish: Bool) throws {
        if finish { try db().run("CREATE TRIGGER fail_finish BEFORE UPDATE ON agent_actions BEGIN SELECT RAISE(ABORT,'synthetic'); END") }
        else { try db().run("DROP TABLE agent_actions") }
    }
}

final class AgentTokenTests: IsolatedPreferencesTestCase {
    private func fixture() async throws -> (LocalEngine, AgentCaller, String) {
        let engine = LocalEngine(credentials: .init(read: { _ in nil }, write: { _, _ in true }))
        try await engine.seedTokenFixtures()
        let caller = try await engine.createAgentCaller(displayName: "Synthetic caller")
        let token = try await engine.issueAgentToken(callerID: caller.id)
        return (engine, caller, token)
    }
    private func call(_ engine: LocalEngine, _ token: String?, _ method: String = "accounts", account: String? = nil, version: Int = 2) async throws -> AgentProtocol.Result {
        try await engine.agentRead(.init(version: version, id: "test", method: method, params: .init(account: account), token: token))
    }
    private func denied(_ expected: String, _ action: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("expected failure", file: file, line: line) }
        catch { XCTAssertEqual((error as? AgentProtocol.Failure)?.code, expected, file: file, line: line) }
    }

    func testLifecycleRotationRevocationExpiryAndDisable() async throws {
        let (e, c, token) = try await fixture()
        let callers = try await e.agentCallers()
        XCTAssertEqual(callers.count, 1)
        XCTAssertEqual(callers.first?.id, c.id)
        XCTAssertEqual(token.count, 63)
        let second = try await e.issueAgentToken(callerID: c.id)
        await denied("invalid_request") { _ = try await e.issueAgentToken(callerID: c.id) }
        let metadata = try await e.agentTokens(callerID: c.id)
        XCTAssertEqual(metadata.count, 2)
        XCTAssertTrue(metadata.allSatisfy { $0.expiresAt == nil })
        let kid = try XCTUnwrap(LocalEngine.tokenKid(token))
        let stored = try await e.tokenSQL("SELECT token_hash FROM agent_tokens WHERE kid=?", [.text(kid)])
        XCTAssertEqual(stored.first?["token_hash"]?.blob, Data(SHA256.hash(data: Data(token.utf8))))
        _ = try await call(e, token)
        try await e.revokeAgentToken(kid: kid)
        await denied("unauthorized") { _ = try await self.call(e, token) }
        let expiring = try await e.issueAgentToken(callerID: c.id, expiresAt: LocalEngine.agentNow + 60000)
        try await e.expireToken(XCTUnwrap(LocalEngine.tokenKid(expiring)))
        await denied("unauthorized") { _ = try await self.call(e, expiring) }
        _ = try await e.issueAgentToken(callerID: c.id)
        try await e.setAgentCallerEnabled(c.id, enabled: false)
        await denied("unauthorized") { _ = try await self.call(e, second) }
        let disabled = try await e.agentCallers()
        XCTAssertNotNil(disabled.first?.disabledAt)
        try await e.setAgentCallerEnabled(c.id, enabled: true)
        _ = try await call(e, second)
        await denied("invalid_request") { _ = try await e.issueAgentToken(callerID: c.id, expiresAt: 1) }
    }

    func testCodesAndReadIntersectionScopesAndGlobalCircuitBreaker() async throws {
        let (e, c, token) = try await fixture()
        try await e.setAgentCallerGrant(.init(callerID: c.id, account: "b@example.invalid", canCodes: true))
        let codes = try await call(e, token, "codes")
        XCTAssertEqual(codes.codes?.map(\.account), ["b@example.invalid"])
        let accounts = try await call(e, token)
        XCTAssertEqual(accounts.accounts?.map(\.account), ["b@example.invalid"])
        XCTAssertTrue(accounts.capabilities.contains("token_auth"))
        for method in ["list", "search", "get"] {
            await denied("permission_denied") { _ = try await self.call(e, token, method, account: "b@example.invalid") }
        }
        for account in ["a@example.invalid", "unknown@example.invalid"] {
            await denied("permission_denied") { _ = try await self.call(e, token, "codes", account: account) }
        }
        for method in ["list", "search", "get"] {
            await denied("permission_denied") { _ = try await self.call(e, token, method) }
        }
        try await e.setAgentCallerGrant(.init(callerID: c.id, account: "b@example.invalid", canRead: true))
        let read = try await call(e, token, "list")
        XCTAssertEqual(read.items?.map(\.account), ["b@example.invalid"])
        await denied("permission_denied") { _ = try await self.call(e, token, "codes") }
        let get = try await e.agentRead(.init(version: 2, id: "t", method: "get", params: .init(account: "b@example.invalid", messageID: "m"), token: token))
        XCTAssertEqual(get.text, "PRIVATE_BODY")
        let search = try await e.agentRead(.init(version: 2, id: "t", method: "search", params: .init(query: "PRIVATE", limit: 1), token: token))
        XCTAssertEqual(search.items?.map(\.account), ["b@example.invalid"])
        XCTAssertNil(search.nextOffset)
        try await e.setAgentCallerGrant(.init(callerID: c.id, account: "b@example.invalid", canRead: true, canCodes: true, canDraft: true, canOrganize: true))
        try await e.setAgentPermissions(account: "b@example.invalid", permissions: .init(read: false, draft: true, organize: true))
        for method in ["list", "codes", "accounts"] {
            await denied("permission_denied") { _ = try await self.call(e, token, method, account: "b@example.invalid") }
        }
        let hidden = try await call(e, token)
        XCTAssertEqual(hidden.accounts?.count, 0)
        await denied("method_not_found") { _ = try await self.call(e, token, "send") }
        XCTAssertFalse(AgentPermissions.canSend)
    }

    func testZeroFallbackAndAuditRedaction() async throws {
        let (e, _, token) = try await fixture()
        _ = try await call(e, token, version: 1)
        for raw in ["null", "123", "{}", "\"bad-secret\""] {
            let bytes = Data("{\"version\":1,\"id\":\"t\",\"method\":\"accounts\",\"token\":\(raw)}".utf8)
            let request = try JSONDecoder().decode(AgentProtocol.Request.self, from: bytes)
            XCTAssertTrue(request.tokenPresent)
            await denied("unauthorized") { _ = try await e.agentRead(request) }
        }
        await denied("unauthorized") { _ = try await self.call(e, nil) }
        let unknown = "pigi_v1_AAAAAAAAAAA." + String(repeating: "s", count: 43)
        await denied("unauthorized") { _ = try await self.call(e, unknown) }
        let badSecret = String(token.dropLast()) + (token.last == "A" ? "B" : "A")
        await denied("unauthorized") { _ = try await self.call(e, badSecret) }
        let legacy = AgentProtocol.Request(id: "t", method: "accounts")
        _ = try await e.agentRead(legacy)
        await denied("unauthorized") { _ = try await e.agentRead(legacy, requireTokenForLocalSocket: true) }
        await denied("unauthorized") { _ = try await e.agentRead(legacy, transport: .tailscaleHTTP) }
        let actions = try await e.agentActions()
        XCTAssertTrue(actions.contains { $0.callerID == "local-uid-legacy" && $0.reasonCode == "ok" })
        XCTAssertTrue(actions.contains { $0.reasonCode == "legacy_v1_disabled" })
        XCTAssertTrue(actions.contains { $0.tokenKid == LocalEngine.tokenKid(token) && $0.reasonCode == "unauthorized" })
        let text = try await e.tokenSQL("SELECT * FROM agent_actions").flatMap { $0.values.compactMap(\.text) }.joined(separator: "|")
        for secret in [token, unknown, badSecret, "bad-secret", "AAAAAAAAAAA", "PRIVATE_BODY", "PRIVATE_SUBJECT", "123456", "@example.invalid"] {
            XCTAssertFalse(text.contains(secret), "audit leaked synthetic sensitive input")
        }
        let hashes = actions.filter { $0.tool == "accounts" }.map(\.argsHash)
        // Most calls have identical nil-account Params; tokens never affect args_hash.
        XCTAssertLessThanOrEqual(Set(hashes).count, 2)
    }

    func testCallerIsolationAndPersistenceAcrossEngineInstances() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("mail.db").path
        let first = LocalEngine()
        try await first.seedTokenFixtures(path: path)
        let a = try await first.createAgentCaller(displayName: "A")
        let b = try await first.createAgentCaller(displayName: "B")
        let tokenA = try await first.issueAgentToken(callerID: a.id)
        let tokenB = try await first.issueAgentToken(callerID: b.id)
        try await first.setAgentCallerGrant(.init(callerID: a.id, account: "a@example.invalid", canRead: true))
        try await first.setAgentCallerGrant(.init(callerID: b.id, account: "b@example.invalid", canRead: true))
        let second = LocalEngine()
        try await second.reopenTokenFixtures(path: path)
        let resultA = try await call(second, tokenA, "list")
        let resultB = try await call(second, tokenB, "list")
        XCTAssertEqual(resultA.items?.map(\.account), ["a@example.invalid"])
        XCTAssertEqual(resultB.items?.map(\.account), ["b@example.invalid"])
        await denied("permission_denied") { _ = try await self.call(second, tokenA, "list", account: "b@example.invalid") }
        try await first.revokeAgentToken(kid: XCTUnwrap(LocalEngine.tokenKid(tokenA)))
        await denied("unauthorized") { _ = try await self.call(second, tokenA) }
        try await first.setAgentCallerGrant(.init(callerID: b.id, account: "b@example.invalid"))
        await denied("permission_denied") { _ = try await self.call(second, tokenB, "list") }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertNil(bytes.range(of: Data(tokenA.utf8)))
        XCTAssertNil(bytes.range(of: Data(tokenB.utf8)))
    }

    func testFailClosedAuditBeforeAndAfterAuthentication() async throws {
        for finish in [false, true] {
            let (e, _, token) = try await fixture()
            try await e.breakTokenAudit(finish: finish)
            await denied("audit_unavailable") { _ = try await self.call(e, token) }
            await denied("audit_unavailable") { _ = try await self.call(e, "bad") }
        }
    }

    func testDeleteAccountClearsGrantsAndMigrationFromV1() async throws {
        let (e, c, _) = try await fixture()
        try await e.setAgentCallerGrant(.init(callerID: c.id, account: "a@example.invalid", canRead: true))
        try await e.deleteAccount("a@example.invalid")
        let grants = try await e.agentCallerGrants(callerID: c.id)
        XCTAssertEqual(grants.count, 0)
        let s = try Store(path: ":memory:")
        try s.run("CREATE TABLE agent_actions(ts INTEGER NOT NULL,tool TEXT NOT NULL,account TEXT,target TEXT,args_hash TEXT NOT NULL,result TEXT NOT NULL)")
        try s.run("INSERT INTO agent_actions VALUES(1,'list',NULL,NULL,'hash','allowed')")
        try s.run("PRAGMA user_version=1")
        try LocalEngine.prepareDatabase(s)
        try LocalEngine.prepareDatabase(s)
        XCTAssertEqual(try s.query("PRAGMA user_version").first?["user_version"]?.int, 2)
        XCTAssertEqual(try s.query("SELECT * FROM agent_actions").first?["transport"]?.text, "unix")
        XCTAssertEqual(try s.query("SELECT * FROM agent_actions").first?["result"]?.text, "allowed")
    }
}

extension AgentTokenTests {
    private static func exchange(port: UInt16? = nil, ipv6: Bool = false, unix: String? = nil, data: Data, fragmented: Bool = false) throws -> Data {
        let fd = socket(unix != nil ? AF_UNIX : ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 8, tv_usec: 0), one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        let rc: Int32
        if let unix {
            var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
            a.sun_len = UInt8(MemoryLayout.size(ofValue: a))
            withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: Array(unix.utf8) + [0]) }
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        } else if ipv6 {
            var a = sockaddr_in6(); a.sin6_family = sa_family_t(AF_INET6); a.sin6_port = port!.bigEndian; a.sin6_addr = in6addr_loopback
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        } else {
            var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = port!.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        guard rc == 0 else { throw POSIXError(.ECONNREFUSED) }
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: sent), fragmented ? 1 : raw.count - sent)
                guard n > 0 else { throw POSIXError(.EIO) }
                sent += n
            }
        }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { return result }
            guard n > 0 else { throw POSIXError(.EIO) }
            result.append(contentsOf: buffer[..<n])
        }
    }
    private static func http(_ port: UInt16, token: String? = nil, body: String = "{\"version\":2,\"id\":\"t\",\"method\":\"accounts\"}", extra: String = "", ipv6: Bool = false, fragmented: Bool = false) throws -> (Int, AgentProtocol.Response) {
        let auth = token.map { "Authorization: Bearer \($0)\r\n" } ?? ""
        let bytes = Data("POST /v1/rpc HTTP/1.1\r\nHost: localhost\r\n\(auth)\(extra)Content-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
        return try parseHTTP(exchange(port: port, ipv6: ipv6, data: bytes, fragmented: fragmented))
    }
    private static func parseHTTP(_ data: Data) throws -> (Int, AgentProtocol.Response) {
        let range = try XCTUnwrap(data.range(of: Data("\r\n\r\n".utf8)))
        let header = String(decoding: data[..<range.lowerBound], as: UTF8.self)
        let status = try XCTUnwrap(Int(header.split(separator: " ")[1]))
        return (status, try JSONDecoder().decode(AgentProtocol.Response.self, from: data[range.upperBound...]))
    }

    func testRealUnixSocketV2AndLegacyGate() async throws {
        let (e, _, token) = try await fixture()
        let dir = URL(fileURLWithPath: "/tmp/pigi-v2-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: dir) }
        for required in [false, true] {
            let url = dir.appendingPathComponent("agent.sock")
            let server = AgentSocketServer(engine: e, url: url, requireTokenForLocalSocket: required)
            try server.start()
            defer { server.stop() }
            func rpc(_ version: Int, _ token: Any? = nil) throws -> AgentProtocol.Response {
                var object: [String: Any] = ["version": version, "id": "t", "method": "accounts"]
                if let token { object["token"] = token }
                var bytes = try JSONSerialization.data(withJSONObject: object); bytes.append(10)
                return try JSONDecoder().decode(AgentProtocol.Response.self, from: Self.exchange(unix: url.path, data: bytes, fragmented: true))
            }
            XCTAssertEqual(try rpc(2, token).version, 2)
            XCTAssertNil(try rpc(2, token).error)
            XCTAssertNil(try rpc(1, token).error)
            XCTAssertEqual(try rpc(2).error?.code, "unauthorized")
            XCTAssertEqual(try rpc(1, NSNull()).error?.code, "unauthorized")
            XCTAssertEqual(try rpc(1, "invalid").error?.code, "unauthorized")
            XCTAssertEqual(try rpc(1).error?.code, required ? "unauthorized" : nil)
            server.stop()
        }
    }

    func testLoopbackHTTPDefaultDisabledAndBindingRestriction() async throws {
        let (e, _, _) = try await fixture()
        let disabled = AgentHTTPServer(engine: e)
        try disabled.start(); XCTAssertNil(disabled.boundPort); disabled.stop()
        for host in ["0.0.0.0", "::", "192.0.2.1", "localhost", "127.0.0.2"] {
            XCTAssertThrowsError(try AgentHTTPServer(engine: e, configuration: .init(enabled: true, host: host)).start())
        }
    }

    func testHTTPBearerOnlyIPv4IPv6RevocationAndRateLimit() async throws {
        let (e, c, token) = try await fixture()
        try await e.setAgentCallerGrant(.init(callerID: c.id, account: "a@example.invalid", canCodes: true))
        for host in ["127.0.0.1", "::1"] {
            let server = AgentHTTPServer(engine: e, configuration: .init(enabled: true, host: host))
            try server.start(); defer { server.stop() }
            let port = try XCTUnwrap(server.boundPort), ipv6 = host == "::1"
            let success = try Self.http(port, token: token, ipv6: ipv6, fragmented: true)
            XCTAssertEqual(success.0, 200)
            XCTAssertEqual(success.1.result?.accounts?.map(\.account), ["a@example.invalid"])
            let body = "{\"version\":1,\"id\":\"t\",\"method\":\"accounts\",\"token\":\"\(token)\"}"
            let missing = try Self.http(port, body: body, extra: "Tailscale-User-Login: owner\r\n", ipv6: ipv6)
            XCTAssertEqual(missing.0, 401)
            XCTAssertEqual(missing.1.error?.code, "unauthorized")
            let deniedBody = "{\"version\":2,\"id\":\"t\",\"method\":\"list\",\"params\":{\"account\":\"a@example.invalid\"}}"
            XCTAssertEqual(try Self.http(port, token: token, body: deniedBody, ipv6: ipv6).0, 403)
            // Nine more failures reach the per-source threshold of ten.
            for _ in 0..<9 { XCTAssertEqual(try Self.http(port, token: "invalid", ipv6: ipv6).0, 401) }
            XCTAssertEqual(try Self.http(port, token: token, ipv6: ipv6).0, 429)
            server.stop()
        }
        let server = AgentHTTPServer(engine: e, configuration: .init(enabled: true))
        try server.start(); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        try await e.revokeAgentToken(kid: XCTUnwrap(LocalEngine.tokenKid(token)))
        XCTAssertEqual(try Self.http(port, token: token).0, 401)
        let actions = try await e.agentActions()
        XCTAssertTrue(actions.contains { $0.transport == "tailscale_http" && $0.reasonCode == "rate_limited" })
        XCTAssertTrue(actions.contains { $0.transport == "tailscale_http" && $0.reasonCode == "unauthorized" && $0.tokenKid == LocalEngine.tokenKid(token) })
    }

    func testHTTPFramingFailuresAreAudited() async throws {
        let (e, _, token) = try await fixture()
        let server = AgentHTTPServer(engine: e, configuration: .init(enabled: true))
        try server.start(); defer { server.stop() }
        let port = try XCTUnwrap(server.boundPort)
        for request in [
            "GET /v1/rpc HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}",
            "POST /other HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}",
            "POST /v1/rpc HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}",
            "POST /v1/rpc HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\n{}",
            "POST /v1/rpc HTTP/1.1\r\nContent-Length: 65537\r\n\r\n"
        ] {
            let response = try Self.parseHTTP(Self.exchange(port: port, data: Data(request.utf8)))
            XCTAssertEqual(response.0, 400)
            XCTAssertNotNil(response.1.error)
        }
        let timeout = try Self.parseHTTP(Self.exchange(port: port, data: Data("POST /v1/rpc HTTP/1.1\r\n".utf8)))
        XCTAssertEqual(timeout.1.error?.code, "timeout")
        try await e.breakTokenAudit(finish: false)
        XCTAssertEqual(try Self.http(port, token: token).1.error?.code, "audit_unavailable")
    }
}
