import AppKit
import Darwin
import SwiftUI

// The production keychain implementation is NOT linked into this executable.
// Any accidental call is a test failure, never a real read/write or fake success.
enum Keychain {
    static func warm() throws { fatalError("Fixture attempted keychain access") }
    static func get(_ key: String) throws -> String? { fatalError("Fixture attempted keychain access") }
    static func set(_ key: String, _ value: String) -> Bool { fatalError("Fixture attempted keychain access") }
    static func translationAPIKey() throws -> String? { fatalError("Fixture attempted keychain access") }
    static func setTranslationAPIKey(_ value: String) -> Bool { fatalError("Fixture attempted keychain access") }
}

private enum FixtureError: Error { case failed(String) }
private func require(_ condition: Bool, _ description: String) throws {
    guard condition else { throw FixtureError.failed(description) }
}

private extension LocalEngine {
    func openSettingsFixture(_ path: String) throws {
        let fixture = try Store(path: path)
        try Self.prepareDatabase(fixture)
        store = fixture
    }

    func settingsFixtureScenario(_ name: String) throws {
        let s = try db()
        if name == "recover" {
            try s.run("DROP TRIGGER IF EXISTS fixture_save_failure")
            if try s.query("SELECT name FROM sqlite_master WHERE name='fixture_hidden_audit'").count == 1 {
                try s.run("ALTER TABLE fixture_hidden_audit RENAME TO agent_actions")
            }
        } else if name == "saveFailure" {
            try s.run("CREATE TRIGGER IF NOT EXISTS fixture_save_failure BEFORE INSERT ON agent_permissions BEGIN SELECT RAISE(ABORT,'synthetic failure'); END")
        } else if name == "loadFailure" {
            try s.run("ALTER TABLE agent_actions RENAME TO fixture_hidden_audit")
        } else if name == "seed" || name == "empty" {
            try settingsFixtureScenario("recover")
            for table in ["accounts", "agent_permissions", "agent_actions"] { try s.run("DELETE FROM \(table)") }
            if name == "seed" {
                try s.run("INSERT INTO accounts(email,kind) VALUES('fixture@example.invalid','imap')")
                for _ in 0..<205 { _ = try agentRead(.init(id: "synthetic", method: "list")) }
            }
        } else if name == "append" {
            _ = try agentRead(.init(id: "synthetic", method: "list"))
        }
    }

    func seedMany(_ count: Int) throws {
        let s = try db()
        for index in 1..<count {
            try s.run("INSERT OR IGNORE INTO accounts(email,kind) VALUES('fixture-\(index)@example.invalid','imap')")
        }
    }

    func closeSettingsFixture() { store = nil }
}

@MainActor
private struct FixtureAXNode {
    let object: NSObject
    func value(_ name: String) -> AnyObject? {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue()
    }
    func boolean(_ name: String) -> Bool {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector), let implementation = object.method(for: selector) else { return false }
        typealias Method = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(implementation, to: Method.self)(object, selector)
    }
    var identifier: String? {
        (value("accessibilityIdentifier") as? String)
            ?? (object as? NSCell)?.controlView?.accessibilityIdentifier()
    }
    var children: [Any] { value("accessibilityChildren") as? [Any] ?? [] }
    func accessibilityValue() -> AnyObject? { value("accessibilityValue") }
    func isAccessibilityEnabled() -> Bool { boolean("isAccessibilityEnabled") }
    func accessibilityPerformPress() -> Bool {
        if let button = (object as? NSCell)?.controlView as? NSButton {
            button.performClick(nil)
            return true
        }
        return boolean("accessibilityPerformPress")
    }
}

@MainActor
private final class FixtureHost: NSObject, NSWindowDelegate {
    let path: String
    var engine = LocalEngine()
    let window: NSWindow
    let clipboard = NSPasteboard.withUniqueName()
    var host: NSHostingView<AgentSettingsPage>!
    var busy = false
    var fixtureFailure: String?

