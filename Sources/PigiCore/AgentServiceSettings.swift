import Combine
import Foundation

/// App-owned lifecycle. One persisted value prevents partially saved listener settings.
@MainActor
public final class AgentServiceSettings: ObservableObject {
    public struct Configuration: Codable, Equatable, Sendable {
        public var requireLocalToken = false
        public var httpEnabled = false
        public var httpPort = 8765
        public init() {}
    }
    public static let shared = AgentServiceSettings()
    @Published public private(set) var configuration: Configuration
    @Published public private(set) var running = false
    @Published public private(set) var failed = false
    private let defaults: UserDefaults
    private let engine: LocalEngine
    private let socketURL: URL
    private var activated = false
    private var socket: AgentSocketServer?
    private var http: AgentHTTPServer?
    private static let key = "agentServiceConfiguration.v1"
    public var boundHTTPPort: UInt16? { http?.boundPort }

    public init(defaults: UserDefaults = CorePreferences.defaults, engine: LocalEngine = .shared,
                socketURL: URL = AgentSocketServer.defaultURL) {
        self.defaults = defaults; self.engine = engine; self.socketURL = socketURL
        configuration = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Configuration.self, from: $0) } ?? .init()
    }

    public func start() throws {
        activated = true
        guard !running else { return }
        do {
            try launch(configuration)
            running = true; failed = false
        } catch { failed = true; throw error }
    }

    public func stop() {
        socket?.stop(); http?.stop()
        socket = nil; http = nil; running = false; activated = false
    }

    private func launch(_ value: Configuration) throws {
        guard (1...65535).contains(value.httpPort) else { throw AgentHTTPServer.StartupError.systemCall }
        let nextSocket = AgentSocketServer(engine: engine, url: socketURL, requireTokenForLocalSocket: value.requireLocalToken)
        let nextHTTP = AgentHTTPServer(engine: engine, configuration: .init(enabled: value.httpEnabled, host: "127.0.0.1", port: UInt16(value.httpPort)))
        do {
            try nextSocket.start(); try nextHTTP.start()
            socket = nextSocket; http = nextHTTP
        } catch { nextSocket.stop(); nextHTTP.stop(); throw error }
    }

    /// If binding fails, retain preferences and restore the previous listeners.
    public func update(_ value: Configuration) throws {
        guard (1...65535).contains(value.httpPort) else { throw AgentHTTPServer.StartupError.systemCall }
        let data = try JSONEncoder().encode(value)
        let previous = configuration, wasActivated = activated
        if wasActivated {
            stop()
            activated = true
            do { try launch(value); running = true }
            catch {
                do { try launch(previous); running = true } catch { running = false }
                failed = true
                throw AgentHTTPServer.StartupError.systemCall
            }
        }
        defaults.set(data, forKey: Self.key)
        configuration = value; failed = false
    }
}

extension AgentToken {
    public func isActive(at date: Date = Date()) -> Bool {
        revokedAt == nil && (expiresAt.map { $0 > Int(date.timeIntervalSince1970 * 1000) } ?? true)
    }
}
