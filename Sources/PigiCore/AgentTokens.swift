import CryptoKit
import Foundation
import Security

public struct AgentCaller: Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let enabled: Bool
    public let createdAt: Int
    public let disabledAt: Int?
}

/// Metadata only: neither the secret nor its digest is exposed by listing APIs.
public struct AgentToken: Identifiable, Sendable {
    public let id: String // kid
    public let callerID: String
    public let createdAt: Int
    public let expiresAt: Int?
    public let revokedAt: Int?
}

public struct AgentCallerGrant: Sendable {
    public let callerID: String
    public let account: String
    public var canRead: Bool
    public var canCodes: Bool
    public var canDraft: Bool
    public var canOrganize: Bool

    public init(callerID: String, account: String, canRead: Bool = false, canCodes: Bool = false,
                canDraft: Bool = false, canOrganize: Bool = false) {
        self.callerID = callerID; self.account = account; self.canRead = canRead
        self.canCodes = canCodes; self.canDraft = canDraft; self.canOrganize = canOrganize
    }
}

public enum AgentTransport: String, Sendable { case unix, tailscaleHTTP = "tailscale_http", adminUI = "admin_ui" }

struct AgentIdentity {
    var callerID: String?
    var kid: String?
    var authenticated = false
}

extension LocalEngine {
    static let agentCallersTable = "CREATE TABLE IF NOT EXISTS agent_callers(caller_id TEXT PRIMARY KEY, display_name TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, created_at INTEGER NOT NULL, disabled_at INTEGER)"
    static let agentTokensTable = "CREATE TABLE IF NOT EXISTS agent_tokens(kid TEXT PRIMARY KEY, caller_id TEXT NOT NULL, token_hash BLOB NOT NULL, created_at INTEGER NOT NULL, expires_at INTEGER, revoked_at INTEGER)"
    static let agentCallerGrantsTable = "CREATE TABLE IF NOT EXISTS agent_caller_grants(caller_id TEXT NOT NULL, account TEXT NOT NULL, can_read INTEGER NOT NULL DEFAULT 0, can_codes INTEGER NOT NULL DEFAULT 0, can_draft INTEGER NOT NULL DEFAULT 0, can_organize INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(caller_id,account))"
    static var agentNow: Int { Int(Date().timeIntervalSince1970 * 1000) }

    public func createAgentCaller(displayName: String) throws -> AgentCaller {
        guard !displayName.isEmpty, displayName.utf8.count <= 256 else { throw AgentProtocol.Failure.make("invalid_request") }
        let id = UUID().uuidString.lowercased(), now = Self.agentNow
        try db().run("INSERT INTO agent_callers(caller_id,display_name,created_at) VALUES(?,?,?)", [.text(id), .text(displayName), .int(now)])
        return .init(id: id, displayName: displayName, enabled: true, createdAt: now, disabledAt: nil)
    }

    public func agentCallers() throws -> [AgentCaller] {
        try db().query("SELECT * FROM agent_callers ORDER BY created_at,caller_id").map {
            .init(id: $0["caller_id"]!.text!, displayName: $0["display_name"]!.text!, enabled: $0["enabled"]?.int == 1,
                  createdAt: $0["created_at"]!.int!, disabledAt: $0["disabled_at"]?.int)
        }
    }

    private func requireCaller(_ id: String) throws {
        guard try !db().query("SELECT 1 FROM agent_callers WHERE caller_id=?", [.text(id)]).isEmpty else {
            throw AgentProtocol.Failure.make("invalid_request")
        }
    }

    public func setAgentCallerEnabled(_ callerID: String, enabled: Bool) throws {
        try requireCaller(callerID)
        try db().run("UPDATE agent_callers SET enabled=?,disabled_at=? WHERE caller_id=?",
                     [.int(enabled ? 1 : 0), enabled ? .null : .int(Self.agentNow), .text(callerID)])
    }

    public func setAgentCallerGrant(_ grant: AgentCallerGrant) throws {
        try requireCaller(grant.callerID)
        guard try account(grant.account) != nil else { throw AgentProtocol.Failure.make("permission_denied") }
        try db().run("INSERT OR REPLACE INTO agent_caller_grants VALUES(?,?,?,?,?,?)",
                     [.text(grant.callerID), .text(grant.account), .int(grant.canRead ? 1 : 0), .int(grant.canCodes ? 1 : 0),
                      .int(grant.canDraft ? 1 : 0), .int(grant.canOrganize ? 1 : 0)])
    }

