import Foundation

extension LocalEngine {
    func addProton(username: String, password: String, mailboxPassword: String, otp: String, interaction: ProtonLoginInteraction? = nil) async throws {
        let remote = try await ProtonSession.signIn(username: username, password: password, mailboxPassword: mailboxPassword, otp: otp, interaction: interaction)
        do {
            let previous = try installProton(remote)
            try? await previous?.client.logout()
        } catch {
            try? await remote.client.logout()
            throw error
        }
    }

    @discardableResult
    func installProton(_ remote: ProtonSession) throws -> ProtonSession? {
        let email = remote.email
        let existing = try account(email)
        guard existing == nil || existing?["kind"]?.text == "proton" else {
            throw ArchiveClient.Failure(message: "这个邮箱已使用其他类型添加")
        }
        // Reauthentication keeps the cursor and mail. A completed new login
        // replaces only this account's secret, after identity is known.
        let previous = protonSessions[email] as? ProtonSession
        let previousSecret = try credentials.read(ProtonSession.key(email))
        previous?.deactivate()
        var persisted = false
        do {
            try db().transaction {
                try db().run("INSERT OR IGNORE INTO accounts(email,added_at,kind) VALUES(?,?,'proton')", [.text(email), .int(now())])
                try remote.persistInitial()
                persisted = true
            }
        } catch {
            // A failed vault write leaves its previous value intact. Only
            // compensate if saving succeeded and the database then failed.
            if persisted {
                do { try credentials.save(ProtonSession.key(email), previousSecret ?? "") }
                catch {
                    protonSessions[email] = nil
                    throw CredentialPersistenceError.recoveryFailed
                }
            }
            previous?.reactivate()
            throw error
        }
        protonSessions[email] = remote
        trigger(email)
        announce()
        return previous
    }

    /// Drop live Proton children so the next sync sends `configure_network` again.
    /// Keychain sessions stay; this does not revoke them.
    public func resetProtonSessionsForNetworkChange() {
        var emails = Set(protonSessions.keys)
        for session in protonSessions.values {
            (session as? ProtonSession)?.deactivate()
        }
        protonSessions.removeAll()
        if store != nil, let rows = try? db().query("SELECT email FROM accounts WHERE kind='proton'") {
            for row in rows {
                if let email = row["email"]?.text { emails.insert(email) }
            }
        }
        for email in emails { trigger(email) }
    }

    func protonLabels(_ email: String) throws -> [ProtonLabel] {
        try db().query("SELECT * FROM account_labels WHERE account=? ORDER BY type,name", [.text(email)]).map {
            ProtonLabel(id: $0["id"]?.text ?? "", name: $0["name"]?.text ?? "", parent: $0["parent"]?.text ?? "", type: $0["type"]?.int ?? 1)
        }
    }

    private func checkProton(_ email: String, _ remote: any ProtonSyncRemote) throws {
        guard protonSessions[email] === remote, try account(email)?["kind"]?.text == "proton" else { throw CancellationError() }
    }

    /// Server first. A failed/ambiguous write leaves this message unread locally;
    /// opening it again retries the idempotent operation. No persistent write queue.
    func markProtonRead(_ email: String, ids: [String]) async throws {
        let remote: any ProtonSyncRemote
        if let active = protonSessions[email] { remote = active }
        else {
            let restored = try ProtonSession.fromKeychain(email)
            protonSessions[email] = restored
            do { try await restored.resume() }
            catch {
                if protonSessions[email] === restored {
                    restored.deactivate()
                    protonSessions[email] = nil
                }
                throw error
            }
            remote = restored
        }
        for id in Array(Set(ids)).sorted() {
            try Task.checkCancellation()
            try checkProton(email, remote)
            try await remote.markRead(id: id)
            try checkProton(email, remote)
            // Preserve every other label, including flags changed during await.
            do {
                let store = try db()
                try store.transaction {
                    guard let json = try store.query("SELECT labels FROM messages WHERE account=? AND id=? AND status!='deleted'",
                                                     [.text(email), .text(id)]).first?["labels"]?.text else {
                        throw ProtonHelperError.notFound
                    }
                    let labels = try JSONDecoder().decode([String].self, from: Data(json.utf8)).filter { $0 != "UNREAD" }
                    let seq = try nextSeq()
                    try store.run("UPDATE messages SET labels=?,unread=0,seq=? WHERE account=? AND id=?",
                                  [.text(labelsJSON(labels)), .int(seq), .text(email), .text(id)])
                }
            } catch {
                // Neither SQL nor decoding diagnostics may include mail data.
                throw ArchiveClient.Failure(message: "已读状态未保存，请刷新或重试")
            }
            announce()
        }
    }