    init(path: String) {
        self.path = path
        window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 780, height: 656),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Pigi Agent Settings — SYNTHETIC ONLY"
        window.delegate = self
        window.isReleasedWhenClosed = false
    }

    func open() async throws {
        try await engine.openSettingsFixture(path)
        try await engine.settingsFixtureScenario("seed")
        rebuild()
        window.makeKeyAndOrderFront(nil)
    }

    func rebuild() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 780, height: 656))
        host = NSHostingView(rootView: AgentSettingsPage(engine: engine, service: AgentServiceSettings(defaults: UserDefaults(suiteName: "pigi.synthetic.settings.ui")!, engine: engine, socketURL: URL(fileURLWithPath: path + ".sock")), tokenClipboard: AgentTokenClipboard(pasteboard: clipboard)))
        host.frame = NSRect(x: 180, y: 0, width: 600, height: 600)
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        let toolbar = NSStackView()
        toolbar.orientation = .horizontal
        toolbar.spacing = 8
        toolbar.frame = NSRect(x: 12, y: 606, width: 756, height: 40)
        toolbar.autoresizingMask = [.width, .minYMargin]
        for (id, title) in [("seed", "合成数据"), ("empty", "空数据"), ("saveFailure", "保存失败"),
                            ("loadFailure", "加载失败"), ("recover", "恢复"), ("append", "追加审计"), ("reopen", "关闭重开")] {
            let button = NSButton(title: title, target: self, action: #selector(scenario(_:)))
            button.identifier = .init(id)
            button.setAccessibilityIdentifier("fixture." + id)
            toolbar.addArrangedSubview(button)
        }
        container.addSubview(toolbar)
        window.contentView = container
    }

    @objc func scenario(_ sender: NSButton) {
        guard !busy, let name = sender.identifier?.rawValue else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                if name == "reopen" {
                    // Destroy the old view AND engine/connection. Only the temporary file survives.
                    window.contentView = nil
                    host = nil
                    await engine.closeSettingsFixture()
                    engine = LocalEngine()
                    try await engine.openSettingsFixture(path)
                    rebuild()
                } else {
                    try await engine.settingsFixtureScenario(name)
                    if name == "seed" || name == "empty" { rebuild() }
                }
            } catch { fixtureFailure = "Synthetic scenario failed: \(name)" }
        }
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }

    // Enumerate only our own window's native accessibility objects. No system AX permission,
    // global input, another process, direct Binding invocation or backend "click" substitute.
    func element(_ id: String) -> FixtureAXNode? {
        func walk(_ object: Any, depth: Int) -> FixtureAXNode? {
            guard depth < 30, let object = object as? NSObject else { return nil }
            let node = FixtureAXNode(object: object)
            if node.identifier == id { return node }
            for child in node.children {
                if let found = walk(child, depth: depth + 1) { return found }
            }
            return nil
        }
        if let found = walk(window, depth: 0) { return found }
        for sheet in window.sheets + (window.childWindows ?? []) + NSApp.windows.filter({ $0 !== window && $0.isVisible }) {
            if let found = walk(sheet, depth: 0) { return found }
        }
        return nil
    }

    func wait(_ description: String, _ ready: () -> Bool) async throws {
        for _ in 0..<120 {
            host?.layoutSubtreeIfNeeded()
            if let failure = fixtureFailure { throw FixtureError.failed(failure) }
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        func dump(_ object: Any, _ depth: Int) {
            guard depth < 8, let object = object as? NSObject else { return }
            let node = FixtureAXNode(object: object)
            print("AX: \(depth) \(type(of: object)) id=\(node.identifier ?? "nil") value=\(node.identifier == "agent.token.once" ? "<redacted>" : String(describing: node.accessibilityValue()))")
            for child in node.children.prefix(15) { dump(child, depth + 1) }
        }
        dump(window, 0)
        throw FixtureError.failed("Timed out: " + description)
    }

    func press(_ id: String) async throws {
        try await wait(id) { element(id)?.isAccessibilityEnabled() == true && !busy }
        let node = element(id)!
        try require(node.isAccessibilityEnabled(), "Control disabled: " + id)
        try require(node.accessibilityPerformPress(), "Native control did not accept press: " + id)
        print("PRESS: \(id)")
        // Allow the native action and its asynchronous save/reload to enter the main run loop.
        try await Task.sleep(for: .milliseconds(100))
        try await wait("fixture action") { !busy }
    }

    func fill(_ id: String, _ value: String) async throws {
        try await wait(id) { element(id) != nil }
        let node = element(id)!
        // Use the native text field and its AppKit editing action, never a SwiftUI Binding.
        guard let field = (node.object as? NSTextField) ?? ((node.object as? NSCell)?.controlView as? NSTextField) else {
            throw FixtureError.failed("Native text entry unavailable: " + id)
        }
        window.makeFirstResponder(field)
        guard let editor = field.currentEditor() as? NSTextView else { throw FixtureError.failed("No native field editor: " + id) }
        editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        window.makeFirstResponder(nil)
        try await Task.sleep(for: .milliseconds(100))
    }

    func checked(_ capability: String) -> Bool? {
        (element("agent.\(capability).fixture@example.invalid")?.accessibilityValue() as? NSNumber)?.boolValue
    }

    func page(_ value: Int) -> Bool {
        (element("agent.page")?.accessibilityValue() as? String) == "第 \(value) 页"
    }

    func captureScenarios() async throws {
        for count in [18, 30] {
            try await engine.seedMany(count)
            rebuild()
            for mode in ["light", "dark"] {
                window.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
                for tab in ["overview", "mailboxes", "callers", "audit"] {
                    try await press("agent.tab." + tab)
                    try await Task.sleep(for: .milliseconds(200))
                    host.layoutSubtreeIfNeeded()
                    try require(host.bounds.height == 600, "Page grew outside fixed viewport")
                    if count == 18 {
                        let capture = Process()
                        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        capture.arguments = ["-x", "-o", "-l\(window.windowNumber)", "/tmp/acm1190-\(mode)-\(tab).png"]
                        try capture.run()
                        capture.waitUntilExit()
                        try require(capture.terminationStatus == 0, "Synthetic window capture failed")
                    }
                }
            }
        }
        print("PASS: 18/30 synthetic mailbox viewports and light/dark captures")
    }

    func test() async throws {
        // Only the OS pasteboard resource is isolated; copy/expiry/cleanup are production code.
        let policy = AgentTokenClipboard(pasteboard: clipboard)
        policy.copy("synthetic-secret")
        try require(clipboard.types?.contains(.init("org.nspasteboard.ConcealedType")) == true, "Missing concealed marker")
        clipboard.clearContents(); clipboard.setString("newer-user-value", forType: .string)
        policy.clear()
        try require(clipboard.string(forType: .string) == "newer-user-value", "Cleanup erased newer clipboard")
        clipboard.clearContents()
        policy.copy("synthetic-expiring-secret")
        try await Task.sleep(for: .seconds(31))
        try require(clipboard.string(forType: .string) == nil, "Production 30-second expiry failed")
        print("PASS: production clipboard policy expires secrets and preserves newer clipboard values")

        try await press("agent.tab.mailboxes")
        try await press("agent.mailbox.showReserved")
        try await wait("initial page") { checked("read") == true && checked("draft") == true && checked("organize") == false }
        try await press("agent.read.fixture@example.invalid")
        try await wait("read saved") { checked("read") == false }
        let beforeVisibility = try await engine.agentPermissions(account: "fixture@example.invalid")
        try await press("agent.mailbox.showReserved")
        try require(element("agent.draft.fixture@example.invalid") == nil, "Reserved columns remained visible")
        try require(try await engine.agentPermissions(account: "fixture@example.invalid") == beforeVisibility, "Visibility changed permissions")
        try await press("agent.mailbox.showReserved")
        try await press("agent.draft.fixture@example.invalid")
        try await wait("draft saved") { checked("draft") == false }
        try await press("agent.organize.fixture@example.invalid")
        try await wait("organize saved") { checked("organize") == true }
        try await press("fixture.reopen")
        try await press("agent.tab.mailboxes")
        try await press("agent.mailbox.showReserved")
        try await wait("persistent controls after reopen") { checked("read") == false && checked("draft") == false && checked("organize") == true }
        let persisted = try await engine.agentPermissions(account: "fixture@example.invalid")
        try require(persisted == .init(read: false, draft: false, organize: true), "Persistence mismatch")
        print("PASS: real permission controls save all three bits; new view/engine reopens persisted file")

        try await press("agent.tab.audit")
        try await wait("audit page 1") { page(1) && element("agent.audit.result.205") != nil }
        try await press("agent.next")
        try await wait("audit page 2") { page(2) && element("agent.audit.result.105") != nil && element("agent.audit.result.205") == nil }
        try await press("agent.next")
        try await wait("audit page 3") { page(3) && element("agent.audit.result.5") != nil }
        try require(element("agent.next")?.isAccessibilityEnabled() == false, "Last page must disable next")
        try await press("agent.previous")
        try await wait("back to page 2") { page(2) }
        try await press("agent.previous")
        try await wait("back to page 1") { page(1) }
        try require(element("agent.previous")?.isAccessibilityEnabled() == false, "First page must disable previous")
        try await press("fixture.append")
        try require(element("agent.audit.result.206") == nil, "Audit must await refresh")
        try await press("agent.refresh")
        try await wait("fresh audit row") { element("agent.audit.result.206") != nil }
        print("PASS: native audit refresh and forward/back pagination, including disabled boundaries")

        try await press("agent.tab.mailboxes")
        try await press("fixture.saveFailure")
        try await press("agent.read.fixture@example.invalid")
        try await wait("save failure message") { element("agent.failure") != nil }
        try require(checked("read") == false, "Failed save changed control")
        for tab in ["overview", "callers", "audit", "mailboxes"] {
            try await press("agent.tab." + tab)
            try require(element("agent.failure") != nil, "Tab switch lost error banner")
        }
        try await press("fixture.recover")
        try await press("agent.read.fixture@example.invalid")
        try await wait("save recovered") { checked("read") == true && element("agent.failure") == nil }
        print("PASS: save error is visible, prior value retained, retry recovers")

        try await press("agent.tab.audit")
        try await press("fixture.loadFailure")
        try await press("agent.refresh")
        try await wait("load failure message") { element("agent.failure") != nil }
        try await press("fixture.recover")
        try await press("agent.refresh")
        try await wait("load recovered") { element("agent.failure") == nil && element("agent.audit.result.206") != nil }
        print("PASS: load error is visible and refresh recovers")

        try await engine.seedMany(18)
        try await press("fixture.reopen")
        try await press("agent.tab.callers")
        try await press("agent.caller.add")
        try await fill("agent.caller.name", "Synthetic caller")
        try await press("agent.caller.create")
        try await wait("caller created") { element("agent.token.issue") != nil }
        let caller = try await engine.agentCallers().first!
        func filterOn() -> Bool {
            (element("agent.grant.filter")?.accessibilityValue() as? NSNumber)?.boolValue == true
        }
        func row(_ account: String = "fixture@example.invalid") -> Bool {
            element("agent.grant.read." + account) != nil
        }
        try await wait("zero grants defaults to all") { !filterOn() && row() && row("fixture-1@example.invalid") }
        try await press("agent.grant.filter")
        try await wait("manual authorized excludes zero grants") { filterOn() && !row() }
        try await press("agent.grant.filter")
        try await press("agent.grant.codes.fixture@example.invalid")
        try await press("agent.grant.filter")
        try await wait("codes-only is authorized") { filterOn() && row() && !row("fixture-1@example.invalid") }
        try await fill("agent.grant.search", "NO-MATCH")
        try await wait("search intersects authorized") { filterOn() && !row() }
        try await press("agent.grant.filter")
        try await wait("search intersects all") { !filterOn() && !row() }
        try await fill("agent.grant.search", "FIXTURE")
        try await wait("case-insensitive search") { !filterOn() && row() && row("fixture-1@example.invalid") }
        try await press("agent.grant.filter")
        try await press("agent.grant.codes.fixture@example.invalid")
        try await wait("last grant removed preserves strict filter") { filterOn() && !row() }
        try await press("agent.grant.filter")
        try await fill("agent.grant.search", "")
        try await press("agent.grant.codes.fixture@example.invalid")
        try await press("agent.caller.add")
        try await fill("agent.caller.name", "Zero grants")
        try await press("agent.caller.create")
        let zero = try await engine.agentCallers().first { $0.id != caller.id }!
        try await wait("new zero caller selects all") { !filterOn() && row() && row("fixture-1@example.invalid") }
        try await press("agent.caller.select." + caller.id)
        try await wait("codes-only caller selects authorized") { filterOn() && row() && !row("fixture-1@example.invalid") }
        try await press("agent.caller.select." + zero.id)
        try await wait("switch to zero selects all") { !filterOn() && row() && row("fixture-1@example.invalid") }
        try await press("agent.grant.filter")
        try await wait("zero manual authorized remains empty") { filterOn() && !row() }
        try await press("agent.caller.select." + caller.id)
        try await wait("return to codes-only") { filterOn() && row() && !row("fixture-1@example.invalid") }
        try await press("agent.grant.codes.fixture@example.invalid")
        try await wait("remove codes-only grant") { filterOn() && !row() }
        try await press("agent.grant.filter")
        print("PASS: AX zero-grant defaults/manual filtering, caller switching, codes-only, last-grant removal and search/filter intersection")
        try await press("agent.caller.disable")
        try await wait("caller disabled") { element("agent.token.issue")?.isAccessibilityEnabled() == false }
        try await press("agent.caller.enabled." + caller.id)
        try await wait("caller enabled") { element("agent.token.issue")?.isAccessibilityEnabled() == true }
        try await press("agent.grant.codes.fixture@example.invalid")
        try await press("agent.grant.read.fixture@example.invalid")
        let grants = try await engine.agentCallerGrants(callerID: caller.id)
        try require(grants.first?.canCodes == true && grants.first?.canRead == true, "Caller grants did not save")
        for index in 0..<2 {
            try await press("agent.token.issue")
            if index == 1 { try await press("agent.token.expiring") }
            try await press("agent.token.confirmIssue")
            try await wait("one-time token sheet") { element("agent.token.once") != nil }
            try await press("agent.token.copy")
            let copied = clipboard.string(forType: .string) ?? ""
            try require(copied.hasPrefix("pigi_v1_") && copied.count == 63, "Copy did not reach private test pasteboard")
            try await press("agent.token.close")
            try require(clipboard.string(forType: .string) == nil, "Production cleanup left token on pasteboard")
            try await wait("one-time sheet dismissed") { element("agent.token.once") == nil }
        }
        try await wait("two card limit") { element("agent.token.limit") != nil && element("agent.token.issue")?.isAccessibilityEnabled() == false }
        let tokens = try await engine.agentTokens(callerID: caller.id)
        try require(tokens[0].expiresAt == nil && tokens[1].expiresAt != nil, "Optional expiry mismatch")
        try await press("agent.token.revoke." + tokens[0].id)
        try await press("agent.token.confirmRevoke")
        try await wait("revocation permits rotation") { element("agent.token.issue")?.isAccessibilityEnabled() == true && element("agent.token.limit") == nil }
        try require(element("agent.token.status." + tokens[0].id) == nil, "Inactive card must start collapsed")
        let revoked = try await engine.agentTokens(callerID: caller.id)
        try require(revoked.first?.revokedAt != nil, "Revocation did not persist")
        // Synthetic setup only: issue a short-lived card, then let wall-clock expiry occur.
        _ = try await engine.issueAgentToken(callerID: caller.id,
                                             expiresAt: Int(Date().timeIntervalSince1970 * 1000) + 500)
        let withExpiry = try await engine.agentTokens(callerID: caller.id)
        let expired = withExpiry.first { token in !tokens.contains { $0.id == token.id } }!
        try await Task.sleep(for: .seconds(1))
        try require(!expired.isActive(), "Short-lived card did not naturally expire")
        try await press("fixture.reopen")
        try await press("agent.tab.callers")
        try await press("agent.caller.select." + caller.id)
        let revokedID = "agent.token.status." + tokens[0].id
        let expiredID = "agent.token.status." + expired.id
        try await wait("inactive cards default collapsed") {
            element("agent.tokens.inactive") != nil && element(revokedID) == nil && element(expiredID) == nil
        }
        try await press("agent.tokens.inactive")
        try await wait("individual inactive status identifiers and values") {
            element(revokedID)?.accessibilityValue() as? String == "已吊销" &&
            element(expiredID)?.accessibilityValue() as? String == "已过期"
        }
        try await press("agent.tokens.inactive")
        try await wait("inactive cards hidden after collapse") {
            element(revokedID) == nil && element(expiredID) == nil
        }
        print("PASS: native inactive expansion preserves revoked/expired card status IDs and values; collapse hides both")
        try await press("agent.tab.overview")
        try await press("agent.service.requireToken")
        try await fill("agent.service.port", "0")
        try await press("agent.service.savePort")
        try await wait("invalid port error") { element("agent.failure") != nil }
        try await fill("agent.service.port", "8877")
        try await press("agent.service.savePort")
        try await wait("valid port clears error") { element("agent.failure") == nil }
        try await press("fixture.reopen")
        try await press("agent.tab.callers")
        try await wait("caller state reopened") { element("agent.token.issue") != nil }
        let after = try await engine.agentCallerGrants(callerID: caller.id)
        try require(after.first?.canCodes == true && after.first?.canRead == true, "Caller grants lost after reopen")
        print("PASS: native caller create/disable, per-mailbox grants, one-time issuance/dismissal, two-card cap, confirmed revocation, gate/port controls and persisted reopen")

        try await press("fixture.empty")
        try await press("agent.tab.mailboxes")
        try await wait("empty accounts") { element("agent.emptyAccounts") != nil }
        try await press("agent.tab.audit")
        try await wait("empty audit") { element("agent.emptyAudit") != nil }
        try require(element("agent.next")?.isAccessibilityEnabled() == false, "Empty audit must disable next")
        try await press("fixture.seed")
        try await press("agent.tab.mailboxes")
        try await wait("empty state recovered") { checked("read") == true && element("agent.emptyAccounts") == nil }
        print("PASS: empty accounts/audit and restoration through native controls")
        try await captureScenarios()
    }
}

