import Foundation

/// One list row the user can see. Subject and snippet are the only fields that may be sent.
public struct ListTranslationRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let accountID: String
    public let subject: String
    public let snippet: String

    public init(id: String, accountID: String, subject: String, snippet: String) {
        self.id = id
        self.accountID = accountID
        self.subject = subject
        self.snippet = snippet
    }
}

/// Vertical span of a row in the list's viewport coordinate space.
public struct ListRowFrame: Sendable, Equatable, Identifiable {
    public let id: String
    public let minY: Double
    public let maxY: Double

    public init(id: String, minY: Double, maxY: Double) {
        self.id = id
        self.minY = minY
        self.maxY = maxY
    }
}

public enum ListViewport {
    /// A readable row has at least half of its height inside the viewport.
    /// Pre-rendered rows and slivers at either edge do not count toward confirmation.
    public static func overlapsViewport(_ frame: ListRowFrame, viewportMinY: Double, viewportMaxY: Double) -> Bool {
        guard frame.minY.isFinite, frame.maxY.isFinite, viewportMinY.isFinite, viewportMaxY.isFinite,
              frame.maxY > frame.minY, viewportMaxY > viewportMinY else { return false }
        let overlap = min(frame.maxY, viewportMaxY) - max(frame.minY, viewportMinY)
        return overlap > 0 && overlap >= (frame.maxY - frame.minY) / 2
    }

    /// True when an edge lies on the viewport boundary and the row does not overlap it.
    public static func touchesViewportBoundary(_ frame: ListRowFrame, viewportMinY: Double, viewportMaxY: Double) -> Bool {
        guard frame.maxY > frame.minY, viewportMaxY > viewportMinY else { return false }
        let touches = frame.minY == viewportMaxY || frame.maxY == viewportMinY
        return touches && !overlapsViewport(frame, viewportMinY: viewportMinY, viewportMaxY: viewportMaxY)
    }

    public static func visibleIDs(_ frames: [ListRowFrame], viewportMinY: Double, viewportMaxY: Double) -> [String] {
        guard viewportMaxY > viewportMinY else { return [] }
        var seen = Set<String>()
        return frames
            .filter { overlapsViewport($0, viewportMinY: viewportMinY, viewportMaxY: viewportMaxY) }
            .sorted { lhs, rhs in
                if lhs.minY != rhs.minY { return lhs.minY < rhs.minY }
                return lhs.id < rhs.id
            }
            .compactMap { frame in
                guard seen.insert(frame.id).inserted else { return nil }
                return frame.id
            }
    }

    /// Keep viewport order. Ids that are not in the current list are dropped.
    public static func rows(ids: [String], candidates: [ListTranslationRow]) -> [ListTranslationRow] {
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return ids.compactMap { id in
            guard seen.insert(id).inserted, let row = byID[id] else { return nil }
            return row
        }
    }
}

/// Display copy for one row. `sourceHash` binds it to the subject and snippet it was made from.
public struct ListRowTranslation: Sendable, Equatable {
    public let subject: String
    public let snippet: String
    public let sourceHash: String

    public init(subject: String, snippet: String, sourceHash: String) {
        self.subject = subject
        self.snippet = snippet
        self.sourceHash = sourceHash
    }
}

public struct ListTranslationSkip: Sendable, Equatable {
    public let mailID: String
    public let accountID: String
    public let permission: TranslationPermission

    public init(mailID: String, accountID: String, permission: TranslationPermission) {
        self.mailID = mailID
        self.accountID = accountID
        self.permission = permission
    }
}

public struct ListBatchOutcome: Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        case completed
        case cancelled
        case failed
        case empty
    }

    public var status: Status
    public var translations: [String: ListRowTranslation]
    public var skipped: [ListTranslationSkip]
    public var requestCount: Int
    public var failure: TranslationError?

    public init(status: Status, translations: [String: ListRowTranslation] = [:], skipped: [ListTranslationSkip] = [],
                requestCount: Int = 0, failure: TranslationError? = nil) {
        self.status = status
        self.translations = translations
        self.skipped = skipped
        self.requestCount = requestCount
        self.failure = failure
    }
}

/// List previews use their own cache mail id so a write cannot delete the whole-mail translation.
public enum ListTranslationCache {
    public static let mailIDPrefix = "list-preview:"
    /// List-only contract: row isolation / exact quantities / mixed-script language policy.
    public static let strategyVersion = "row-v2:quantities-v9:language-v2"

    public static func cacheMailID(_ mailID: String) -> String { mailIDPrefix + mailID }

    public static func sourceHash(subject: String, snippet: String) -> String {
        TranslationCacheKey.sourceHash(subject: strategyVersion + "\n" + subject, body: snippet, isHTML: false)
    }

