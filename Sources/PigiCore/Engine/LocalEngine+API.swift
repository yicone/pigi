import Foundation

extension LocalEngine {
    private static let listColumns = "account,id,date,subject,from_name,from_email,snippet,unread,starred,status,seq,code,unsub_kind,labels,to_addr"

    private func item(_ r: SQLRow) -> ArchiveItem {
        ArchiveItem(
            account: r["account"]?.text ?? "", id: r["id"]?.text ?? "", date: r["date"]?.int ?? 0,
            subject: r["subject"]?.text, fromName: r["from_name"]?.text, fromEmail: r["from_email"]?.text,
            snippet: r["snippet"]?.text, unread: r["unread"]?.int ?? 0, starred: r["starred"]?.int ?? 0,
            status: r["status"]?.text ?? "inbox", seq: r["seq"]?.int ?? 0, code: r["code"]?.text, unsubKind: r["unsub_kind"]?.text, labels: r["labels"]?.text,
            toAddr: r["to_addr"]?.text)
    }

    // MARK: reading

    func accounts() throws -> [ArchiveAccount] {
        try db().query("""
            SELECT a.email,a.kind,a.backfill_done,a.total,a.last_sync,a.last_error,a.last_error_kind,
            (SELECT count(*) FROM messages m WHERE m.account=a.email) AS stored FROM accounts a ORDER BY a.email
            """).map { r in
            ArchiveAccount(
                email: r["email"]?.text ?? "", backfillDone: r["backfill_done"]?.int ?? 0, total: r["total"]?.int ?? 0,
                lastSync: r["last_sync"]?.int, lastError: r["last_error"]?.text, stored: r["stored"]?.int ?? 0, kind: r["kind"]?.text,
                lastErrorKind: r["last_error_kind"]?.text)
        }
    }

    func changes(after: Int, since: Date, limit: Int) throws -> ArchiveChanges {
        let rows = try db().query(
            "SELECT \(Self.listColumns) FROM messages WHERE seq>? AND date>=? ORDER BY seq LIMIT ?",
            [.int(after), .int(Int(since.timeIntervalSince1970 * 1000)), .int(limit)])
        let items = rows.map(item)
        return ArchiveChanges(items: items, next: items.last?.seq ?? after, more: items.count == limit)
    }

    func body(account: String, id: String) throws -> ArchiveClient.Body {
        guard let row = try db().query("SELECT rowid,html,signature_status FROM messages WHERE account=? AND id=?", [.text(account), .text(id)]).first else {
            throw ArchiveClient.Failure(message: "邮件不存在")
        }
        let text = try db().query("SELECT body FROM fts WHERE rowid=?", [row["rowid"] ?? .null]).first?["body"]?.text ?? ""
        let images = try db().query("SELECT cid,mime,bytes FROM inline_images WHERE account=? AND msg_id=? ORDER BY cid",
                                    [.text(account), .text(id)]).compactMap { row -> MailInlineImage? in
            guard let cid = row["cid"]?.text, let mime = row["mime"]?.text, let data = row["bytes"]?.blob else { return nil }
            return MailInlineImage(contentID: cid, mime: mime, data: data)
        }
        return ArchiveClient.Body(html: row["html"]?.blob.flatMap(inflate), text: text, signatureStatus: row["signature_status"]?.text, inlineImages: images)
    }

