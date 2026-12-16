import XCTest
import Darwin
@testable import PigiCore

final class AgentServiceSettingsTests: SyntheticPreferencesTestCase {
    @MainActor
    func testDefaultsValidationPersistenceAndStartup() throws {
        let defaults = makeDefaults(prefix: "agent-settings")
        let root = URL(fileURLWithPath: "/tmp/pigi-settings-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = LocalEngine()
        let service = AgentServiceSettings(defaults: defaults, engine: engine, socketURL: root.appendingPathComponent("agent.sock"))
        XCTAssertFalse(service.configuration.httpEnabled)
        XCTAssertFalse(service.configuration.requireLocalToken)
        XCTAssertFalse(service.running)
        var config = service.configuration
        for invalid in [0, -1, 65536, Int.max] {
            config.httpPort = invalid
            XCTAssertThrowsError(try service.update(config))
            XCTAssertEqual(service.configuration.httpPort, 8765)
        }
        config.httpPort = 8766; config.requireLocalToken = true
        try service.update(config)
        let reopened = AgentServiceSettings(defaults: defaults, engine: engine, socketURL: root.appendingPathComponent("agent.sock"))
        XCTAssertEqual(reopened.configuration, config)
        try reopened.start()
        defer { reopened.stop() }
        XCTAssertTrue(reopened.running)
        XCTAssertNil(reopened.boundHTTPPort)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("agent.sock").path))
        reopened.stop()
        XCTAssertFalse(reopened.running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("agent.sock").path))
    }

    @MainActor
    func testLiveHTTPAndFailedRebindRollback() throws {
        let defaults = makeDefaults(prefix: "agent-settings")
        let root = URL(fileURLWithPath: "/tmp/pigi-settings-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = LocalEngine()
        let occupied = AgentHTTPServer(engine: engine, configuration: .init(enabled: true))
        try occupied.start(); defer { occupied.stop() }
        let port = try XCTUnwrap(occupied.boundPort)
        let service = AgentServiceSettings(defaults: defaults, engine: engine, socketURL: root.appendingPathComponent("agent.sock"))
        try service.start(); defer { service.stop() }
        let original = service.configuration
        var config = original; config.httpEnabled = true; config.httpPort = Int(port); config.requireLocalToken = true
        XCTAssertThrowsError(try service.update(config))
        XCTAssertEqual(service.configuration, original)
        XCTAssertTrue(service.running)
        XCTAssertTrue(service.failed)
        XCTAssertNil(service.boundHTTPPort)
        let unchanged = AgentServiceSettings(defaults: defaults, engine: engine)
        XCTAssertEqual(unchanged.configuration, original)
        occupied.stop()
        try service.update(config)
        XCTAssertEqual(service.boundHTTPPort, port)
        XCTAssertFalse(service.failed)
        config.httpEnabled = false
        try service.update(config)
        XCTAssertNil(service.boundHTTPPort)
        service.stop()
        config.httpEnabled = true
        try service.update(config)
        try service.start()
        XCTAssertEqual(service.boundHTTPPort, port)
    }

    @MainActor
    func testSettingsRecoverFailedStartupWithoutRelaunch() throws {
        let defaults = makeDefaults(prefix: "agent-settings")
        let root = URL(fileURLWithPath: "/tmp/pigi-settings-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = LocalEngine()
        let occupied = AgentHTTPServer(engine: engine, configuration: .init(enabled: true))
        try occupied.start(); defer { occupied.stop() }
        let service = AgentServiceSettings(defaults: defaults, engine: engine, socketURL: root.appendingPathComponent("agent.sock"))
        var config = service.configuration
        config.httpEnabled = true; config.httpPort = Int(try XCTUnwrap(occupied.boundPort))
        try service.update(config)
        XCTAssertThrowsError(try service.start())
        XCTAssertFalse(service.running)
        config.httpEnabled = false
        try service.update(config)
        defer { service.stop() }
        XCTAssertTrue(service.running)
        XCTAssertFalse(service.failed)
        XCTAssertNil(service.boundHTTPPort)
    }

    @MainActor
    func testGateChangeAppliesToRealUnixRequests() async throws {
        let engine = LocalEngine()
        try await engine.settingsTestSeed()
        let root = URL(fileURLWithPath: "/tmp/pigi-settings-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("agent.sock")
        let service = AgentServiceSettings(defaults: makeDefaults(prefix: "gate"), engine: engine, socketURL: url)
        try service.start(); defer { service.stop() }
        XCTAssertNil(try Self.legacyRequest(url).error)
        var config = service.configuration; config.requireLocalToken = true
        try service.update(config)
        XCTAssertEqual(try Self.legacyRequest(url).error?.code, "unauthorized")
        config.requireLocalToken = false; try service.update(config)
        XCTAssertNil(try Self.legacyRequest(url).error)
    }

    func testAuditFilteringBeforePaginationAndTokenMetadata() async throws {
        let engine = LocalEngine()
        try await engine.settingsTestSeed()
        let caller = try await engine.createAgentCaller(displayName: "Synthetic UI")
        let token = try await engine.issueAgentToken(callerID: caller.id)
        let request = AgentProtocol.Request(version: 2, id: "fixture", method: "accounts", token: token)
        for _ in 0..<105 { _ = try await engine.agentRead(.init(id: "legacy", method: "accounts")) }
        _ = try await engine.agentRead(request)
        try await engine.setAgentCallerEnabled(caller.id, enabled: false)
        do { _ = try await engine.agentRead(request); XCTFail("disabled caller") } catch {}
        let allowed = try await engine.agentActions(limit: 1, callerID: caller.id, result: "allowed")
        XCTAssertEqual(allowed.count, 1)
        XCTAssertEqual(allowed.first?.callerID, caller.id)
        XCTAssertEqual(allowed.first?.reasonCode, "ok")
        let denied = try await engine.agentActions(callerID: caller.id, result: "unauthorized")
        XCTAssertEqual(denied.count, 1)
        let noSecond = try await engine.agentActions(offset: 1, callerID: caller.id, result: "allowed")
        XCTAssertTrue(noSecond.isEmpty)
        let injection = try await engine.agentActions(callerID: "' OR 1=1 --")
        XCTAssertTrue(injection.isEmpty)
        let metadata = try await engine.agentTokens(callerID: caller.id)
        let active = try XCTUnwrap(metadata.first)
        XCTAssertTrue(active.isActive())
        XCTAssertEqual(active.id, LocalEngine.tokenKid(token))
        try await engine.revokeAgentToken(kid: active.id)
        let revoked = try await engine.agentTokens(callerID: caller.id)
        XCTAssertFalse(try XCTUnwrap(revoked.first).isActive())
        let expiring = try await engine.issueAgentToken(callerID: caller.id, expiresAt: LocalEngine.agentNow + 10000)
        let list = try await engine.agentTokens(callerID: caller.id)
        let expires = try XCTUnwrap(list.first { $0.id == LocalEngine.tokenKid(expiring) })
        XCTAssertFalse(expires.isActive(at: Date().addingTimeInterval(20)))
    }

    private static func legacyRequest(_ url: URL) throws -> AgentProtocol.Response {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(url.path.utf8) + [0]) }
        let rc = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard rc == 0 else { throw POSIXError(.ECONNREFUSED) }
        let data = Data("{\"version\":1,\"id\":\"fixture\",\"method\":\"accounts\"}\n".utf8)
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &buffer, buffer.count)
        guard n > 0 else { throw POSIXError(.EIO) }
        return try JSONDecoder().decode(AgentProtocol.Response.self, from: Data(buffer[..<n]))
    }
}

private extension LocalEngine {
    func settingsTestSeed() throws {
        let s = try Store(path: ":memory:")
        try Self.prepareDatabase(s)
        store = s
    }
}