    func syncProton(_ email: String) async -> Double {
        var attempted: (any ProtonSyncRemote)?
        do {
            let remote: any ProtonSyncRemote
            if let active = protonSessions[email] { remote = active; attempted = active }
            else {
                let restored = try ProtonSession.fromKeychain(email)
                // Register before awaiting so remove/re-login can deactivate it.
                protonSessions[email] = restored
                attempted = restored
                try await restored.resume()
                try checkProton(email, restored)
                remote = restored
            }
            try await pullProton(email, remote: remote)
            try checkProton(email, remote)
            try db().run("UPDATE accounts SET last_sync=?,last_error=NULL,last_error_kind=NULL,total=(SELECT count(*) FROM messages WHERE account=? AND status!='deleted') WHERE email=?",
                         [.int(now()), .text(email), .text(email)])
            let done = try account(email)?["backfill_done"]?.int == 1
            return done ? pollSeconds : 2
        } catch is CancellationError { return pollSeconds }
        catch {
            if let attempted, protonSessions[email] !== attempted { return pollSeconds }
            // Never save SDK, SQL or decoding diagnostics, which may carry content.
            let safe = (error as? CredentialPersistenceError)?.localizedDescription
                ?? (error as? ProtonHelperError)?.protonSyncMessage()
                ?? (error as? ProtonProxyConfigurationError)?.localizedDescription
                ?? "Proton 同步未完成，将重试"
            setError(email, safe, kind: Self.syncErrorKind(error))
            if error is CredentialPersistenceError {
                (protonSessions[email] as? ProtonSession)?.deactivate()
                protonSessions[email] = nil
                announce()
            } else if let code = error as? ProtonHelperError, [.credentials, .notAuthenticated, .sessionMissing, .transport, .timeout, .key, .keyMissing, .keyFormat, .keyDecryption].contains(code) {
                (protonSessions[email] as? ProtonSession)?.deactivate()
                protonSessions[email] = nil
            }
            return 120
        }
    }

    func pullProton(_ email: String, remote: any ProtonSyncRemote) async throws {
        try checkProton(email, remote)
        let labels = try await remote.labels()
        try checkProton(email, remote)
        let s = try db()
        let previousLabels = try protonLabels(email)
        let labelsChanged = previousLabels.sorted { ($0.type, $0.name, $0.id) < ($1.type, $1.name, $1.id) } != labels.sorted { ($0.type, $0.name, $0.id) < ($1.type, $1.name, $1.id) }
        try s.transaction {
            if labelsChanged { _ = try nextSeq() }
            try s.run("DELETE FROM account_labels WHERE account=?", [.text(email)])
            for label in labels {
                try s.run("INSERT INTO account_labels VALUES(?,?,?,?,?)", [.text(email), .text(label.id), .text(label.name), .text(label.parent), .int(label.type)])
            }
        }
        guard let acct = try account(email) else { throw CancellationError() }
        var cursor = acct["history_id"]?.text
        if cursor == nil {
            let latest = try await remote.latest()
            try checkProton(email, remote)
            guard !latest.isEmpty else { throw ProtonHelperError.protocolViolation }
            try beginProtonSnapshot(email, cursor: latest)
            cursor = latest
        }
        if try account(email)?["backfill_done"]?.int != 1 {
            let after = try account(email)?["page_token"]?.text ?? ""
            let ids = try await remote.snapshot(after: after)
            try checkProton(email, remote)
            guard Set(ids).count == ids.count, !ids.contains(after) else { throw ProtonHelperError.protocolViolation }
            for id in ids {
                try await fetchProton(email, id: id, remote: remote)
                try s.run("INSERT OR IGNORE INTO proton_snapshot VALUES(?,?)", [.text(email), .text(id)])
            }
            try checkProton(email, remote)
            if let last = ids.last {
                // Paging by stable ID, never a shifting page offset. A crash can
                // replay the page safely; no cursor advances ahead of a body.
                try s.run("UPDATE accounts SET page_token=? WHERE email=?", [.text(last), .text(email)])
                return
            }
            try s.transaction {
                let seq = try nextSeq()
                try s.run("UPDATE messages SET status='deleted',seq=? WHERE account=? AND id NOT IN (SELECT id FROM proton_snapshot WHERE account=?)",
                          [.int(seq), .text(email), .text(email)])
                try s.run("UPDATE accounts SET backfill_done=1,page_token=NULL WHERE email=?", [.text(email)])
                try s.run("DELETE FROM proton_snapshot WHERE account=?", [.text(email)])
            }
        }
        // Bound work per poll. More pages resume on the next poll from the last
        // committed event cursor, including after a process crash or network loss.
        for _ in 0..<5 {
            let page: ProtonEventPage
            do { page = try await remote.events(cursor: cursor!) }
            catch let error as ProtonHelperError where error == .cursorExpired {
                let latest = try await remote.latest()
                try checkProton(email, remote)
                try beginProtonSnapshot(email, cursor: latest)
                return
            }
            try checkProton(email, remote)
            guard !page.cursor.isEmpty, !page.more || page.cursor != cursor else { throw ProtonHelperError.protocolViolation }
            if page.reset {
                let latest = try await remote.latest()
                try checkProton(email, remote)
                try beginProtonSnapshot(email, cursor: latest)
                return
            }
            // Fetch current metadata instead of applying possibly partial flag
            // events. Coalescing preserves the last deletion/create for each ID.
            var changes: [String: Bool] = [:]
            for change in page.changes { changes[change.id] = change.deleted }
            for (id, deleted) in changes.sorted(by: { $0.key < $1.key }) {
                if deleted { try deleteProtonMessage(email, id) }
                else { try await fetchProton(email, id: id, remote: remote) }
            }
            try checkProton(email, remote)
            try s.run("UPDATE accounts SET history_id=? WHERE email=?", [.text(page.cursor), .text(email)])
            cursor = page.cursor
            if !page.more { return }
        }
        trigger(email)
    }

