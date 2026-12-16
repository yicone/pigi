import Foundation
import Darwin

/// Optional loopback-only RPC endpoint for a separately configured HTTPS reverse proxy.
/// No proxy identity headers are consumed. Each connection handles one bounded request.
public final class AgentHTTPServer: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var enabled: Bool
        public var host: String
        public var port: UInt16
        public init(enabled: Bool = false, host: String = "127.0.0.1", port: UInt16 = 0) {
            self.enabled = enabled; self.host = host; self.port = port
        }
    }
    public enum StartupError: Error { case nonLoopback, systemCall }
    private let engine: LocalEngine
    private let configuration: Configuration
    private let lock = NSLock(), lifecycle = NSLock()
    private let listenerDone = DispatchGroup(), workers = DispatchGroup()
    private let slots = DispatchSemaphore(value: 8)
    private var listener: Int32 = -1
    private var stopping = false
    private var clients: Set<Int32> = []
    private var port: UInt16?
    // Fixed time window, bounded cardinality. Never retain the secret or arbitrary headers.
    private var failures: [String: (start: TimeInterval, count: Int)] = [:]
    public var boundPort: UInt16? { lock.lock(); defer { lock.unlock() }; return port }

    public init(engine: LocalEngine = .shared, configuration: Configuration = .init()) {
        self.engine = engine; self.configuration = configuration
    }

    public func start() throws {
        lifecycle.lock(); defer { lifecycle.unlock() }
        guard ["127.0.0.1", "::1"].contains(configuration.host) else { throw StartupError.nonLoopback }
        guard configuration.enabled else { return }
        lock.lock(); defer { lock.unlock() }
        guard listener < 0 else { return }
        let ipv6 = configuration.host == "::1"
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartupError.systemCall }
        var ready = false
        defer { if !ready { close(fd) } }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var rc: Int32
        if ipv6 {
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout.size(ofValue: a)); a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = configuration.port.bigEndian; a.sin6_addr = in6addr_loopback
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        } else {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout.size(ofValue: a)); a.sin_family = sa_family_t(AF_INET)
            a.sin_port = configuration.port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        guard rc == 0, listen(fd, 8) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw StartupError.systemCall }
        var address = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        guard withUnsafeMutablePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }) == 0 else { throw StartupError.systemCall }
        port = withUnsafePointer(to: &address) { p in
            ipv6 ? p.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
                 : p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
        }
        listener = fd; stopping = false; ready = true
        listenerDone.enter()
        DispatchQueue.global(qos: .utility).async { [self] in
            acceptLoop(fd); close(fd); listenerDone.leave()
        }
    }

    public func stop() {
        lifecycle.lock(); defer { lifecycle.unlock() }
        lock.lock()
        guard listener >= 0 else { lock.unlock(); return }
        stopping = true
        for fd in clients { shutdown(fd, SHUT_RDWR) }
        lock.unlock()
        listenerDone.wait(); workers.wait()
        lock.lock(); listener = -1; port = nil; lock.unlock()
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            lock.lock(); let done = stopping; lock.unlock()
            if done { return }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 100) > 0 else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            guard slots.wait(timeout: .now()) == .success else { close(client); continue }
            lock.lock()
            if stopping { lock.unlock(); close(client); slots.signal(); return }
            clients.insert(client); workers.enter(); lock.unlock()
            let source = peerSource(client)
            DispatchQueue.global(qos: .utility).async { [self] in
                serve(client, source: source)
                lock.lock(); clients.remove(client); close(client); lock.unlock()
                slots.signal(); workers.leave()
            }
        }
    }

    private func peerSource(_ fd: Int32) -> String {
        var address = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let result = withUnsafeMutablePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard getpeername(fd, $0, &length) == 0 else { return Int32(-1) }
                return getnameinfo($0, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        return result == 0 ? String(cString: host) : "unknown"
    }

    private func limited(_ keys: [String], record: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        failures = failures.filter { now - $0.value.start < 60 }
        let limited = keys.contains { (failures[$0]?.count ?? 0) >= 10 }
        if record {
            for key in keys {
                if let value = failures[key] { failures[key] = (value.start, value.count + 1) }
                else if failures.count < 1024 { failures[key] = (now, 1) }
            }
        }
        return limited
    }

    private final class Completion: @unchecked Sendable {
        var result: Result<AgentProtocol.Result, AgentProtocol.Failure>?
        var audited = false
    }

    private func serve(_ fd: Int32, source: String) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        var id: String?, dispatched = false
        var result: AgentProtocol.Result?, failure: AgentProtocol.Failure?
        do {
            // Peer source is always the actual TCP loopback peer, never a forwarded header.
            let (body, bearer) = try readRequest(fd, deadline: deadline)
            let decoded: AgentProtocol.Request
            do { decoded = try JSONDecoder().decode(AgentProtocol.Request.self, from: body) }
            catch { throw AgentProtocol.Failure.make("invalid_request") }
            if decoded.id.utf8.count <= 128 { id = decoded.id }
            var keys = ["source:" + source]
            if let kid = LocalEngine.tokenKid(bearer) { keys.append("kid:" + kid) }
            if limited(keys) { throw AgentProtocol.Failure.make("rate_limited") }
            let request = AgentProtocol.Request(version: decoded.version, id: decoded.id, method: decoded.method, params: decoded.params, token: bearer)
            let box = Completion(), completion = DispatchSemaphore(value: 0)
            dispatched = true
            Task { [engine] in
                do { box.result = .success(try await engine.agentRead(request, transport: .tailscaleHTTP)) }
                catch { box.result = .failure((error as? AgentProtocol.Failure) ?? .make("internal_error")) }
                completion.signal()
            }
            guard completion.wait(timeout: DispatchTime(uptimeNanoseconds: deadline)) == .success else { throw AgentProtocol.Failure.make("timeout") }
            switch box.result! {
            case .success(let value): result = value
            case .failure(let error):
                if error.code == "unauthorized" { _ = limited(keys, record: true) }
                throw error
            }
        } catch {
            failure = (error as? AgentProtocol.Failure) ?? .make("internal_error")
            if !dispatched {
                let box = Completion(), completion = DispatchSemaphore(value: 0), code = failure!.code
                Task { [engine] in
                    do { try await engine.auditAgentTransportFailure(code, transport: .tailscaleHTTP); box.audited = true } catch {}
                    completion.signal()
                }
                if completion.wait(timeout: .now() + 1) != .success || !box.audited { failure = .make("audit_unavailable") }
            }
        }
        let response = AgentProtocol.Response(version: 2, id: id, result: result, error: failure)
        guard let json = try? JSONEncoder().encode(response) else { return }
        let status = failure.map { $0.code == "unauthorized" ? 401 : $0.code == "permission_denied" ? 403 : $0.code == "rate_limited" ? 429 : 400 } ?? 200
        var bytes = Data("HTTP/1.1 \(status) RPC\r\nContent-Type: application/json\r\nContent-Length: \(json.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n".utf8)
        bytes.append(json)
        let writeDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        bytes.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count && wait(fd, event: Int16(POLLOUT), deadline: writeDeadline) {
                let n = write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n > 0 { sent += n } else if errno != EINTR && errno != EAGAIN { break }
            }
        }
    }

    private func wait(_ fd: Int32, event: Int16, deadline: UInt64) -> Bool {
        while DispatchTime.now().uptimeNanoseconds < deadline {
            var p = pollfd(fd: fd, events: event, revents: 0)
            if poll(&p, 1, 100) > 0 { return p.revents & event != 0 }
        }
        return false
    }

    private func readRequest(_ fd: Int32, deadline: UInt64) throws -> (Data, String?) {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        let delimiter = Data("\r\n\r\n".utf8)
        var headerEnd: Int?, size: Int?, bearer: String?
        while true {
            if let end = headerEnd, let size, data.count >= end + size {
                guard data.count == end + size else { throw AgentProtocol.Failure.make("invalid_request") }
                return (data.subdata(in: end..<(end + size)), bearer)
            }
            guard wait(fd, event: Int16(POLLIN), deadline: deadline) else { throw AgentProtocol.Failure.make("timeout") }
            let n = read(fd, &buffer, buffer.count)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { throw AgentProtocol.Failure.make("invalid_request") }
            data.append(contentsOf: buffer[..<n])
            guard data.count <= AgentProtocol.maxRequestBytes + 8192 else { throw AgentProtocol.Failure.make("too_large") }
            if headerEnd == nil {
                guard let range = data.range(of: delimiter) else {
                    if data.count > 8192 { throw AgentProtocol.Failure.make("too_large") }
                    continue
                }
                guard range.upperBound <= 8192, let headers = String(data: data[..<range.lowerBound], encoding: .utf8) else { throw AgentProtocol.Failure.make("invalid_request") }
                let lines = headers.components(separatedBy: "\r\n")
                guard lines.first == "POST /v1/rpc HTTP/1.1" else { throw AgentProtocol.Failure.make("invalid_request") }
                var fields: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard !line.hasPrefix(" "), !line.hasPrefix("\t"), let colon = line.firstIndex(of: ":") else { throw AgentProtocol.Failure.make("invalid_request") }
                    let name = line[..<colon].lowercased(), value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    guard fields[name] == nil else { throw AgentProtocol.Failure.make("invalid_request") }
                    fields[name] = value
                }
                guard fields["transfer-encoding"] == nil, let length = fields["content-length"],
                      !length.isEmpty, length.allSatisfy({ $0.isASCII && $0.isNumber }), let count = Int(length), count > 0 else { throw AgentProtocol.Failure.make("invalid_request") }
                guard count <= AgentProtocol.maxRequestBytes else { throw AgentProtocol.Failure.make("too_large") }
                if let auth = fields["authorization"], auth.lowercased().hasPrefix("bearer ") { bearer = String(auth.dropFirst(7)) }
                size = count; headerEnd = range.upperBound
            }
        }
    }
}