@main @MainActor
struct AgentSettingsUI {
    static func peerFixture(_ root: URL, smoke: Bool) -> Never {
        Task { @MainActor in
            do {
                try require(geteuid() != 0, "Run the fixture server as the ordinary owner, never root")
                let engine = LocalEngine()
                try await engine.openSettingsFixture(root.appendingPathComponent("synthetic.sqlite3").path)
                let socket = root.appendingPathComponent("peer/agent.sock")
                let server = AgentSocketServer(engine: engine, url: socket)
                try server.start()
                defer { server.stop() }
                print("SYNTHETIC_SOCKET=\(socket.path)")
                fflush(stdout)
                if smoke {
                    let client = Process()
                    client.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                    client.arguments = ["-B", root.appendingPathComponent("agent-peer-probe.py").path, socket.path, "--same-uid"]
                    try client.run()
                    client.waitUntilExit()
                    try require(client.terminationStatus == 0, "Synthetic same-UID probe failed")
                }
                for _ in 0..<450 {
                    if let last = try await engine.agentActions().first {
                        try require(last.result == (smoke ? "allowed" : "unauthorized"), "Unexpected peer audit result")
                        print(smoke ? "PASS: isolated peer fixture smoke; cross-UID NOT tested" : "PASS: peer UID rejection persisted in synthetic audit")
                        server.stop()
                        exit(0)
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                throw FixtureError.failed("No peer probe received within 45 seconds; no cross-UID evidence")
            } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
        }
        dispatchMain()
    }

    static func proveIsolation(_ root: URL) throws {
        let home = try String(contentsOf: root.appendingPathComponent("protected-home"), encoding: .utf8)
        let profile = try String(contentsOf: root.appendingPathComponent("runtime.sb"), encoding: .utf8)
        let quotedHome = String(data: try JSONEncoder().encode(home), encoding: .utf8)!.replacingOccurrences(of: "\\/", with: "/")
        try require(profile.contains("(deny file-read* file-write* (subpath " + quotedHome + "))"), "Missing real-home deny rule")
        let canary = root.appendingPathComponent("blocked-canary").path
        for flags in [O_RDONLY, O_WRONLY] {
            let fd = open(canary, flags)
            if fd >= 0 { close(fd); throw FixtureError.failed("Canary access was allowed") }
            try require(errno == EPERM, "Canary denial not EPERM")
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd >= 0 {
            defer { close(fd) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(9).bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let rc = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            try require(rc == -1 && errno == EPERM, "Network was not denied")
        } else { try require(errno == EPERM, "Unexpected socket failure") }
        try AppSupport.assertProcessSupportIsIsolated()
        print("PASS: BEFORE GUI — entire real home denied by runtime profile (no real file probe); synthetic canary read/write EPERM; network EPERM; production keychain not linked")
    }

    static func main() {
        setbuf(stdout, nil)
        do {
            guard CommandLine.arguments.count == 3, ["--test", "--manual", "--peer-smoke", "--peer-server"].contains(CommandLine.arguments[2]) else {
                throw FixtureError.failed("Use Tests/agent-settings-ui.sh [--test|--manual|--peer-smoke|--peer-server]")
            }
            let root = URL(fileURLWithPath: CommandLine.arguments[1])
            UserDefaults(suiteName: "pigi.synthetic.settings.ui")!.removePersistentDomain(forName: "pigi.synthetic.settings.ui")
            try proveIsolation(root)
            if CommandLine.arguments[2].hasPrefix("--peer-") {
                peerFixture(root, smoke: CommandLine.arguments[2] == "--peer-smoke")
            }
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            // Enable accessibility only within this disposable process, without TCC or global settings.
            app.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXManualAccessibility"))
            app.accessibilitySetValue(true, forAttribute: .init(rawValue: "AXEnhancedUserInterface"))
            let fixture = FixtureHost(path: root.appendingPathComponent("synthetic.sqlite3").path)
            Task { @MainActor in
                do {
                    try await fixture.open()
                    if CommandLine.arguments[2] == "--test" {
                        try await fixture.test()
                        print("PASS: all synthetic settings UI interactions (author self-test only)")
                        exit(0)
                    }
                    print("MANUAL: synthetic fixture only; close window to stop and clean up")
                } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
            }
            if CommandLine.arguments[2] == "--test" {
                DispatchQueue.global().asyncAfter(deadline: .now() + 90) { _exit(124) }
            }
            app.run()
        } catch { fputs("FAIL before GUI: \(error)\n", stderr); exit(1) }
    }
}