    public func agentCallerGrants(callerID: String) throws -> [AgentCallerGrant] {
        try db().query("SELECT * FROM agent_caller_grants WHERE caller_id=? ORDER BY account", [.text(callerID)]).map {
            .init(callerID: callerID, account: $0["account"]!.text!, canRead: $0["can_read"]?.int == 1,
                  canCodes: $0["can_codes"]?.int == 1, canDraft: $0["can_draft"]?.int == 1, canOrganize: $0["can_organize"]?.int == 1)
        }
    }

    /// Returns plaintext exactly once. Timestamps are Unix milliseconds; nil means no expiry.
    public func issueAgentToken(callerID: String, expiresAt: Int? = nil) throws -> String {
        let s = try db(), now = Self.agentNow
        var issued = ""
        try s.transaction(immediate: true) {
            try requireCaller(callerID)
            guard expiresAt == nil || expiresAt! > now else { throw AgentProtocol.Failure.make("invalid_request") }
            let count = try s.query("SELECT COUNT(*) AS n FROM agent_tokens WHERE caller_id=? AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at>?)", [.text(callerID), .int(now)]).first?["n"]?.int ?? 0
            guard count < 2 else { throw AgentProtocol.Failure.make("invalid_request") }
            func random(_ count: Int) throws -> String {
                var bytes = [UInt8](repeating: 0, count: count)
                guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw AgentProtocol.Failure.make("internal_error") }
                return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            }
            let kid = try random(8), token = "pigi_v1_" + kid + "." + (try random(32))
            try s.run("INSERT INTO agent_tokens(kid,caller_id,token_hash,created_at,expires_at) VALUES(?,?,?,?,?)",
                      [.text(kid), .text(callerID), .blob(Data(SHA256.hash(data: Data(token.utf8)))), .int(now), expiresAt.map(SQLValue.int) ?? .null])
            issued = token
        }
        return issued
    }

    public func agentTokens(callerID: String) throws -> [AgentToken] {
        try db().query("SELECT kid,caller_id,created_at,expires_at,revoked_at FROM agent_tokens WHERE caller_id=? ORDER BY created_at,kid", [.text(callerID)]).map {
            .init(id: $0["kid"]!.text!, callerID: callerID, createdAt: $0["created_at"]!.int!, expiresAt: $0["expires_at"]?.int, revokedAt: $0["revoked_at"]?.int)
        }
    }

    public func revokeAgentToken(kid: String) throws {
        try db().run("UPDATE agent_tokens SET revoked_at=COALESCE(revoked_at,?) WHERE kid=?", [.int(Self.agentNow), .text(kid)])
    }

    // Strict canonical shape bounds untrusted kid input. Unknown values never enter the ledger.
    static func tokenKid(_ token: String?) -> String? {
        guard let token, token.hasPrefix("pigi_v1_") else { return nil }
        let parts = token.dropFirst(8).split(separator: ".", omittingEmptySubsequences: false)
        let safe = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard parts.count == 2, parts[0].count == 11, parts[1].count == 43,
              parts.allSatisfy({ $0.allSatisfy { safe.contains($0) } }) else { return nil }
        return String(parts[0])
    }

    func agentIdentity(token: String?) throws -> AgentIdentity {
        guard let kid = Self.tokenKid(token), let row = try db().query("SELECT t.*,c.enabled FROM agent_tokens t JOIN agent_callers c USING(caller_id) WHERE kid=?", [.text(kid)]).first else { return .init() }
        let expected = row["token_hash"]?.blob ?? Data()
        let actual = Data(SHA256.hash(data: Data((token ?? "").utf8)))
        var difference: UInt8 = expected.count == actual.count ? 0 : 1
        for i in actual.indices { difference |= actual[i] ^ (i < expected.count ? expected[i] : 0) }
        let valid = difference == 0 && row["enabled"]?.int == 1 && row["revoked_at"]?.int == nil
            && (row["expires_at"]?.int ?? Int.max) > Self.agentNow
        return .init(callerID: row["caller_id"]?.text, kid: kid, authenticated: valid)
    }
}
