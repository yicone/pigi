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

extension LocalEngine {
    /// UTF-8 plaintext cap for one draft body.
    static let maxDraftBodyBytes = 256 * 1024

    /// Creates one remote Gmail draft through `drafts.create`. Engine-level API only:
    /// it is not exposed on the agent socket and there is no send path — the single
    /// remote call is one POST to `drafts`. The `.draft` grant is required, plus
    /// `.read` when replying to a stored message. Remote or response-parse failures
    /// throw before any local `agent_drafts` marker is written; the only other local
    /// mutation is a one-time backfill of the parent row's reply-chain headers.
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
                if let fallback, !fallback.isEmpty { recipients = [fallback] }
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
        let reply = try await session(account).json(requestPath, body: ["message": message])
        guard let draftID = reply["id"] as? String,
              let messageID = (reply["message"] as? [String: Any])?["id"] as? String else {
            throw SQLError(message: "Gmail 草稿响应缺少 id")
        }
        let resultThreadID = (reply["message"] as? [String: Any])?["threadId"] as? String
        try db().run("INSERT OR REPLACE INTO agent_drafts(account,draft_id,message_id,thread_id,created_at) VALUES(?,?,?,?,?)",
                     [.text(account), .text(draftID), .text(messageID), .opt(resultThreadID), .int(now())])
        return GmailDraftResult(draftID: draftID, messageID: messageID, threadID: resultThreadID)
    }

    /// True when `messageID` is the Gmail message id of a draft this API created.
    func isAgentDraft(account: String, messageID: String) throws -> Bool {
        try !db().query("SELECT 1 FROM agent_drafts WHERE account=? AND message_id=?",
                        [.text(account), .text(messageID)]).isEmpty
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

    /// `a@b` or `display name <a@b>`; anything else cannot go on a To/Cc line.
    static func isSingleAddress(_ value: String) -> Bool {
        var address = value
        if let open = value.lastIndex(of: "<"), let close = value.lastIndex(of: ">"), open < close {
            guard !value[..<open].contains(",") else { return false }
            address = String(value[value.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        }
        let parts = address.split(separator: "@")
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        return !address.contains { $0.isWhitespace || $0 == "," || $0 == ";" || $0 == "<" || $0 == ">" || $0 == "\"" }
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