    public static func key(row: ListTranslationRow, configuration: TranslationConfig) -> TranslationCacheKey {
        TranslationCacheKey(accountID: row.accountID, mailID: cacheMailID(row.id),
            bodyHash: sourceHash(subject: row.subject, snippet: row.snippet), configuration: configuration)
    }
}

/// Production uses the keychain and shared cache. A regression process can install a stand-in first.
public struct ListTranslationSession: Sendable {
    public var credentialConfigured: @Sendable () -> Bool
    public var makeTranslator: @Sendable (TranslationConfig) -> any SegmentTranslator
    public var cache: any TranslationCache

    public init(credentialConfigured: @escaping @Sendable () -> Bool,
                makeTranslator: @escaping @Sendable (TranslationConfig) -> any SegmentTranslator,
                cache: any TranslationCache) {
        self.credentialConfigured = credentialConfigured
        self.makeTranslator = makeTranslator
        self.cache = cache
    }

    public static func production() -> ListTranslationSession {
        ListTranslationSession(
            credentialConfigured: { ((try? KeychainKeyStore().apiKey()) ?? nil)?.isEmpty == false },
            makeTranslator: { OpenAICompatibleTranslator(config: $0, keyStore: KeychainKeyStore()) },
            cache: SQLiteTranslationCache.shared)
    }
}

public enum ListTranslationDisplay {
    /// Stale cache (the subject or snippet changed) stays off the row. The stored mail is unchanged.
    public static func text(subject: String, snippet: String, translation: ListRowTranslation?) -> (subject: String, snippet: String, translated: Bool) {
        guard let translation, translation.sourceHash == ListTranslationCache.sourceHash(subject: subject, snippet: snippet) else {
            return (subject, snippet, false)
        }
        return (translation.subject, translation.snippet, true)
    }
}

/// Closed diagnostic vocabulary: no caller-provided text or error descriptions enter logs.
enum ListTranslationStage: String { case cacheRead = "cache_read", preflight, transport, decode, validate, cacheWrite = "cache_write" }
enum ListTranslationReason: String {
    case cacheReadFailed = "cache_read_failed"
    case sourceQuantityUncertain = "source_quantity_uncertain"
    case translatorNotConfigured = "translator_not_configured"
    case rateLimitedAborted = "rate_limited_aborted"
    case transportRetriesExhausted = "transport_retries_exhausted"
    case httpErrorNonRetryable = "http_error_non_retryable"
    case responseSchemaInvalid = "response_schema_invalid"
    case responseIDMismatch = "response_id_mismatch"
    case translatedFieldBlank = "translated_field_blank"
    case quantityMismatch = "quantity_mismatch"
    case translatedQuantityUncertain = "translated_quantity_uncertain"
    case cacheWriteFailed = "cache_write_failed"
}

