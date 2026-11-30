import Foundation

public struct GmailDraftResult: Sendable {
    public let draftID: String
    public let messageID: String
    public let threadID: String?

    public init(draftID: String, messageID: String, threadID: String?) {
        self.draftID = draftID
        self.messageID = messageID
        self.threadID = threadID
    }
}

/// The drafts.create POST failed ambiguously (5xx or a transport error): Gmail
/// may or may not have stored the draft, so it is not retried automatically and
/// no marker is written. Surfaced distinctly so the caller can tell the user to
/// check the Drafts folder instead of risking a duplicate on retry.
public struct GmailDraftOutcomeUnknown: LocalizedError {
    public let underlying: Error
    public init(underlying: Error) { self.underlying = underlying }
    public var errorDescription: String? {
        "草稿请求失败,无法确定草稿是否已在 Gmail 创建。请先检查 Gmail 草稿文件夹,确认不存在后再重试,以免产生重复草稿"
    }
}

extension LocalEngine {
    /// UTF-8 plaintext cap for one draft body.
    static let maxDraftBodyBytes = 256 * 1024

    /// Creates one remote Gmail draft through `drafts.create`. Engine-level API only:
    /// it is not exposed on the agent socket and there is no send path — the single
    /// remote call is one POST to `drafts`. The `.draft` grant is required, plus
    /// `.read` when replying to a stored message. The POST is never retried: a 5xx
    /// or transport failure leaves the outcome unknown and throws
    /// `GmailDraftOutcomeUnknown` so the caller can warn before retrying. Remote or
    /// response-parse failures throw before any local `agent_drafts` marker is
    /// written; the only other local mutation is a one-time backfill of the parent
    /// row's reply-chain headers.
    public func createGmailDraft(account: String, replyTo parentMessageID: String? = nil,
                                 to: [String] = [], cc: [String] = [], subject: String? = nil,
                                 text: String) async throws -> GmailDraftResult {
        typealias Failure = AgentProtocol.Failure
        try requireAgentCapability(.draft, account: account)
        if parentMessageID != nil { try requireAgentCapability(.read, account: account) }
        guard try self.account(account)?["kind"]?.text == "gmail" else {
            throw SQLError(message: "只有 Gmail 邮箱支持创建草稿")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.make("invalid_request") }
        guard text.utf8.count <= Self.maxDraftBodyBytes else { throw Failure.make("too_large") }

        func rejectNewlines(_ value: String) throws {
            // A CRLF pair is one Character, so contains("\r")/contains("\n") would miss it.
            guard !value.contains(where: \.isNewline) else { throw Failure.make("invalid_request") }
        }
        var recipients = to.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let ccList = cc.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        for address in recipients + ccList {
            try rejectNewlines(address)
            guard Self.isSingleAddress(address) else { throw Failure.make("invalid_request") }
        }

        var finalSubject = subject
        var threadID: String?
        var inReplyToHeader: String?
        var referencesHeader: String?
        if let parentMessageID {
            // Account isolation: a parent id from another account simply does not exist here.
            guard let parent = try db().query("""
                SELECT thread_id,subject,from_email,reply_to,status,message_id,in_reply_to,references_hdr
                FROM messages WHERE account=? AND id=?
                """, [.text(account), .text(parentMessageID)]).first,
                  parent["status"]?.text != "deleted" else { throw Failure.make("not_found") }
            var messageID = parent["message_id"]?.text
            var parentInReplyTo = parent["in_reply_to"]?.text
            var parentReferences = parent["references_hdr"]?.text
            var parentReplyTo = parent["reply_to"]?.text
            if messageID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                // Row synced before the reply-chain columns existed: fetch the headers once
                // from Gmail and persist them so later replies need no network call.
                let fetched = try await backfillReplyHeaders(account: account, id: parentMessageID)
                messageID = fetched.messageID
                parentInReplyTo = fetched.inReplyTo
                parentReferences = fetched.references
                parentReplyTo = fetched.replyTo
            }
            if recipients.isEmpty {
                let fallback = (parentReplyTo ?? parent["from_email"]?.text)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let fallback, !fallback.isEmpty {
                    // A multi-address Reply-To must fail closed, not land in To.
                    guard Self.isSingleAddress(fallback) else {
                        throw Failure(code: "invalid_request",
                                      message: "The stored Reply-To/From is not a single address; pass to explicitly")
                    }
                    recipients = [fallback]
                }
            }
            if finalSubject == nil {
                let base = parent["subject"]?.text ?? ""
                finalSubject = base.lowercased().hasPrefix("re:") ? base : "Re: \(base)"
            }
            threadID = parent["thread_id"]?.text
            guard let id = messageID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                throw Failure.make("not_found")
            }
            try rejectNewlines(id)
            let bracketed = Self.bracketedMessageID(id)
            inReplyToHeader = bracketed
            var chain = ((parentReferences?.isEmpty == false ? parentReferences : parentInReplyTo) ?? "")
                .split(whereSeparator: \.isWhitespace).map { Self.bracketedMessageID(String($0)) }
            if !chain.contains(bracketed) { chain.append(bracketed) }
            referencesHeader = chain.joined(separator: " ")
        }
        guard !(recipients + ccList).isEmpty else { throw Failure.make("invalid_request") }
        for value in recipients + ccList { try rejectNewlines(value) }
        if let finalSubject { try rejectNewlines(finalSubject) }

        var lines = ["From: \(account)", "To: \(recipients.joined(separator: ", "))"]
        if !ccList.isEmpty { lines.append("Cc: \(ccList.joined(separator: ", "))") }
        lines.append("Subject: \(Self.encodedSubject(finalSubject ?? ""))")
        if let inReplyToHeader { lines.append("In-Reply-To: \(inReplyToHeader)") }
        if let referencesHeader, !referencesHeader.isEmpty { lines.append("References: \(referencesHeader)") }
        lines += ["MIME-Version: 1.0", "Content-Type: text/plain; charset=UTF-8",
                  "Content-Transfer-Encoding: base64", ""]
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        let base64 = Data(normalized.utf8).base64EncodedString()
        for start in stride(from: 0, to: base64.count, by: 76) {
            lines.append(String(base64.dropFirst(start).prefix(76)))
        }
        let raw = Data(lines.joined(separator: "\r\n").utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        // Drafts only: this API has no send path and must never gain one silently.
        let requestPath = "drafts"
        guard requestPath == "drafts", !requestPath.lowercased().contains("send") else {
            throw SQLError(message: "草稿请求路径非法")
        }
        var message: [String: Any] = ["raw": raw]
        if let threadID { message["threadId"] = threadID }
        let reply: [String: Any]
        do {
            reply = try await session(account).json(requestPath, body: ["message": message], retryAmbiguous: false)
        } catch let error as GmailFailure where (500..<600).contains(error.status) {
            throw GmailDraftOutcomeUnknown(underlying: error)
        } catch let error as URLError {
            throw GmailDraftOutcomeUnknown(underlying: error)
        }
        // Blank ids are malformed the same as missing ones: no marker is written.
        guard let draftID = (reply["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !draftID.isEmpty,
              let messageID = ((reply["message"] as? [String: Any])?["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !messageID.isEmpty else {
            throw SQLError(message: "Gmail 草稿响应缺少 id")
        }
        let threadValue = ((reply["message"] as? [String: Any])?["threadId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resultThreadID = threadValue?.isEmpty == false ? threadValue : nil
        // Marker and reconcile state commit together: a fresh draft is already
        // checked, so the next sync owes it no GET.
        try db().transaction {
            try db().run("INSERT OR REPLACE INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,?)",
                         [.text(account), .text(draftID), .text(messageID), .opt(resultThreadID), .int(now())])
            try setDraftState(account: account, draft: draftID, pending: 0, gone: 0)
        }
        return GmailDraftResult(draftID: draftID, messageID: messageID, threadID: resultThreadID)
    }

    /// True when `messageID` is the Gmail message id of a draft this API created.
    /// Every message id Gmail has ever reported for the draft keeps its row, so
    /// provenance survives Gmail-side edits that replace the id.
    func isAgentDraft(account: String, messageID: String) throws -> Bool {
        try !db().query("SELECT 1 FROM agent_drafts WHERE account=? AND message_id=?",
                        [.text(account), .text(messageID)]).isEmpty
    }

    /// True while the account has drafts that still owe a reconcile pass. A
    /// marker without a state row counts as pending and never checked.
    func hasPendingAgentDrafts(account: String) throws -> Bool {
        try !db().query("""
            SELECT 1 FROM (SELECT DISTINCT draft_id FROM agent_drafts WHERE account=?) AS d
            LEFT JOIN agent_draft_state s ON s.account=? AND s.draft_id=d.draft_id
            WHERE COALESCE(s.pending,1)=1 LIMIT 1
            """, [.text(account), .text(account)]).isEmpty
    }

    /// Re-queues every known draft id of the account for reconcile, including
    /// gone ones: a remotely 404 draft is re-checked on later draft activity.
    /// Callable inside an open store transaction; `gone` is preserved and
    /// `last_checked` is kept too, so activity cannot make a draft jump the
    /// round-robin queue or reset its age.
    func markAgentDraftsPending(account: String) throws {
        // WHERE true keeps SQLite from parsing ON CONFLICT as a join's ON.
        try db().run("""
            INSERT INTO agent_draft_state(account,draft_id,pending)
            SELECT ?, draft_id, 1 FROM (SELECT DISTINCT draft_id FROM agent_drafts WHERE account=?)
            WHERE true ON CONFLICT(account,draft_id) DO UPDATE SET pending=1
            """, [.text(account), .text(account)])
    }

    /// Upserts one draft's reconcile state. `gone=nil` leaves the flag alone,
    /// which is what a transient failure wants (rotate to the back, stay pending).
    /// `last_checked` is a per-account logical clock, not wall time: every
    /// stamped row moves strictly behind every other row, so a pending draft
    /// waits at most ceil(pending/limit) passes however the rest of the queue
    /// fails or gets re-marked. Stamps from older builds (unix seconds) just
    /// seed the counter, which continues above their max.
    private func setDraftState(account: String, draft draftID: String, pending: Int, gone: Int?) throws {
        if let gone {
            try db().run("""
                INSERT INTO agent_draft_state(account,draft_id,pending,gone,last_checked)
                VALUES(?,?,?,?,(SELECT COALESCE(MAX(last_checked),0)+1 FROM agent_draft_state WHERE account=?))
                ON CONFLICT(account,draft_id) DO UPDATE SET pending=excluded.pending,gone=excluded.gone,last_checked=excluded.last_checked
                """, [.text(account), .text(draftID), .int(pending), .int(gone), .text(account)])
        } else {
            try db().run("""
                INSERT INTO agent_draft_state(account,draft_id,pending,last_checked)
                VALUES(?,?,?,(SELECT COALESCE(MAX(last_checked),0)+1 FROM agent_draft_state WHERE account=?))
                ON CONFLICT(account,draft_id) DO UPDATE SET pending=excluded.pending,last_checked=excluded.last_checked
                """, [.text(account), .text(draftID), .int(pending), .text(account)])
        }
    }

    /// Re-reads pending remote draft ids and records any new message id Gmail
    /// assigned after an edit, so `isAgentDraft` stays true for old and new ids.
    /// GETs only — a 404 marks the draft gone without deleting marker rows.
    /// The queue is one round-robin over the per-account logical `last_checked`
    /// stamp (never-checked rows first): every processed draft moves strictly
    /// behind every unprocessed one, so drafts over `limit` are reached within
    /// ceil(pending/limit) passes even when others keep failing or being
    /// re-marked — no draft starves, `gone` or not. The first non-auth failure
    /// is rethrown after the pass; `GmailRevoked` aborts it.
    func reconcileAgentDrafts(_ gm: GmailSession, account: String, limit: Int = 100) async throws {
        let queue = try db().query("""
            SELECT d.draft_id AS draft_id FROM (SELECT DISTINCT draft_id FROM agent_drafts WHERE account=?) AS d
            LEFT JOIN agent_draft_state s ON s.account=? AND s.draft_id=d.draft_id
            WHERE COALESCE(s.pending,1)=1
            ORDER BY s.last_checked ASC, d.draft_id ASC
            LIMIT ?
            """, [.text(account), .text(account), .int(limit)]).compactMap { $0["draft_id"]?.text }
        var firstError: Error?
        for draftID in queue {
            let reply: [String: Any]
            do {
                reply = try await gm.json("drafts/\(draftID)", query: [("format", "minimal")])
            } catch let error as GmailFailure where error.status == 404 {
                try setDraftState(account: account, draft: draftID, pending: 0, gone: 1)
                continue
            } catch {
                if error is GmailRevoked { throw error }
                if firstError == nil { firstError = error }
                try setDraftState(account: account, draft: draftID, pending: 1, gone: nil)
                continue
            }
            guard let messageID = ((reply["message"] as? [String: Any])?["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !messageID.isEmpty else {
                // A 200 without a usable message id is a failure: stay pending.
                if firstError == nil { firstError = SQLError(message: "Gmail 草稿响应缺少 id") }
                try setDraftState(account: account, draft: draftID, pending: 1, gone: nil)
                continue
            }
            try db().transaction {
                let known = try db().query("SELECT 1 FROM agent_drafts WHERE account=? AND message_id=?",
                                           [.text(account), .text(messageID)])
                if known.isEmpty {
                    let threadValue = ((reply["message"] as? [String: Any])?["threadId"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let threadID = threadValue?.isEmpty == false ? threadValue : nil
                    let priorThread = try db().query("""
                        SELECT thread_id FROM agent_drafts WHERE account=? AND draft_id=? AND thread_id IS NOT NULL LIMIT 1
                        """, [.text(account), .text(draftID)]).first?["thread_id"]?.text
                    try db().run("INSERT OR REPLACE INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,?)",
                                 [.text(account), .text(draftID), .text(messageID), .opt(threadID ?? priorThread), .int(now())])
                }
                try setDraftState(account: account, draft: draftID, pending: 0, gone: 0)
            }
        }
        if let firstError { throw firstError }
    }

    /// One metadata fetch that fills an old row's reply-chain columns, then returns them.
    private func backfillReplyHeaders(account: String, id: String) async throws
        -> (messageID: String?, inReplyTo: String?, references: String?, cc: String?, replyTo: String?) {
        let reply = try await session(account).json("messages/\(id)", query: [
            ("format", "metadata"),
            ("metadataHeaders", "Message-ID"), ("metadataHeaders", "In-Reply-To"),
            ("metadataHeaders", "References"), ("metadataHeaders", "Cc"), ("metadataHeaders", "Reply-To"),
        ])
        var headers: [String: String] = [:]
        for header in (reply["payload"] as? [String: Any])?["headers"] as? [[String: Any]] ?? [] {
            if let name = (header["name"] as? String)?.lowercased(), let value = header["value"] as? String,
               headers[name] == nil {
                headers[name] = value
            }
        }
        let chain = Self.replyHeaders(headers)
        try db().run("""
            UPDATE messages SET message_id=?,in_reply_to=?,references_hdr=?,cc=?,reply_to=? WHERE account=? AND id=?
            """, [.opt(chain.messageID), .opt(chain.inReplyTo), .opt(chain.references), .opt(chain.cc), .opt(chain.replyTo),
                  .text(account), .text(id)])
        return (chain.messageID, chain.inReplyTo, chain.references, chain.cc, chain.replyTo)
    }

    /// Exactly one address, either `a@b` or `display name <a@b>`; anything else —
    /// lists, trailing text, quoted strings, malformed brackets — cannot go on a
    /// To/Cc line. Quoted display names are rejected rather than parsed.
    static func isSingleAddress(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isNewline) else { return false }
        func bare(_ address: Substring) -> Bool {
            guard !address.isEmpty else { return false }
            for char in address {
                if char.isWhitespace || char == "," || char == ";" || char == "<" || char == ">" || char == "\"" {
                    return false
                }
                if char.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return false }
            }
            let parts = address.split(separator: "@", omittingEmptySubsequences: false)
            return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
        }
        guard text.contains("<") || text.contains(">") else { return bare(Substring(text)) }
        // Angle form: exactly one '<' and one '>', '>' is the last character and
        // the display name carries none of <>,;@" — reject rather than parse.
        guard text.filter({ $0 == "<" }).count == 1, text.filter({ $0 == ">" }).count == 1,
              text.last == ">", let open = text.firstIndex(of: "<") else { return false }
        let display = text[..<open]
        if display.contains(where: { "<>,;@\"".contains($0) }) { return false }
        return bare(text[text.index(after: open)..<text.index(before: text.endIndex)])
    }

    static func bracketedMessageID(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("<") ? trimmed : "<\(trimmed)>"
    }

    /// RFC 2047 encoded word, used only when the subject is not pure ASCII.
    static func encodedSubject(_ value: String) -> String {
        guard value.contains(where: { !$0.isASCII }) else { return value }
        return "=?UTF-8?B?\(Data(value.utf8).base64EncodedString())?="
    }
}