    private func beginProtonSnapshot(_ email: String, cursor: String) throws {
        guard !cursor.isEmpty else { throw ProtonHelperError.protocolViolation }
        let s = try db()
        try s.transaction {
            try s.run("DELETE FROM proton_snapshot WHERE account=?", [.text(email)])
            try s.run("UPDATE accounts SET history_id=?,page_token=NULL,backfill_done=0 WHERE email=?", [.text(cursor), .text(email)])
        }
    }

    private func deleteProtonMessage(_ email: String, _ id: String) throws {
        let seq = try nextSeq()
        try db().run("UPDATE messages SET status='deleted',seq=? WHERE account=? AND id=?", [.int(seq), .text(email), .text(id)])
    }

    private func fetchProton(_ email: String, id: String, remote: any ProtonSyncRemote) async throws {
        do {
            let startedAt = try currentSeq()
            let meta = try await remote.metadata(id: id)
            let body = try await remote.decrypt(id: id)
            try checkProton(email, remote)
            guard meta.id == id else { throw ProtonHelperError.protocolViolation }
            var labels = meta.mappedLabels
            // A fetch started before an acknowledged mark-read may still carry
            // old unread metadata. A later fetch/event remains authoritative.
            if meta.unread,
               let row = try db().query("SELECT unread,seq FROM messages WHERE account=? AND id=?", [.text(email), .text(id)]).first,
               row["unread"]?.int == 0, (row["seq"]?.int ?? 0) > startedAt {
                labels.removeAll { $0 == "UNREAD" }
            }
            let mime = body.mimeType.lowercased()
            let html: String
            let text: String
            let attachments: [(String, String, String, Int, String)]
            let inlineImages: [MailInlineImage]
            if mime.hasPrefix("multipart/") || mime == "message/rfc822" {
                // PGP/MIME decrypts to a MIME entity with its own headers.
                let parsed = MIME.parse(Data(body.body.utf8))
                html = parsed.html
                text = parsed.text.isEmpty ? Detect.stripTags(html) : parsed.text
                attachments = parsed.attachments.enumerated().map { (String($0.offset), $0.element.name, $0.element.mime, $0.element.size, "") }
                inlineImages = parsed.inlineImages
            } else {
                html = mime.hasPrefix("text/html") ? body.body : ""
                text = html.isEmpty ? body.body : Detect.stripTags(html)
                attachments = []
                inlineImages = []
            }
            try save(Draft(account: email, id: id, threadID: nil, date: meta.time * 1000, subject: meta.subject,
                           name: meta.sender_name, address: meta.sender_email, to: meta.toHeader,
                           snippet: String(text.prefix(200)), labels: labels, attachments: attachments,
                           inlineImages: inlineImages, size: meta.size,
                           html: html, text: text, headers: [:], signatureStatus: body.signatureStatus))
        } catch ProtonHelperError.notFound {
            try checkProton(email, remote)
            try deleteProtonMessage(email, id)
        }
    }
}