/// Each request contains only one mail's eligible fields. Successful rows commit independently.
/// `isCurrent` binds the run to the caller's generation; `isRowCurrent` binds each row to its source.
@MainActor
public struct ListBatchTranslator {
    public let concurrency: Int
    public let maxRetries: Int
    private let log: any TranslationLogging
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(concurrency: Int = 4, maxRetries: Int = 2,
                log: any TranslationLogging = TranslationOSLog(),
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
                    try await Task.sleep(for: .seconds($0))
                }) {
        self.concurrency = min(4, max(1, concurrency))
        self.maxRetries = min(2, max(0, maxRetries))
        self.sleep = sleep
        self.log = log
    }

    public func run(
        rows: [ListTranslationRow],
        policy: any TranslationPolicy,
        configuration: TranslationConfig,
        cache: any TranslationCache,
        translator: any SegmentTranslator,
        confirm: @escaping @MainActor (_ sending: Int, _ skipped: Int) async -> Bool,
        isCurrent: (@MainActor () -> Bool)? = nil,
        isRowCurrent: (@MainActor (ListTranslationRow) -> Bool)? = nil,
        onCacheHit: (@MainActor (ListTranslationRow, ListRowTranslation) -> Void)? = nil
    ) async -> ListBatchOutcome {
        func current(_ row: ListTranslationRow) -> Bool {
            !Task.isCancelled && isCurrent?() != false && isRowCurrent?(row) != false
        }
        var skipped: [ListTranslationSkip] = []
        var pending: [PendingRow] = []
        var translations: [String: ListRowTranslation] = [:]
        var seen = Set<String>()
        var failure: TranslationError?
        var nextID = 1
        var summary = PreparationSummary(visible: Set(rows.map(\.id)).count)
        do {
            defer { log.info(summary.line) }
            for row in rows {
                guard seen.insert(row.id).inserted else { continue }
                guard current(row) else { continue }
                let permission = policy.permission(forAccount: row.accountID)
                guard permission == .allowed else {
                    summary.permissionSkipped += 1
                    skipped.append(ListTranslationSkip(mailID: row.id, accountID: row.accountID, permission: permission))
                    continue
                }
                var segments: [TranslationSegment] = []
                let subjectID = TranslationLanguage.shouldTranslate(row.subject) ? nextID : nil
                if let subjectID { segments.append(.init(id: subjectID, text: row.subject)); nextID += 1 }
                let snippetID = TranslationLanguage.shouldTranslate(row.snippet) ? nextID : nil
                if let snippetID { segments.append(.init(id: snippetID, text: row.snippet)); nextID += 1 }
                guard !segments.isEmpty else { summary.languageSkipped += 1; continue }
                let key = ListTranslationCache.key(row: row, configuration: configuration)
                do {
                    let hit = try await cache.get(key)
                    guard current(row) else { continue }
                    if let hit {
                        let value = ListRowTranslation(subject: hit.subject, snippet: hit.body, sourceHash: key.bodyHash)
                        translations[row.id] = value
                        summary.cached += 1
                        // Synchronous MainActor delivery: do not wait for confirmation or network work.
                        onCacheHit?(row, value)
                    } else {
                        // Pure source validation precedes both confirmation and ticket allocation.
                        guard ListTranslationQuantities.matches(source: row.subject, translation: row.subject),
                              ListTranslationQuantities.matches(source: row.snippet, translation: row.snippet) else {
                            summary.preflightRejected += 1
                            record(.preflight, .sourceQuantityUncertain)
                            failure = .misaligned
                            continue
                        }
                        // All tickets precede ALL requests. A clear/purge must also invalidate queued rows.
                        let ticket = try await cache.begin(key)
                        pending.append(PendingRow(row: row, rowToken: UUID(), key: key, ticket: ticket,
                                                  segments: segments, subjectID: subjectID, snippetID: snippetID))
                    }
                } catch is CancellationError {
                    return .init(status: .cancelled, skipped: skipped)
                } catch {
                    summary.cacheFailed += 1
                    record(.cacheRead, .cacheReadFailed)
                    failure = .network("缓存读取失败")
                }
            }
            guard !Task.isCancelled, isCurrent?() != false else { return .init(status: .cancelled, skipped: skipped) }
            pending.removeAll { !current($0.row) }
            summary.pending = pending.count
        }
        if !pending.isEmpty {
            let accepted = await confirm(pending.count, skipped.count)
            guard !Task.isCancelled, isCurrent?() != false else { return .init(status: .cancelled, skipped: skipped) }
            guard accepted else {
                translations = translations.filter { id, _ in rows.first(where: { $0.id == id }).map(current) == true }
                return .init(status: .cancelled, translations: translations, skipped: skipped)
            }
        }
        var requestCount = 0
        var cancelled = false
        await withTaskGroup(of: RowResponse.self) { group in
            var next = 0
            func enqueue() {
                guard next < pending.count else { return }
                let item = pending[next]; next += 1
                group.addTask { @MainActor in
                    await translateRow(item, translator: translator, current: { current(item.row) })
                }
            }
            for _ in 0..<min(concurrency, pending.count) { enqueue() }
            while let response = await group.next() {
                requestCount += response.requestCount
                let item = response.item
                if response.cancelled { cancelled = true }
                if let error = response.failure { failure = error }
                if let value = response.value, response.rowToken == item.rowToken,
                   value.sourceHash == item.key.bodyHash, current(item.row) {
                    do {
                        // One atomic row commit, retaining ticket invalidation and cancellation guards.
                        try await cache.putAll([(CachedTranslation(subject: value.subject, body: value.snippet), item.ticket)], validated: true)
                        if current(item.row) { translations[item.row.id] = value }
                    } catch is CancellationError {
                        cancelled = true
                    } catch {
                        record(.cacheWrite, .cacheWriteFailed)
                        failure = .network("缓存写入失败或已失效")
                    }
                }
                if Task.isCancelled || isCurrent?() == false {
                    cancelled = true
                    group.cancelAll()
                } else { enqueue() }
            }
        }
        guard !Task.isCancelled, isCurrent?() != false else {
            return .init(status: .cancelled, skipped: skipped, requestCount: requestCount)
        }
        // Cache hits and earlier responses may have become stale while another row was in flight.
        translations = translations.filter { id, _ in rows.first(where: { $0.id == id }).map(current) == true }
        let status: ListBatchOutcome.Status = !translations.isEmpty ? .completed :
            (cancelled ? .cancelled : (failure != nil ? .failed : .empty))
        return .init(status: status, translations: translations, skipped: skipped,
                     requestCount: requestCount, failure: failure)
    }

    /// A closed, exhaustive partition of unique visible rows. No content or identifiers.
    private struct PreparationSummary {
        var visible: Int
        var cached = 0
        var languageSkipped = 0
        var permissionSkipped = 0
        var preflightRejected = 0
        var cacheFailed = 0
        var pending = 0
        var line: String {
            let invalidated = visible - cached - languageSkipped - permissionSkipped - preflightRejected - cacheFailed - pending
            return "list_translation_prepare visible=\(visible) cached=\(cached) lang_skipped=\(languageSkipped) perm_skipped=\(permissionSkipped) preflight_rejected=\(preflightRejected) cache_failed=\(cacheFailed) invalidated=\(invalidated) pending=\(pending)"
        }
    }

    private func translateRow(_ item: PendingRow, translator: any SegmentTranslator,
                              current: @MainActor () -> Bool) async -> RowResponse {
        var response = RowResponse(item: item, rowToken: item.rowToken)
        for attempt in 0...maxRetries {
            guard current() else { response.cancelled = true; return response }
            do {
                response.requestCount += 1
                let translated = try await translator.translate(item.segments)
                try Task.checkCancellation()
                guard current() else { throw CancellationError() }
                let byID = Dictionary(translated.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
                guard translated.count == item.segments.count, byID.count == translated.count,
                      Set(byID.keys) == Set(item.segments.map(\.id)) else {
                    record(.decode, .responseIDMismatch, attempt: attempt + 1)
                    response.failure = .misaligned; return response
                }
                for source in item.segments {
                    let text = byID[source.id]!
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        record(.validate, .translatedFieldBlank, attempt: attempt + 1)
                        response.failure = .misaligned; return response
                    }
                    let comparison = ListTranslationQuantities.comparison(source: source.text, translation: text)
                    guard comparison == .equal else {
                        let reason: ListTranslationReason = comparison == .translationUncertain ? .translatedQuantityUncertain : .quantityMismatch
                        record(.validate, reason, attempt: attempt + 1)
                        response.failure = .misaligned; return response
                    }
                }
                response.value = .init(subject: item.subjectID.flatMap { byID[$0] } ?? item.row.subject,
                                       snippet: item.snippetID.flatMap { byID[$0] } ?? item.row.snippet,
                                       sourceHash: item.key.bodyHash)
                return response
            } catch is CancellationError {
                response.cancelled = true; return response
            } catch {
                let error = (error as? TranslationError) ?? .network("请求失败")
                if error == .cancelled { response.cancelled = true; return response }
                guard attempt < maxRetries, let delay = retryDelay(error, attempt: attempt) else {
                    recordFailure(error, attempt: attempt + 1)
                    response.failure = error; return response
                }
                do { try await sleep(delay) }
                catch { response.cancelled = true; return response }
            }
        }
        return response
    }

    private func record(_ stage: ListTranslationStage, _ reason: ListTranslationReason,
                        attempt: Int = 0, httpStatus: Int? = nil) {
        var line = "list_translation stage=\(stage.rawValue) reason=\(reason.rawValue) attempt=\(attempt)"
        if let httpStatus { line += " http_status=\(httpStatus)" }
        log.error(line)
    }

    private func recordFailure(_ error: TranslationError, attempt: Int) {
        switch error {
        case .notConfigured, .invalidBaseURL: record(.transport, .translatorNotConfigured, attempt: attempt)
        case .invalidResponse: record(.decode, .responseSchemaInvalid, attempt: attempt)
        case .misaligned: record(.decode, .responseIDMismatch, attempt: attempt)
        case .rateLimited: record(.transport, .rateLimitedAborted, attempt: attempt, httpStatus: 429)
        case .http(let status, _):
            let reason: ListTranslationReason = status == 429 ? .rateLimitedAborted :
                ((500...599).contains(status) ? .transportRetriesExhausted : .httpErrorNonRetryable)
            record(.transport, reason, attempt: attempt, httpStatus: status)
        default: record(.transport, .transportRetriesExhausted, attempt: attempt)
        }
    }

    private func retryDelay(_ error: TranslationError, attempt: Int) -> TimeInterval? {
        let exponential = pow(2, Double(attempt))
        switch error {
        case .rateLimited(let retryAfter):
            // Do not retry earlier than Retry-After. An excessive server delay abandons this row.
            guard let retryAfter else { return exponential }
            return retryAfter.isFinite && retryAfter >= 0 && retryAfter <= 60 ? max(exponential, retryAfter) : nil
        case .timeout, .network: return exponential
        case .http(let status, _) where status == 429 || (500...599).contains(status): return exponential
        default: return nil
        }
    }
}

private struct PendingRow: Sendable {
    let row: ListTranslationRow
    let rowToken: UUID
    let key: TranslationCacheKey
    let ticket: SQLiteTranslationCache.Ticket
    let segments: [TranslationSegment]
    let subjectID: Int?
    let snippetID: Int?
}

private struct RowResponse: Sendable {
    let item: PendingRow
    let rowToken: UUID
    var requestCount = 0
    var value: ListRowTranslation?
    var failure: TranslationError?
    var cancelled = false
}