    func search(_ term: String, account: String?) throws -> [ArchiveItem] {
        let trimmed = term.trimmingCharacters(in: .whitespaces)
        var rows: [SQLRow]
        if trimmed.count < 3 {
            rows = try db().query(
                "SELECT \(Self.listColumns) FROM messages WHERE status!='deleted' AND (subject LIKE ? OR from_email LIKE ?)"
                + (account != nil ? " AND account=?" : "") + " ORDER BY date DESC LIMIT 50",
                [.text("%\(trimmed)%"), .text("%\(trimmed)%")] + (account.map { [.text($0)] } ?? []))
        } else {
            let query = trimmed.split(whereSeparator: \.isWhitespace).map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " AND ")
            let columns = Self.listColumns.split(separator: ",").map { "m." + $0 }.joined(separator: ",")
            rows = try db().query(
                "SELECT \(columns) FROM fts JOIN messages m ON m.rowid=fts.rowid WHERE fts MATCH ? AND m.status!='deleted'"
                + (account != nil ? " AND m.account=?" : "") + " ORDER BY m.date DESC LIMIT 50",
                [.text(query)] + (account.map { [.text($0)] } ?? []))
        }
        return rows.map(item)
    }

    func backfillDays() -> Int { backfillDaysValue() }

    func setBackfillDays(_ days: Int) throws {
        guard days != backfillDaysValue() else { return }
        let s = try db()
        try s.run("INSERT OR REPLACE INTO meta VALUES('backfill_days', ?)", [.int(days)])
        try s.run("UPDATE accounts SET page_token=NULL, backfill_done=0")
        for key in due.keys { due[key] = .distantPast }
    }

    func poke() throws {
        for key in try db().query("SELECT email FROM accounts").compactMap({ $0["email"]?.text }) { trigger(key) }
    }

    nonisolated func events() -> AsyncThrowingStream<Int, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            Task {
                await self.register(id, continuation)
            }
            continuation.onTermination = { _ in Task { await self.unregister(id) } }
        }
    }

    private func register(_ id: UUID, _ continuation: AsyncThrowingStream<Int, Error>.Continuation) {
        let bridge = AsyncStream<Int>.makeStream()
        listeners[id] = bridge.continuation
        if let seq = try? currentSeq() { continuation.yield(seq) }
        Task {
            for await seq in bridge.stream { continuation.yield(seq) }
        }
    }

    private func unregister(_ id: UUID) {
        listeners[id]?.finish()
        listeners[id] = nil
    }

    // MARK: accounts

    func addGmail(_ email: String) throws {
        // Existing legacy IDs must keep their exact credential lookup key.
        if try account(email) != nil { trigger(email); return }
        try db().run("INSERT OR IGNORE INTO accounts(email, added_at, kind) VALUES(?,?,'gmail')", [.text(email.lowercased()), .int(now())])
        trigger(email.lowercased())
    }

    func addIMAP(email: String, password: String, host: String, port: Int) async throws {
        let address = email.trimmingCharacters(in: .whitespaces).lowercased()
        guard address.contains("@"), !password.isEmpty, !host.isEmpty else { throw ArchiveClient.Failure(message: "邮箱、密码和服务器都要填") }
        guard try account(address) == nil else { throw ArchiveClient.Failure(message: "这个邮箱已经添加过了") }
        let probe = ImapConnection(host: host, port: port)
        try await probe.open()
        do { try await probe.login(user: address, password: password) } catch { probe.close(); throw error }
        await probe.logout()
        try saveIMAPAccount(address, password: password, host: host, port: port)
    }

    /// Called only after the server accepted the login. Never register or queue
    /// an account whose credentials could not be saved.
    func saveIMAPAccount(_ address: String, password: String, host: String, port: Int) throws {
        try credentials.save("imap-\(address)", password)
        try db().run("INSERT INTO accounts(email, added_at, kind, imap_host, imap_port) VALUES(?,?,'imap',?,?)",
                     [.text(address), .int(now()), .text(host), .int(port)])
        trigger(address)
    }

    /// Replaces the stored password of an existing IMAP mailbox after proving it logs in,
    /// so a wrong password is never saved. The accounts table and synced mail are untouched.
    func updateIMAPPassword(email: String, password: String) async throws {
        let address = email.trimmingCharacters(in: .whitespaces).lowercased()
        guard !password.isEmpty else { throw ArchiveClient.Failure(message: "密码不能为空") }
        guard let row = try account(address), row["kind"]?.text == "imap" else { throw ArchiveClient.Failure(message: "没有这个 IMAP 邮箱") }
        let probe = ImapConnection(host: row["imap_host"]?.text ?? "", port: row["imap_port"]?.int ?? 993)
        try await probe.open()
        do { try await probe.login(user: address, password: password) } catch { probe.close(); throw error }
        await probe.logout()
        try credentials.save("imap-\(address)", password)
        trigger(address)
    }

    /// Drops the cached Gmail session so the next sync re-reads the refresh token.
    func resetGmailSession(_ email: String) {
        sessions[email] = nil
        trigger(email)
    }

    func deleteAccount(_ email: String, privacy: TranslationPrivacySettings? = nil) async throws {
        // Fail before deleting the mailbox if its plaintext translation cache cannot be cleared.
        // Purge also invalidates outstanding request tickets, preventing late writes.
        try await purgeTranslationData(accountID: email, privacy: privacy)
        let s = try db()
        try s.transaction(immediate: true) {
            let kind = try account(email)?["kind"]?.text
            let keys: [String]
            switch kind {
            case "gmail": keys = try AccountConfiguration.credentialKeys(email, store: s)
            case "imap": keys = ["imap-\(email)"]
            case "proton":
                // Stop in-flight Proton work before removing its credential.
                (protonSessions[email] as? ProtonSession)?.deactivate()
                keys = [ProtonSession.key(email)]
            default: keys = []
            }
            // Keep all account/alias/cache rows until every credential deletion
            // succeeds. Partial cleanup is safe to retry with the same persisted
            // identities after either a failure or a process restart. Never
            // restore a secret already removed at the user's request.
            for key in keys { try credentials.remove(key) }
            try s.run("DELETE FROM gmail_credential_aliases WHERE account=?", [.text(email)])
            try s.run("DELETE FROM gmail_legacy_state WHERE account=?", [.text(email)])
            try s.run("DELETE FROM fts WHERE rowid IN (SELECT rowid FROM messages WHERE account=?)", [.text(email)])
            try s.run("DELETE FROM attachments WHERE account=?", [.text(email)])
            try s.run("DELETE FROM inline_images WHERE account=?", [.text(email)])
            try s.run("DELETE FROM messages WHERE account=?", [.text(email)])
            try s.run("DELETE FROM muted WHERE account=?", [.text(email)])
            try s.run("DELETE FROM account_labels WHERE account=?", [.text(email)])
            try s.run("DELETE FROM proton_snapshot WHERE account=?", [.text(email)])
            try s.run("DELETE FROM agent_permissions WHERE account=?", [.text(email)])
            try s.run("DELETE FROM agent_caller_grants WHERE account=?", [.text(email)])
            try s.run("DELETE FROM agent_drafts WHERE account=?", [.text(email)])
            try s.run("DELETE FROM agent_draft_state WHERE account=?", [.text(email)])
            try s.run("DELETE FROM accounts WHERE email=?", [.text(email)])
        }
        let proton = protonSessions.removeValue(forKey: email) as? ProtonSession
        proton?.deactivate()
        sessions[email] = nil
        due[email] = nil
        announce()
        try? await proton?.client.logout()
    }

    func purgeTranslationData(accountID: String, privacy: TranslationPrivacySettings? = nil) async throws {
        try await translationCache.purge(accountID: accountID)
        if let privacy {
            await privacy.removeAccount(accountID)
        } else {
            await TranslationPrivacySettings.shared.removeAccount(accountID)
        }
    }

    // MARK: actions

    private func kind(_ email: String) -> String { (try? account(email)?["kind"]?.text) ?? "gmail" }

    private func requireWritable(_ email: String) throws {
        if kind(email) == "proton" { throw ArchiveClient.Failure(message: "Proton 仅支持标为已读，不支持其他邮件修改") }
    }

    /// Changes labels (Gmail vocabulary) on the server, then records the result locally.
    func modify(account: String, ids: [String], add: [String], remove: [String], trash: Bool = false) async throws {
        guard !ids.isEmpty, try self.account(account) != nil else { throw ArchiveClient.Failure(message: "未知的邮箱") }
        if kind(account) == "proton", add.isEmpty, remove == ["UNREAD"], !trash {
            try await markProtonRead(account, ids: ids)
            return
        }
        try requireWritable(account)
        var results: [String: [String]] = [:]
        if kind(account) == "imap" {
            results = try await imapApply(account, ids: ids, add: add, remove: remove, trash: trash)
        } else {
            let gm = session(account)
            if trash {
                for id in ids {
                    let reply = try await gm.json("messages/\(id)/trash", body: [:])
                    results[id] = reply["labelIds"] as? [String] ?? []
                }
            } else {
                for start in stride(from: 0, to: ids.count, by: 1000) {
                    let chunk = Array(ids[start..<min(start + 1000, ids.count)])
                    _ = try await gm.call("messages/batchModify", body: ["ids": chunk, "addLabelIds": add, "removeLabelIds": remove])
                }
                for id in ids { results[id] = Array(Set(storedLabels(account, id)).union(add).subtracting(remove)).sorted() }
            }
        }
        for (id, labels) in results { updateLabels(account, id, labels) }
        announce()
    }

    func unsubscribe(account: String, id: String) async throws -> ArchiveClient.UnsubscribeResult {
        try requireWritable(account)
        guard let row = try db().query("SELECT unsub_kind,unsub FROM messages WHERE account=? AND id=?", [.text(account), .text(id)]).first,
              let json = row["unsub"]?.text, let info = try? JSONDecoder().decode(Detect.Unsub.self, from: Data(json.utf8)) else {
            throw ArchiveClient.Failure(message: "这封邮件没有退订信息")
        }
        guard row["unsub_kind"]?.text == "one_click", let link = info.url.flatMap(URL.init(string:)) else {
            return .manual(info.url.flatMap(URL.init(string:)))
        }
        guard Detect.isPublicURL(link) else { throw ArchiveClient.Failure(message: "退订地址不安全,已拒绝") }
        var request = URLRequest(url: link, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = Data("List-Unsubscribe=One-Click".utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("pigi", forHTTPHeaderField: "User-Agent")
        let (_, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<400).contains(status) else { throw ArchiveClient.Failure(message: "对方返回 \(status)") }
        try await modify(account: account, ids: [id], add: [], remove: ["INBOX"])
        return .done
    }

    func mute(account: String, sender: String, id: String) async throws {
        try requireWritable(account)
        guard !sender.isEmpty else { return }
        try db().run("INSERT OR IGNORE INTO muted VALUES(?,?)", [.text(account), .text(sender.lowercased())])
        if !id.isEmpty { try await modify(account: account, ids: [id], add: [], remove: ["INBOX"]) }
    }
}
