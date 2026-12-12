import XCTest
@testable import PigiCore

@MainActor
final class SyntheticTranslationTests: SyntheticPreferencesTestCase {
    private let config = TranslationConfig(enabled: true, baseURL: "https://synthetic.invalid/v1", model: "synthetic")
    private let policy = SyntheticPolicy()

    private func row(_ id: String, _ subject: String = "Hello", _ snippet: String = "Please reply", account: String = "a.invalid") -> ListTranslationRow {
        .init(id: id, accountID: account, subject: subject, snippet: snippet)
    }

    func testV9ReceiptPrefixesAndSafeSeparatorsCacheOnlyExactIdentifiers() async throws {
        let source = "Receipt #3141-5926-5358"
        let translations = ["收据 编号：3141-5926-5358", "收据 编号:3141-5926-5358",
                            "收据 编号 3141-5926-5358", "收据号 3141-5926-5358",
                            "收据号：3141-5926-5358", "订单号: 3141-5926-5358", "单号3141-5926-5358",
                            "收据 3141-5926-5358", "收据 #3141-5926-5358"]
        var pairs = translations.map { (source, $0) }
        pairs += [(source + ": payment", "收据 编号：3141-5926-5358：已付款"),
                  (source + " : payment", "收据号 3141-5926-5358 : 已付款"),
                  (source + " / #2718-2818-2845", "收据 3141-5926-5358 / 2718-2818-2845"),
                  (source + " / #2718-2818-2845: payment", "订单号3141-5926-5358 / 单号：2718-2818-2845：已付款")]
        for (index, pair) in pairs.enumerated() {
            let mutations = [pair.1, pair.1.replacingOccurrences(of: "5358", with: "5359")]
                + (pair.1.contains("2845") ? [pair.1.replacingOccurrences(of: "2845", with: "2846")] : [])
            for (variant, translated) in mutations.enumerated() {
                let item = row("receipt-\(index)", pair.0, "Please reply")
                let cache = SQLiteTranslationCache(path: ":memory:")
                let log = V6Log()
                let result = await ListBatchTranslator(log: log).run(rows: [item], policy: policy, configuration: config,
                    cache: cache, translator: SyntheticTranslator(replacements: [pair.0: translated]),
                    confirm: { sending, _ in XCTAssertEqual(sending, 1); return true })
                XCTAssertEqual(result.requestCount, 1, pair.0)
                XCTAssertEqual(result.translations[item.id]?.subject, variant == 0 ? translated : nil, translated)
                let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
                XCTAssertEqual(hit?.subject, variant == 0 ? translated : nil, translated)
                XCTAssertEqual(log.lines, variant == 0 ? [] : ["list_translation stage=validate reason=quantity_mismatch attempt=1"], translated)
            }
        }
    }

    func testV9IdentifierGrammarNeverExemptsOtherNotationOrChangesDigits() {
        for token in ["-1299.50", "01:30", "$199/year", "20-30", "20XYZ", "1.299",
                      "#3141-5926-5358-", "#3141-5926-5358/20kg", "#3141-5926-5358 / 20kg",
                      "#3141-5926-5358:01:30", "#3141-5926-5358: payment ⁿ",
                      "#3141-5926-5358: kg/s", "#3141-5926-5358 : 20", "#3141-5926-5358ⁿ"] {
            if ["-1299.50", "01:30", "$199/year"].contains(token) {
                XCTAssertTrue(ListTranslationQuantities.matches(source: token, translation: token), token)
            } else {
                XCTAssertFalse(ListTranslationQuantities.matches(source: token, translation: token), token)
            }
        }
        for translated in ["收据 3141-5926-5359", "收据 3141-5926-05358", "收据 ３１４１-5926-5358",
                           "收据 3141-5926-5358: -1299.50", "收据 3141-5926-5358 / 20"] {
            XCTAssertFalse(ListTranslationQuantities.matches(source: "Receipt #3141-5926-5358", translation: translated), translated)
        }
        XCTAssertFalse(ListTranslationQuantities.matches(source: "Amount -1299.50", translation: "金额 1299.50"))
        XCTAssertFalse(ListTranslationQuantities.matches(source: "At 01:30", translation: "在 01:31"))
        XCTAssertFalse(ListTranslationQuantities.matches(source: "$199/year", translation: "$199/month"))
    }

    func testV9CacheHitDeliveredBeforeConfirmationAndRetainedAfterDeclineWithNoRequests() async throws {
        let cached = row("cached-private-id", "Private cached subject", "Private cached snippet")
        let pending = row("pending-private-id", "Private pending subject", "Private pending snippet")
        let cache = SQLiteTranslationCache(path: ":memory:")
        let key = ListTranslationCache.key(row: cached, configuration: config)
        try await cache.put(CachedTranslation(subject: "已缓存主题", body: "已缓存摘要"), for: try await cache.begin(key), validated: true)
        let translator = SyntheticTranslator()
        var display: [String: ListRowTranslation] = [:]
        var confirmed = false
        let result = await ListBatchTranslator().run(rows: [cached, pending], policy: policy, configuration: config,
            cache: cache, translator: translator, confirm: { sending, skipped in
                confirmed = true
                XCTAssertEqual(sending, 1); XCTAssertEqual(skipped, 0)
                XCTAssertEqual(display[cached.id]?.subject, "已缓存主题")
                return false
            }, onCacheHit: { item, value in
                XCTAssertFalse(confirmed)
                display[item.id] = value
            })
        XCTAssertTrue(confirmed)
        XCTAssertEqual(result.status, .cancelled)
        XCTAssertEqual(result.translations, display)
        XCTAssertEqual(display[cached.id]?.snippet, "已缓存摘要")
        XCTAssertNil(display[pending.id])
        XCTAssertEqual(result.requestCount, 0)
        let calls = await translator.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testV9LateCacheHitCannotReachDisplayAfterCancellationViewOrSourceChange() async throws {
        for mode in 0..<3 {
            let item = row("late-cache", "Private subject", "Private snippet")
            let started = expectation(description: "cache read suspended")
            let cache = V9GatedCache(started: started)
            var generationCurrent = true
            var sourceCurrent = true
            var deliveries = 0
            let task = Task { @MainActor in
                await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config,
                    cache: cache, translator: SyntheticTranslator(), confirm: { _, _ in XCTFail("stale hit must not prompt"); return false },
                    isCurrent: { generationCurrent }, isRowCurrent: { _ in sourceCurrent },
                    onCacheHit: { _, _ in deliveries += 1 })
            }
            await fulfillment(of: [started], timeout: 2)
            if mode == 0 { task.cancel() }
            if mode == 1 { generationCurrent = false }
            if mode == 2 { sourceCurrent = false }
            await cache.resume()
            let result = await task.value
            XCTAssertEqual(deliveries, 0)
            XCTAssertTrue(result.translations.isEmpty)
            XCTAssertEqual(result.requestCount, 0)
        }
    }

    func testV9PreparationSummaryIsOneClosedNumericPartitionBeforeConfirmation() async throws {
        let cached = row("secret-id", "Secret subject", "Secret snippet", account: "secret@example.invalid")
        let cache = SQLiteTranslationCache(path: ":memory:")
        try await cache.put(CachedTranslation(subject: "保密译文", body: "保密摘要"),
            for: try await cache.begin(ListTranslationCache.key(row: cached, configuration: config)), validated: true)
        let log = V6Log()
        let rows = [cached, cached, row("language", "这是一封中文邮件，请查看附件并回复，谢谢。", "这是一封中文邮件，请查看附件并回复，谢谢。"), row("denied", account: "blocked.invalid"),
                    row("uncertain", "Weight 20XYZ"), row("pending")]
        _ = await ListBatchTranslator(log: log).run(rows: rows, policy: V9CountingPolicy(), configuration: config,
            cache: cache, translator: SyntheticTranslator(), confirm: { sending, skipped in
                XCTAssertEqual(sending, 1); XCTAssertEqual(skipped, 1)
                XCTAssertEqual(log.infoLines, ["list_translation_prepare visible=5 cached=1 lang_skipped=1 perm_skipped=1 preflight_rejected=1 cache_failed=0 invalidated=0 pending=1"])
                return false
            })
        XCTAssertEqual(log.infoLines.count, 1)
        let pattern = #"^list_translation_prepare visible=[0-9]+ cached=[0-9]+ lang_skipped=[0-9]+ perm_skipped=[0-9]+ preflight_rejected=[0-9]+ cache_failed=[0-9]+ invalidated=[0-9]+ pending=[0-9]+$"#
        XCTAssertNotNil(log.infoLines.first?.range(of: pattern, options: .regularExpression))
        for secret in [cached.id, cached.accountID, cached.subject, cached.snippet, "保密译文", "保密摘要"] {
            XCTAssertFalse((log.infoLines + log.lines).joined().contains(secret))
        }
        for fault in [V6CacheFault.get, .begin] {
            let failedLog = V6Log()
            _ = await ListBatchTranslator(log: failedLog).run(rows: [row("fault")], policy: policy, configuration: config,
                cache: V6FaultCache(fault: fault), translator: SyntheticTranslator(), confirm: { _, _ in XCTFail("failed cache must not prompt"); return false })
            XCTAssertEqual(failedLog.infoLines, ["list_translation_prepare visible=1 cached=0 lang_skipped=0 perm_skipped=0 preflight_rejected=0 cache_failed=1 invalidated=0 pending=0"])
        }
    }

    func testV9DoesNotReuseV8ListCacheAndLeavesWholeMailAlone() async throws {
        let item = row("v9-version", "Receipt #3141-5926-5358", "Please reply")
        XCTAssertEqual(ListTranslationCache.strategyVersion, "row-v2:quantities-v9:language-v2")
        let hash = TranslationCacheKey.sourceHash(subject: "row-v2:quantities-v8:language-v2\n" + item.subject, body: item.snippet, isHTML: false)
        let oldKey = TranslationCacheKey(accountID: item.accountID, mailID: ListTranslationCache.cacheMailID(item.id), bodyHash: hash, configuration: config)
        let wholeKey = TranslationCacheKey(accountID: item.accountID, mailID: item.id, bodyHash: hash, configuration: config)
        let cache = SQLiteTranslationCache(path: ":memory:")
        let old = CachedTranslation(subject: "legacy", body: "legacy")
        for key in [oldKey, wholeKey] { try await cache.put(old, for: try await cache.begin(key), validated: true) }
        let result = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config, cache: cache,
            translator: SyntheticTranslator(replacements: [item.subject: "收据 3141-5926-5358"]), confirm: { sending, _ in XCTAssertEqual(sending, 1); return true },
            onCacheHit: { _, _ in XCTFail("v8 entry must miss") })
        XCTAssertEqual(result.requestCount, 1)
        XCTAssertEqual(result.translations[item.id]?.subject, "收据 3141-5926-5358")
        let whole = try await cache.get(wholeKey)
        XCTAssertEqual(whole, old)
    }

    private var v8Pairs: [(String, String, String)] { [
        ("Join for $199/year", "199美元/年", "299美元/年"),
        ("Join for $199/year", "每年199美元", "199美元/月"),
        ("Join for $19/month", "每月19美元", "每年19美元"),
        ("Join for EUR 12/week", "12欧元/周", "12美元/周"),
        ("Join for £2/day", "每天2英镑", "每天3英镑"),
        ("Join for $199.50/year", "每年199.50美元", "每年199.99美元"),
        ("Join for -$199/year", "每年-199美元", "每年199美元"),
        ("Flat Rate CDN 1M", "固定费率 CDN 1M", "固定费率 CDN 2M"),
        ("Plan 10K", "套餐 10K", "套餐 10M"),
        ("Plan 2B", "套餐 2B", "套餐 3B"),
        ("Dec 8, 2026–Jan 7, 2027", "2026年12月8日至2027年1月7日", "2026年12月8日至2027年1月8日"),
        ("Dec 8, 2026—Jan 7, 2027", "2026年12月8日–2027年1月7日", "2026年12月8日–2028年1月7日"),
        ("December 8, 2026 – January 7, 2027", "2026年12月8日—2027年1月7日", "2027年1月7日—2026年12月8日"),
        ("Notice on Dec 8, 2026", "2026年12月8日的通知", "2027年12月8日的通知"),
        ("Receipt #2079-9…", "收据 编号2079-9…", "收据 编号2079-8…"),
        ("Receipt #2079-9...", "收据 #2079-9…", "收据 #2078-9…"),
        ("Failed in 29", "在29失败", "在30失败"),
        ("Failed in 29…", "在29失败…", "在30失败…"),
    ] }

    func testV8NormalCompositePairsReachValidationAndCacheOnlyExactValues() async throws {
        for (index, pair) in v8Pairs.enumerated() {
            XCTAssertEqual(ListTranslationQuantities.comparison(source: pair.0, translation: pair.0), .equal, pair.0)
            for (translated, accepted) in [(pair.1, true), (pair.2, false)] {
                let item = row("v8-\(index)", pair.0, "Please reply")
                let cache = SQLiteTranslationCache(path: ":memory:")
                let log = V6Log()
                let result = await ListBatchTranslator(log: log).run(rows: [item], policy: policy, configuration: config,
                    cache: cache, translator: SyntheticTranslator(replacements: [pair.0: translated]),
                    confirm: { sending, skipped in XCTAssertEqual(sending, 1); XCTAssertEqual(skipped, 0); return true })
                XCTAssertEqual(result.requestCount, 1, pair.0)
                XCTAssertEqual(result.translations[item.id]?.subject, accepted ? translated : nil, "\(pair.0) -> \(translated)")
                let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
                XCTAssertEqual(hit?.subject, accepted ? translated : nil, pair.0)
                XCTAssertEqual(log.lines, accepted ? [] : ["list_translation stage=validate reason=quantity_mismatch attempt=1"], pair.0)
            }
        }
    }

    func testV8CompositeGrammarsDoNotDiscardUnitsSignsOrNotation() {
        XCTAssertEqual(ListTranslationQuantities.comparison(source: "Weight 20K", translation: "重量20"), .mismatch)
        for token in ["$199/year/s", "$199/year ⁿ", "$199/yearkg", "$199/year磅", "$199/year²",
                      "20M/s", "20M ⁿ", "20KXYZ", "20Bkg", "#2079-9…kg", "#2079-9...ⁿ",
                      "Dec 8, 2026–Jan 7, 2027 ⁿ", "Dec 8, 2026–Jan 7, 2027kg"] {
            XCTAssertEqual(ListTranslationQuantities.comparison(source: token, translation: token), .sourceUncertain, token)
        }
        for (source, translated) in [("Join for $199/year", "199/年"), ("Join for $199/year", "199美元"),
                                     ("Join for $199/year", "每年199日元"), ("Join for $199/year", "每年-199美元"),
                                     ("Flat Rate CDN 1M", "固定费率 CDN 1"), ("Flat Rate CDN 1M", "固定费率 CDN 1B"),
                                     ("Receipt #2079-9…", "收据 #2079-99…")] {
            XCTAssertFalse(ListTranslationQuantities.matches(source: source, translation: translated), source)
        }
    }

    func testV8FourVisibleNormalForeignRowsAllCountInConfirmation() async throws {
        let pairs = [v8Pairs[0], v8Pairs[7], v8Pairs[10], ("Please review this report", "请审阅报告", "")]
        let rows = pairs.enumerated().map { row("visible-\($0.offset)", $0.element.0, "Please reply") }
        let frames = rows.enumerated().map { ListRowFrame(id: $0.element.id, minY: Double($0.offset * 100), maxY: Double(($0.offset + 1) * 100)) }
            + [ListRowFrame(id: "sliver", minY: 399.9, maxY: 499.9), ListRowFrame(id: "49percent", minY: -51, maxY: 49)]
        let ids = ListViewport.visibleIDs(frames, viewportMinY: 0, viewportMaxY: 400)
        XCTAssertEqual(ids, rows.map(\.id))
        var promptCalls = 0
        let result = await ListBatchTranslator().run(rows: ListViewport.rows(ids: ids, candidates: rows), policy: policy,
            configuration: config, cache: SQLiteTranslationCache(path: ":memory:"),
            translator: SyntheticTranslator(replacements: Dictionary(uniqueKeysWithValues: pairs.map { ($0.0, $0.1) })),
            confirm: { sending, skipped in promptCalls += 1; XCTAssertEqual(sending, 4); XCTAssertEqual(skipped, 0); return true })
        XCTAssertEqual(promptCalls, 1)
        XCTAssertEqual(result.requestCount, 4)
        XCTAssertEqual(result.translations.count, 4)
    }

    func testV8DoesNotReuseV7ListCacheAndLeavesWholeMailAlone() async throws {
        let item = row("v8-version", "Join for $199/year", "Please reply")
        XCTAssertEqual(ListTranslationCache.strategyVersion, "row-v2:quantities-v9:language-v2")
        let hash = TranslationCacheKey.sourceHash(subject: "row-v2:quantities-v7:language-v2\n" + item.subject, body: item.snippet, isHTML: false)
        let oldKey = TranslationCacheKey(accountID: item.accountID, mailID: ListTranslationCache.cacheMailID(item.id), bodyHash: hash, configuration: config)
        let wholeKey = TranslationCacheKey(accountID: item.accountID, mailID: item.id, bodyHash: hash, configuration: config)
        let cache = SQLiteTranslationCache(path: ":memory:")
        let old = CachedTranslation(subject: "legacy", body: "legacy")
        for key in [oldKey, wholeKey] { try await cache.put(old, for: try await cache.begin(key), validated: true) }
        let result = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config, cache: cache,
            translator: SyntheticTranslator(replacements: [item.subject: "每年199美元"]), confirm: { sending, _ in XCTAssertEqual(sending, 1); return true })
        XCTAssertEqual(result.requestCount, 1)
        XCTAssertEqual(result.translations[item.id]?.subject, "每年199美元")
        let whole = try await cache.get(wholeKey)
        XCTAssertEqual(whole, old)
    }

    func testMixedScriptPositiveAndNegativeMatrix() {
        for text in ["Proton Unlimited 限时优惠 5 折", "iPhone 限时优惠 5 折", "Apple Watch 限时优惠 5 折", "这是一封中文邮件，请查看附件并回复，谢谢。", "這是一封中文郵件，請查看附件並回覆，謝謝。"] {
            XCTAssertFalse(TranslationLanguage.shouldTranslate(text), text)
        }
        for text in ["会議資料", "会議資料 PDF", "Amazon 注文確認", "Please review 合同附件内容", "Proton Unlimited 限时优惠 5 折 مرحبا", "Срочно 合同附件内容", "مرحبا 合同附件内容", "会議の資料 PDF", "Please REVIEW 合同附件内容"] {
            XCTAssertTrue(TranslationLanguage.shouldTranslate(text), text)
        }
    }

    func testExactQuantitiesMatrix() {
        let accepted = [
            ("Total USD 1299.50", "合计 1299.50 美元"),
            ("Total $1,299.50", "总计 $1299.50"),
            ("Der Preis beträgt 1.299 Euro.", "价格为 1299 欧元。"),
            ("The exact measurement is 1.299 kg", "精确测量为 1.299 公斤"),
            ("Discount 50%", "折扣 50％"),
            ("Weight -1.25 kg", "重量 −1.25 公斤"),
            ("two-factor authentication", "2FA"),
            ("AppleWatch", "Apple Watch"),
            ("Apple AppleWatch", "Apple Apple Watch"),
            ("Your plan is 20 GB", "套餐 20 GB"),
            ("Total EUR 1.299,50", "总计 EUR 1299.50"),
            ("USD1299.50", "1299.50美元"),
            ("20 GB and 30 MB", "20 GB 和 30 MB"),
            ("5 widgets", "5"), // Ordinary nouns no longer masquerade as unknown units.
        ]
        for (source, translated) in accepted {
            XCTAssertTrue(ListTranslationQuantities.matches(source: source, translation: translated), "\(source) -> \(translated)")
        }
        let rejected = [
            ("Total USD 1299.50", "合计 USD 1299.99"),
            ("Total USD 1299.50", "合计 EUR 1299.50"),
            ("Weight -1.25 kg", "重量 1.25 kg"),
            ("Weight 1.25 kg", "重量 1.25 g"),
            ("The exact measurement is 1.299 kg", "精确测量为 1299 公斤"),
            ("1.299", "1299"), ("1.299", "1.299"),
            ("Total USD 1299.50", "合计 USD 1299"),
            ("Discount 50%", "折扣 5 折"),
            ("Weight 1 kg and 2 g", "重量 2 kg 和 1 g"),
            ("Total 1299.50", "总计 1299.50 元"),
            ("USD1299.50", "1299.99美元"),
            ("1e3 kg", "1000 公斤"),
        ]
        for (source, translated) in rejected {
            XCTAssertFalse(ListTranslationQuantities.matches(source: source, translation: translated), "\(source) -> \(translated)")
        }
    }

    func testUnknownUnicodeUnitsAndUnconfirmedIdentifiersAbstain() {
        let rejected = [
            ("Please review the package weight of 20磅", "请检查包裹重量 20吨"),
            ("Weight 20磅", "重量 20磅"),
            ("Weight 20kg", "重量 20吨"),
            ("Weight 20δραμ", "重量 20"),
            ("Volume 20ℓ", "体积 20"),
            ("Weight 20XYZ", "重量 99XYZ"),
            ("Weight 20XYZ", "重量 20XYZ"),
            ("Weight 20FA", "重量 99FA"),
            ("Enable 2FAX", "启用 99FAX"),
            ("Enable 2FA", "启用 3FA"),
            ("Code ABC20", "代码 ABC99"),
        ]
        for (source, translated) in rejected {
            XCTAssertFalse(ListTranslationQuantities.matches(source: source, translation: translated), "\(source) -> \(translated)")
        }
        XCTAssertTrue(ListTranslationQuantities.matches(source: "Your two-factor authentication is enabled", translation: "您的 2FA 已启用"))
        XCTAssertTrue(ListTranslationQuantities.matches(source: "Enable 2FA", translation: "启用 2FA"))
        XCTAssertTrue(ListTranslationQuantities.matches(source: "Weight 20kg", translation: "重量 20公斤"))
    }

    func testReviewUnitCounterexamplesNeverReturnOrCacheBut2FADoes() async throws {
        let pairs = [
            ("Please review the package weight of 20磅", "请检查包裹重量 20吨"),
            ("Weight 20XYZ", "重量 99XYZ"),
            ("Weight 20kg", "重量 20磅"),
            ("Enable 2FA", "启用 3FA"),
            ("Your two-factor authentication is enabled", "您的 2FA 已启用"),
            ("Package weight 20kg", "包裹重量 20公斤"),
        ]
        let rows = pairs.enumerated().map { row("unit-\($0.offset)", $0.element.0, "") }
        let fake = SyntheticTranslator(replacements: Dictionary(uniqueKeysWithValues: pairs))
        let cache = SQLiteTranslationCache(path: ":memory:")
        let outcome = await ListBatchTranslator().run(rows: rows, policy: policy, configuration: config,
            cache: cache, translator: fake, confirm: { _, _ in true })
        XCTAssertEqual(outcome.status, .completed)
        for (index, item) in rows.enumerated() {
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            if index < 4 {
                XCTAssertNil(outcome.translations[item.id], pairs[index].0)
                XCTAssertNil(hit, pairs[index].0)
            } else {
                XCTAssertEqual(outcome.translations[item.id]?.subject, pairs[index].1)
                XCTAssertEqual(hit?.subject, pairs[index].1)
            }
        }
    }

    func testCompleteUnitTokensRejectUnknownCompoundsPowersAndSymbolContinuations() {
        for unit in ["kg/s", "kg/h", "kg / s", "m²", "m³", "m^2", "m ** 2", "m ²", "m₂", "kg⁻¹", "kg·m", "kg.s", "kg#s", "kg&s", "kg:s", "kg(s)", "kg (s)", "公斤力", "mμ", "GB/s²"] {
            XCTAssertFalse(ListTranslationQuantities.matches(source: "Value 20" + unit, translation: "数值 20" + unit), unit)
        }
        for (source, translated) in [("Flow 20kg/s", "流量 20kg/h"), ("Area 20m²", "面积 20m³"),
                                     ("Weight 20kg", "重量 20kg/s"), ("Length 20m", "长度 20m³")] {
            XCTAssertFalse(ListTranslationQuantities.matches(source: source, translation: translated), source)
        }
        for (source, translated) in [("Weight 20kg.", "重量 20公斤。"), ("Speed 20GB/s", "速度 20GB/s"),
                                     ("Weight (20kg)", "重量（20公斤）"), ("Enable 2FA", "启用 2FA")] {
            XCTAssertTrue(ListTranslationQuantities.matches(source: source, translation: translated), source)
        }
    }

    func testCompoundUnitCounterexamplesNeverReturnOrCache() async throws {
        let pairs = [("Flow 20kg/s", "流量 20kg/h"), ("Area 20m²", "面积 20m³"),
                     ("Weight 20kg", "重量 20kg/s"), ("Length 20m", "长度 20m³"),
                     ("Speed 20GB/s", "速度 20GB/s")]
        let rows = pairs.enumerated().map { row("compound-\($0.offset)", $0.element.0, "") }
        let cache = SQLiteTranslationCache(path: ":memory:")
        let outcome = await ListBatchTranslator().run(rows: rows, policy: policy, configuration: config,
            cache: cache, translator: SyntheticTranslator(replacements: Dictionary(uniqueKeysWithValues: pairs)), confirm: { _, _ in true })
        for (index, item) in rows.enumerated() {
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            if index < 4 {
                XCTAssertNil(outcome.translations[item.id], pairs[index].0)
                XCTAssertNil(hit, pairs[index].0)
            } else {
                XCTAssertEqual(outcome.translations[item.id]?.subject, pairs[index].1)
                XCTAssertEqual(hit?.subject, pairs[index].1)
            }
        }
    }

    func testNotationAbstentionIsInvariantUnderWhitespaceInsertion() {
        for marker in ["#", "&", ":", "|", "~", "@", "=", "/", "\\", "^", "*", "+", "-", "²", "⁻¹", "·", "→", "\u{2060}"] {
            for whitespace in ["", " ", "\t", "\n", "\u{00a0}", "\u{202f}"] {
                for numberUnitGap in ["", "\n"] {
                    let source = "Flow 20" + numberUnitGap + "kg" + whitespace + marker + whitespace + "s"
                    let translated = "流量 20" + numberUnitGap + "kg" + whitespace + marker + whitespace + "h"
                    XCTAssertFalse(ListTranslationQuantities.matches(source: source, translation: translated), source)
                }
            }
        }
        for (source, translated) in [("Weight 20kg .", "重量 20公斤 。"), ("Weight (20kg )", "重量（20公斤 ）"), ("Weight 20\nkg", "重量 20\n公斤"),
                                     ("20 GB and 30 MB", "20 GB 和 30 MB"),
                                     ("5 widgets", "5"), // Ordinary nouns no longer masquerade as unknown units.
                                     ("Speed 20GB/s", "速度 20GB/s"),
                                     ("Enable 2FA", "启用 2FA")] {
            XCTAssertTrue(ListTranslationQuantities.matches(source: source, translation: translated), source)
        }
    }

    func testSpacedUnknownNotationNeverReturnsOrCaches() async throws {
        let pairs = [("Flow 20kg # s", "流量 20kg # h"), ("Flow 20kg & s", "流量 20kg & h"),
                     ("Flow 20kg : s", "流量 20kg : h"),
                     ("Hash rate 20kg", "流量 20kg # h"), ("Ampersand rate 20kg", "流量 20kg & h"),
                     ("Colon rate 20kg", "流量 20kg : h"), ("Flow 20\nkg # s", "流量 20\nkg # h"),
                     ("Weight 20kg", "重量 20公斤")]
        let rows = pairs.enumerated().map { row("spaced-\($0.offset)", $0.element.0, "") }
        let cache = SQLiteTranslationCache(path: ":memory:")
        let outcome = await ListBatchTranslator().run(rows: rows, policy: policy, configuration: config,
            cache: cache, translator: SyntheticTranslator(replacements: Dictionary(uniqueKeysWithValues: pairs)), confirm: { _, _ in true })
        for (index, item) in rows.enumerated() {
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            if index < pairs.count - 1 {
                XCTAssertNil(outcome.translations[item.id], pairs[index].0)
                XCTAssertNil(hit, pairs[index].0)
            } else {
                XCTAssertEqual(outcome.translations[item.id]?.subject, pairs[index].1)
                XCTAssertEqual(hit?.subject, pairs[index].1)
            }
        }
    }

    func testUnicodeLetterPowersAreNotationBeforeOrdinaryWords() {
        let markers = ["ⁿ", "ᵐ", "ₙ", "ᵢ", "ʰ", "ᵃ", "ᶜ", "\u{1E030}", "ª", "º", "𝐧", "K", "ⓝ", "Ⅰ", "\u{0302}"]
        for marker in markers {
            for separator in ["", " ", "\t", "\n", "\u{00a0}", "\u{202f}"] {
                for numberUnitGap in ["", "\n"] {
                    let source = "Weight 20" + numberUnitGap + "kg" + separator + marker
                    XCTAssertFalse(ListTranslationQuantities.matches(source: source, translation: source), source)
                    XCTAssertFalse(ListTranslationQuantities.matches(source: "Weight 20kg", translation: "重量 20kg" + separator + marker), marker)
                }
            }
        }
        for text in ["Weight 20kg delivered", "Weight 20kg reçu", "Weight 20kg e\u{0301}tait"] {
            XCTAssertTrue(ListTranslationQuantities.matches(source: text, translation: "重量 20公斤 已送达"), text)
        }
        XCTAssertTrue(ListTranslationQuantities.matches(source: "Temperature 20°C", translation: "温度 20℃"))
        XCTAssertTrue(ListTranslationQuantities.matches(source: "Weight ２０ｋｇ", translation: "重量 20公斤"))
    }

    func testLetterPowersNeverReturnOrCacheOnSourceOrResponsePaths() async throws {
        let pairs = [("Weight 20kg ⁿ", "重量 20kg ᵐ"), ("Weight 20kg", "重量 20kg ⁿ"),
                     ("Attached 20kgⁿ", "重量 20kgᵐ"), ("Newline 20kg\nⁿ", "重量 20kg\nᵐ"),
                     ("Gap 20\nkg ⁿ", "重量 20\nkg ᵐ"), ("Response 20kg", "重量 20kg\nᵐ"),
                     ("Subscript 20kg ₙ", "重量 20kg ᵢ"), ("Modifier 20kg", "重量 20kg ʰ"),
                     ("Good weight 20kg", "重量 20公斤")]
        let rows = pairs.enumerated().map { row("letter-power-\($0.offset)", $0.element.0, "") }
        let fake = SyntheticTranslator(replacements: Dictionary(uniqueKeysWithValues: pairs))
        let cache = SQLiteTranslationCache(path: ":memory:")
        let outcome = await ListBatchTranslator().run(rows: rows, policy: policy, configuration: config,
            cache: cache, translator: fake, confirm: { _, _ in true })
        for (index, item) in rows.enumerated() {
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            if index < pairs.count - 1 {
                XCTAssertNil(outcome.translations[item.id], pairs[index].0)
                XCTAssertNil(hit, pairs[index].0)
            } else {
                XCTAssertEqual(outcome.translations[item.id]?.subject, pairs[index].1)
                XCTAssertEqual(hit?.subject, pairs[index].1)
            }
        }
        let calls = await fake.calls.flatMap { $0.map(\.text) }
        for sourceIndex in [0, 2, 3, 4, 6] { XCTAssertFalse(calls.contains(pairs[sourceIndex].0), "unsupported source was sent") }
        for responseIndex in [1, 5, 7] { XCTAssertTrue(calls.contains(pairs[responseIndex].0), "response validation was not exercised") }
    }

    func testPreviousLetterPowerValidatorCacheVersionIsNotReused() async throws {
        let item = row("letter-power-legacy", "Weight 20kg", "")
        let oldHash = TranslationCacheKey.sourceHash(subject: "row-v2:quantities-v4:language-v2\n" + item.subject, body: item.snippet, isHTML: false)
        let key = TranslationCacheKey(accountID: item.accountID, mailID: ListTranslationCache.cacheMailID(item.id), bodyHash: oldHash, configuration: config)
        let cache = SQLiteTranslationCache(path: ":memory:")
        try await cache.put(CachedTranslation(subject: "重量 20kg ⁿ", body: ""), for: try await cache.begin(key), validated: true)
        let outcome = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config,
            cache: cache, translator: SyntheticTranslator(replacements: [item.subject: "重量 20公斤"]), confirm: { _, _ in true })
        XCTAssertEqual(outcome.requestCount, 1)
        XCTAssertEqual(outcome.translations[item.id]?.subject, "重量 20公斤")
    }

    func testPreviousSpacedNotationValidatorCacheVersionIsNotReused() async throws {
        let item = row("spaced-legacy", "Weight 20kg", "")
        let oldHash = TranslationCacheKey.sourceHash(subject: "row-v2:quantities-v3:language-v2\n" + item.subject, body: item.snippet, isHTML: false)
        let key = TranslationCacheKey(accountID: item.accountID, mailID: ListTranslationCache.cacheMailID(item.id), bodyHash: oldHash, configuration: config)
        let cache = SQLiteTranslationCache(path: ":memory:")
        try await cache.put(CachedTranslation(subject: "重量 20kg # h", body: ""), for: try await cache.begin(key), validated: true)
        let outcome = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config,
            cache: cache, translator: SyntheticTranslator(replacements: [item.subject: "重量 20公斤"]), confirm: { _, _ in true })
        XCTAssertEqual(outcome.requestCount, 1)
        XCTAssertEqual(outcome.translations[item.id]?.subject, "重量 20公斤")
    }

    func testPrefixValidatorCacheVersionIsNotReused() async throws {
        let item = row("prefix-legacy", "Length 20m", "")
        let oldHash = TranslationCacheKey.sourceHash(subject: "row-v2:quantities-v2:language-v2\n" + item.subject, body: item.snippet, isHTML: false)
        let key = TranslationCacheKey(accountID: item.accountID, mailID: ListTranslationCache.cacheMailID(item.id), bodyHash: oldHash, configuration: config)
        let cache = SQLiteTranslationCache(path: ":memory:")
        try await cache.put(CachedTranslation(subject: "长度 20m³", body: ""), for: try await cache.begin(key), validated: true)
        let outcome = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config,
            cache: cache, translator: SyntheticTranslator(replacements: [item.subject: "长度 20米"]), confirm: { _, _ in true })
        XCTAssertEqual(outcome.requestCount, 1)
        XCTAssertEqual(outcome.translations[item.id]?.subject, "长度 20米")
    }

    func testPreviousQuantityValidatorCacheVersionIsNotReused() async throws {
        let item = row("legacy-quantities", "Weight 20kg", "")
        let oldHash = TranslationCacheKey.sourceHash(subject: "row-v2:quantities-v1:language-v2\n" + item.subject, body: item.snippet, isHTML: false)
        let oldKey = TranslationCacheKey(accountID: item.accountID, mailID: ListTranslationCache.cacheMailID(item.id), bodyHash: oldHash, configuration: config)
        let cache = SQLiteTranslationCache(path: ":memory:")
        try await cache.put(CachedTranslation(subject: "重量 20磅", body: ""), for: try await cache.begin(oldKey), validated: true)
        let outcome = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config,
            cache: cache, translator: SyntheticTranslator(replacements: [item.subject: "重量 20公斤"]), confirm: { _, _ in true })
        XCTAssertEqual(outcome.requestCount, 1)
        XCTAssertEqual(outcome.translations[item.id]?.subject, "重量 20公斤")
    }

    func testPerMailRequestsExcludeOtherRowsAndHaveNoHistory() async throws {
        let rows = [row("promo", "Proton Unlimited 限时优惠 5 折", "已经是中文摘要"),
                    row("one", "Report Alpha", "Please review report Alpha"),
                    row("two", "Report Beta", "Please review report Beta")]
        let transport = SyntheticHTTPTransport()
        let translator = OpenAICompatibleTranslator(config: config, keyStore: SyntheticKey(), transport: transport, log: SyntheticLog())
        let result = await ListBatchTranslator().run(rows: rows, policy: policy, configuration: config,
            cache: SQLiteTranslationCache(path: ":memory:"), translator: translator, confirm: { sending, _ in
                XCTAssertEqual(sending, 2); return true
            })
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.requestCount, 2)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
            let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
            XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
            let payload = messages[1]["content"]!
            XCTAssertFalse(payload.contains("Proton"))
            XCTAssertFalse(payload.contains("a.invalid"))
            XCTAssertNotEqual(payload.contains("Alpha"), payload.contains("Beta"))
            XCTAssertFalse(payload.contains("译:"))
        }
    }

    func testBoundedConcurrencyAndSuccessfulRowsSurviveTimeoutExhaustion() async throws {
        let rows = (0..<10).map { row("r\($0)", "Report \($0)", "Body \($0)") }
        let fake = SyntheticTranslator(failSubjects: ["Report 3": [.timeout, .timeout, .timeout]])
        let waits = SyntheticWaits()
        let cache = SQLiteTranslationCache(path: ":memory:")
        let result = await ListBatchTranslator(sleep: { await waits.record($0) }).run(rows: rows, policy: policy,
            configuration: config, cache: cache, translator: fake, confirm: { _, _ in true })
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.translations.count, 9)
        XCTAssertEqual(result.requestCount, 12)
        XCTAssertEqual(result.failure, .timeout)
        let peak = await fake.peak
        XCTAssertLessThanOrEqual(peak, 4)
        XCTAssertGreaterThan(peak, 1)
        let delays = await waits.delays
        XCTAssertEqual(delays, [1, 2])
        for item in rows {
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            XCTAssertEqual(hit != nil, item.id != "r3")
        }
    }

    func test429HeaderRetryAndOnlyFailedRowRetries() async throws {
        let transport = SyntheticHTTPTransport(rateLimitedSubject: "Report Alpha")
        let client = OpenAICompatibleTranslator(config: config, keyStore: SyntheticKey(), transport: transport, log: SyntheticLog())
        let waits = SyntheticWaits()
        let result = await ListBatchTranslator(sleep: { await waits.record($0) }).run(
            rows: [row("one", "Report Alpha"), row("two", "Report Beta")], policy: policy, configuration: config,
            cache: SQLiteTranslationCache(path: ":memory:"), translator: client, confirm: { _, _ in true })
        XCTAssertEqual(result.translations.count, 2)
        XCTAssertEqual(result.requestCount, 3)
        let delays = await waits.delays
        XCTAssertEqual(delays, [3])
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.filter { String(decoding: $0.httpBody!, as: UTF8.self).contains("Report Beta") }.count, 1)
        XCTAssertEqual(OpenAICompatibleTranslator.retryAfter("Thu, 01 Jan 1970 00:00:10 GMT", now: Date(timeIntervalSince1970: 0)), 10)
        XCTAssertNil(OpenAICompatibleTranslator.retryAfter("invalid"))
        XCTAssertNil(OpenAICompatibleTranslator.retryAfter("-1"))
    }

    func testRetryAfterTooLongAbandonsRowAndCancellationDuringBackoff() async {
        let fake = SyntheticTranslator(failSubjects: ["Hello": [.rateLimited(retryAfter: 3600)]])
        let result = await ListBatchTranslator(sleep: { _ in XCTFail("must not wait or retry") }).run(
            rows: [row("one")], policy: policy, configuration: config, cache: SQLiteTranslationCache(path: ":memory:"),
            translator: fake, confirm: { _, _ in true })
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.requestCount, 1)
        let backoff = SyntheticTranslator(failSubjects: ["Hello": [.timeout]])
        let cancelled = await ListBatchTranslator(sleep: { _ in throw CancellationError() }).run(
            rows: [row("one")], policy: policy, configuration: config, cache: SQLiteTranslationCache(path: ":memory:"),
            translator: backoff, confirm: { _, _ in true })
        XCTAssertEqual(cancelled.status, .cancelled)
        XCTAssertEqual(cancelled.requestCount, 1)
    }

    func testLegalBrandFormattingAcrossRowsIsNotRejected() async {
        let pairs = [("AppleWatch", "Apple Watch"), ("Apple AppleWatch", "Apple Apple Watch"),
                     ("two-factor authentication", "2FA"), ("Apple Watch", "Apple Watch")]
        let fake = SyntheticTranslator(replacements: Dictionary(uniqueKeysWithValues: pairs))
        let result = await ListBatchTranslator().run(rows: pairs.enumerated().map { row("r\($0.offset)", $0.element.0, "") },
            policy: policy, configuration: config, cache: SQLiteTranslationCache(path: ":memory:"), translator: fake, confirm: { _, _ in true })
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.translations.count, pairs.count)
    }

    func testWrongAmountAndUncertainNumbersNeverCacheButOtherRowsSucceed() async throws {
        let rows = [row("wrong", "Total USD 1299.50", ""), row("ambiguous", "1.299", "Hello"), row("good", "Hello", "")]
        let fake = SyntheticTranslator(replacements: ["Total USD 1299.50": "合计 USD 1299.99"])
        let cache = SQLiteTranslationCache(path: ":memory:")
        let result = await ListBatchTranslator().run(rows: rows, policy: policy, configuration: config, cache: cache,
            translator: fake, confirm: { _, _ in true })
        // The ambiguous numeric-only subject isn't sent, but its eligible snippet is.
        // It must still abstain on an uncertain source field rather than caching a row.
        XCTAssertNil(result.translations["wrong"])
        XCTAssertNil(result.translations["ambiguous"])
        XCTAssertNotNil(result.translations["good"])
        for item in rows.prefix(2) {
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            XCTAssertNil(hit)
        }
    }

    func testClearAndPurgeInvalidateEvenQueuedRows() async throws {
        for purge in [false, true] {
            let cache = SQLiteTranslationCache(path: ":memory:")
            let fake = SyntheticTranslator(hook: {
                if purge { try await cache.purge(accountID: "a.invalid") } else { try await cache.clear() }
            })
            let rows = (0..<6).map { row("r\($0)", "Report \($0)") }
            let result = await ListBatchTranslator(concurrency: 1).run(rows: rows, policy: policy, configuration: config,
                cache: cache, translator: fake, confirm: { _, _ in true })
            XCTAssertTrue(result.translations.isEmpty)
            for item in rows {
                let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
                XCTAssertNil(hit)
            }
        }
    }

    func testUncooperativeLateResponseAfterCancelOrSourceChangeIsIgnored() async throws {
        for changeSource in [false, true] {
            let started = expectation(description: "started")
            let gate = SyntheticGate(started: started)
            let cache = SQLiteTranslationCache(path: ":memory:")
            let item = row("one")
            var current = true
            let task = Task {
                await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config, cache: cache,
                    translator: gate, confirm: { _, _ in true }, isRowCurrent: { _ in current })
            }
            await fulfillment(of: [started], timeout: 2)
            if changeSource { current = false } else { task.cancel() }
            await gate.resume()
            let result = await task.value
            XCTAssertTrue(result.translations.isEmpty)
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            XCTAssertNil(hit)
        }
    }

    func testAccountIsolationOldVersionMissAndWholeMailCacheUnchanged() async throws {
        let cache = SQLiteTranslationCache(path: ":memory:")
        let first = row("shared", account: "first.invalid")
        let second = row("shared", account: "second.invalid")
        let oldHash = TranslationCacheKey.sourceHash(subject: first.subject, body: first.snippet, isHTML: false)
        let oldKey = TranslationCacheKey(accountID: first.accountID, mailID: ListTranslationCache.cacheMailID(first.id), bodyHash: oldHash, configuration: config)
        let wholeKey = TranslationCacheKey(accountID: first.accountID, mailID: first.id, bodyHash: oldHash, configuration: config)
        let whole = CachedTranslation(subject: "整封", body: "缓存")
        try await cache.put(whole, for: try await cache.begin(wholeKey), validated: true)
        try await cache.put(CachedTranslation(subject: "旧错误", body: "缓存"), for: try await cache.begin(oldKey), validated: true)
        let fake = SyntheticTranslator()
        for item in [first, second, first] {
            let result = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config,
                cache: cache, translator: fake, confirm: { _, _ in true })
            XCTAssertEqual(result.translations[item.id]?.subject, "译:" + item.subject)
        }
        let calls = await fake.calls
        XCTAssertEqual(calls.count, 2)
        let wholeHit = try await cache.get(wholeKey)
        XCTAssertEqual(wholeHit, whole)
    }

    func testCrossRowResponseIDsAndEmptyFieldsAreRejectedWithoutRetry() async throws {
        for mode in [SyntheticMalformedTranslator.Mode.crossRowIDs, .emptyField, .duplicateID] {
            let cache = SQLiteTranslationCache(path: ":memory:")
            let rows = [row("one"), row("two")]
            let result = await ListBatchTranslator().run(rows: rows, policy: policy, configuration: config,
                cache: cache, translator: SyntheticMalformedTranslator(mode: mode), confirm: { _, _ in true })
            XCTAssertTrue(result.translations.isEmpty)
            XCTAssertEqual(result.requestCount, 2)
            XCTAssertEqual(result.failure, .misaligned)
            for item in rows {
                let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
                XCTAssertNil(hit)
            }
        }
    }

    func testAStaleRowDoesNotSuppressAnotherSuccessfulRow() async throws {
        let fake = SyntheticTranslator()
        let rows = [row("stale"), row("good")]
        var didConfirm = false
        let result = await ListBatchTranslator().run(rows: rows, policy: policy, configuration: config,
            cache: SQLiteTranslationCache(path: ":memory:"), translator: fake,
            confirm: { _, _ in didConfirm = true; return true },
            isRowCurrent: { item in !didConfirm || item.id != "stale" })
        XCTAssertNil(result.translations["stale"])
        XCTAssertNotNil(result.translations["good"])
        XCTAssertEqual(result.requestCount, 1)
    }

    func testSyntheticEntryUsesOnlyMemoryPreferencesAndExplicitCache() async throws {
        let store = TranslationConfigStore(defaults: MemoryPreferences())
        store.save(config)
        XCTAssertEqual(store.load(), config)
        let item = row("one")
        let cache = SQLiteTranslationCache(path: ":memory:")
        let result = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config,
            cache: cache, translator: SyntheticTranslator(), confirm: { _, _ in true })
        XCTAssertEqual(result.status, .completed)
        XCTAssertTrue(AppSupport.refusesRealUserData)
    }
}

// ACM-1126: every new legal representation has a paired mutation. Exercise the
// actual row pipeline/cache as well as the parser; all values below are synthetic.
extension SyntheticTranslationTests {
    private var structuredPairs: [(String, String, String)] { [
        ("for 2026", "2026年", "2025年"),
        ("for 2026", "2026 年", "2025 年"),
        ("on 2026-12-11", "于2026-12-11", "于2026-12-12"),
        ("on 2026-12-11", "2026年12月11日", "2025年12月11日"),
        ("Dec 11", "12月11日", "12月12日"),
        ("in 3 days", "3天内", "5天内"),
        ("at 01:30", "01:30", "02:30"),
        ("at 01:30 UTC", "01:30 UTC", "01:30 PST"),
        ("at 01:30 utc", "01:30 utc", "01:30 pst"),
        ("at 01:30:45 UTC", "01:30:45 UTC", "01:30:46 UTC"),
        ("Receipt #2079-9123", "收据 #2079-9123", "收据 #2079-9124"),
        ("Receipt #2079-9123", "收据 编号 2079-9123", "收据 编号 2079-9124"),
        ("Receipt INV-2026-0042", "收据 INV-2026-0042", "收据 INV-2026-0043"),
        ("Issue #42", "工单 编号 42", "工单 编号 43"),
        ("Commit a1b2c3 failed", "提交 a1b2c3 失败", "提交 a1b2c4 失败"),
        ("Commit a1b2e3 failed", "提交 a1b2e3 失败", "提交 a1b2e4 失败"),
        ("Commit abcdef failed", "提交 abcdef 失败", "提交 abcdee 失败"),
        ("Commit 123456 failed", "提交 123456 失败", "提交 123457 失败"),
        ("2 times", "2次", "3次"),
        ("5 items", "5个", "6个"),
        ("Run 42 failed", "运行 42", "运行 43"),
        ("Run 42: failed", "运行 42：失败", "运行 43：失败"),
        ("ending in 1234", "尾号1234的卡", "尾号5678的卡"),
        ("Payment USD 120.50 completed", "付款 120.50美元", "付款 120.51美元"),
        ("Weight -1299.50 kg", "重量 -1299.50公斤", "重量 1299.50公斤"),
    ] }

    func testV6StructuredDateTimeIdentifierHashAndProsePairs() async throws {
        for (index, pair) in structuredPairs.enumerated() {
            for (translated, accepted) in [(pair.1, true), (pair.2, false)] {
                XCTAssertEqual(ListTranslationQuantities.matches(source: pair.0, translation: translated), accepted, "pair \(index)")
                // The extra text field makes numeric-only subjects eligible for row preflight.
                let item = row("synthetic-v6-\(index)", pair.0, "Please reply")
                let cache = SQLiteTranslationCache(path: ":memory:")
                let log = V6Log()
                let result = await ListBatchTranslator(log: log).run(rows: [item], policy: policy, configuration: config,
                    cache: cache, translator: SyntheticTranslator(replacements: [pair.0: translated]), confirm: { _, _ in true })
                XCTAssertEqual(result.translations[item.id] != nil, accepted, "pair \(index)")
                let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
                XCTAssertEqual(hit != nil, accepted, "pair \(index)")
                XCTAssertEqual(result.requestCount, 1, "pair \(index)")
                XCTAssertEqual(log.lines, accepted ? [] : ["list_translation stage=validate reason=quantity_mismatch attempt=1"], "pair \(index)")
            }
        }
        XCTAssertTrue(ListTranslationQuantities.matches(source: "Enable 2FA", translation: "启用 2FA"))
        XCTAssertTrue(ListTranslationQuantities.matches(source: "two-factor authentication", translation: "2FA"))
    }

    func testV7NaturalLanguagePairsKeepCoreNumbersAndHighRiskIdentities() async throws {
        let pairs = [
            ("in 2026", "2026年的通知", "2025年的通知"),
            ("for 2026", "2026年的通知", "2025年的通知"),
            ("1 Queen's Road ... 1號", "皇后大道中1号", "皇后大道中2号"),
            ("Receipt #2079-9131-1222", "收据 #2079-9131-1222的通知", "收据 #2079-9131-1223的通知"),
            ("29 seconds", "29秒", "30秒"),
            ("29 sec", "29秒", "30秒"),
            ("5 widgets", "5个组件", "6个组件"),
            ("5 messages", "5則訊息", "6則訊息"),
            ("1 Queen's Road", "皇后大道中1号", "皇后大道中2号"),
            ("ending in 2026", "尾号2026的卡", "尾号2025的卡")
        ]
        for (index, pair) in pairs.enumerated() {
            for (translation, accepted) in [(pair.1, true), (pair.2, false)] {
                let item = row("v7-pair-\(index)", pair.0, "Please reply")
                let cache = SQLiteTranslationCache(path: ":memory:")
                let log = V6Log()
                let outcome = await ListBatchTranslator(log: log).run(rows: [item], policy: policy, configuration: config,
                    cache: cache, translator: SyntheticTranslator(replacements: [pair.0: translation]),
                    confirm: { sending, _ in XCTAssertEqual(sending, 1); return true })
                XCTAssertEqual(outcome.translations[item.id] != nil, accepted, pair.0)
                let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
                XCTAssertEqual(hit != nil, accepted, pair.0)
                XCTAssertEqual(outcome.requestCount, 1, pair.0)
                XCTAssertEqual(log.lines, accepted ? [] : ["list_translation stage=validate reason=quantity_mismatch attempt=1"], pair.0)
            }
        }
        // Removal of duplicate bare integers requires bilingual source; typed quantities
        // retain multiplicity and translations cannot invent extra occurrences or values.
        for (source, translated) in [("1, 1", "1"), ("1 Road 1號", "1号 1号 1号"),
                                     ("1 Road 1號 2號", "1号"), ("USD 5 and USD 5，合计", "5美元"),
                                     ("Receipt #42 and #42，收据", "收据 #42"),
                                     ("Total 5.00 and 5.00，合计", "合计5"),
                                     ("1 Road 1號", "Road 1號"),
                                     ("29 seconds", "29"), ("Failed in 29", "29秒")] {
            XCTAssertFalse(ListTranslationQuantities.matches(source: source, translation: translated), source)
        }
        for unit in ["磅", "吨", "斤", "两", "升", "毫升", "英里", "英寸", "英尺", "加仑", "盎司", "lbs", "lb", "oz", "mi", "yd", "ft", "gal", "pt", "XYZ", "dollars", "pounds", "ml", "X的包裹", "lbs的包裹", "oz的包裹", "磅的包裹", "g\u{0302}", "m\u{0301}"] {
            XCTAssertEqual(ListTranslationQuantities.comparison(source: "Weight 20" + unit, translation: "20"), .sourceUncertain, unit)
        }
    }

    func testUnitCaseVariantsNeverLoseUnitsOrWriteCache() async throws {
        for unit in ["Lbs", "Pounds", "Kg", "Oz", "Mi", "Gal", "kG", "LBS", "pOuNdS", "Hours", "gB"] {
            for gap in ["", " "] {
                let source = "Weight 20" + gap + unit
                XCTAssertEqual(ListTranslationQuantities.comparison(source: source, translation: "重量 20"), .sourceUncertain, source)
                let item = row("case-variant", source, "Please reply")
                let cache = SQLiteTranslationCache(path: ":memory:")
                let fake = SyntheticTranslator(replacements: [source: "重量 20"])
                let log = V6Log()
                let result = await ListBatchTranslator(log: log).run(rows: [item], policy: policy, configuration: config,
                    cache: cache, translator: fake, confirm: { _, _ in XCTFail("uncertain unit must not prompt"); return true })
                XCTAssertTrue(result.translations.isEmpty, source)
                XCTAssertEqual(result.requestCount, 0, source)
                let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
                XCTAssertNil(hit, source)
                let calls = await fake.calls
                XCTAssertTrue(calls.isEmpty, source)
                XCTAssertEqual(log.lines, ["list_translation stage=preflight reason=source_quantity_uncertain attempt=0"])
            }
        }
        // Canonical supported units retain their identity; mixed-case aliases cannot
        // be introduced by a response either. Ordinary proper names remain legal.
        for (source, translated, accepted) in [("Weight 20 kg", "重量 20公斤", true),
                                               ("Weight 20 kg", "重量 20Kg", false),
                                               ("Weight 20 kg", "重量 20Lbs", false),
                                               ("Speed 20GB/s", "速度 20GB/s", true),
                                               ("1 Queen's Road", "皇后大道中1号", true)] {
            let item = row("case-pair", source, "Please reply")
            let cache = SQLiteTranslationCache(path: ":memory:")
            let result = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config,
                cache: cache, translator: SyntheticTranslator(replacements: [source: translated]), confirm: { _, _ in true })
            XCTAssertEqual(result.translations[item.id] != nil, accepted, source)
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            XCTAssertEqual(hit != nil, accepted, source)
        }
    }

    func testDuplicateIntegerMergeRejectsEveryForeignLetterScript() async throws {
        let source = "Please visit 1 Queen's Road ... 1號"
        for translated in ["皇后大道中1号", "1号 Срочно", "1号 かな", "1号 カナ", "1号 مرحبا", "1号 한글", "1号 é", "1号 Hello"] {
            let accepted = translated == "皇后大道中1号"
            XCTAssertEqual(ListTranslationQuantities.matches(source: source, translation: translated), accepted, translated)
            let item = row("script-pair", source, "Please reply")
            let cache = SQLiteTranslationCache(path: ":memory:")
            let log = V6Log()
            let result = await ListBatchTranslator(log: log).run(rows: [item], policy: policy, configuration: config,
                cache: cache, translator: SyntheticTranslator(replacements: [source: translated]), confirm: { sending, _ in
                    XCTAssertEqual(sending, 1); return true
                })
            XCTAssertEqual(result.requestCount, 1)
            XCTAssertEqual(result.translations[item.id] != nil, accepted, translated)
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            XCTAssertEqual(hit != nil, accepted, translated)
            XCTAssertEqual(log.lines, accepted ? [] : ["list_translation stage=validate reason=quantity_mismatch attempt=1"])
        }
    }

    func testV7PreflightExcludesUncertainRowsBeforeConfirmation() async throws {
        let bad = row("private-id", "Weight 20磅", "Please reply")
        let good = row("good", "in 2026", "Please reply")
        let log = V6Log()
        let fake = SyntheticTranslator(replacements: [good.subject: "2026年的通知"])
        let cache = SQLiteTranslationCache(path: ":memory:")
        var confirmed = false
        let outcome = await ListBatchTranslator(log: log).run(rows: [bad, good], policy: policy, configuration: config,
            cache: cache, translator: fake, confirm: { sending, skipped in
                confirmed = true
                XCTAssertEqual(sending, 1)
                XCTAssertEqual(skipped, 0)
                XCTAssertEqual(log.lines, ["list_translation stage=preflight reason=source_quantity_uncertain attempt=0"])
                return true
            })
        XCTAssertTrue(confirmed)
        XCTAssertEqual(outcome.requestCount, 1)
        XCTAssertEqual(Set(outcome.translations.keys), [good.id])
        XCTAssertEqual(outcome.failure, .misaligned)
        let badHit = try await cache.get(ListTranslationCache.key(row: bad, configuration: config))
        XCTAssertNil(badHit)
        XCTAssertEqual(log.lines, ["list_translation stage=preflight reason=source_quantity_uncertain attempt=0"])
        let calls = await fake.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertFalse(calls.flatMap { $0 }.contains { $0.text == bad.subject })

        let empty = await ListBatchTranslator(log: V6Log()).run(rows: [bad], policy: policy, configuration: config,
            cache: cache, translator: fake, confirm: { _, _ in XCTFail("no sendable row must not prompt"); return true })
        XCTAssertEqual(empty.status, .failed)
        XCTAssertEqual(empty.requestCount, 0)
    }

    func testV7DoesNotReuseV6Cache() async throws {
        let item = row("v7-version", "in 2026", "Please reply")
        let oldHash = TranslationCacheKey.sourceHash(subject: "row-v2:quantities-v6:language-v2\n" + item.subject, body: item.snippet, isHTML: false)
        let oldKey = TranslationCacheKey(accountID: item.accountID, mailID: ListTranslationCache.cacheMailID(item.id), bodyHash: oldHash, configuration: config)
        let cache = SQLiteTranslationCache(path: ":memory:")
        try await cache.put(CachedTranslation(subject: "old", body: "old"), for: try await cache.begin(oldKey), validated: true)
        let result = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config, cache: cache,
            translator: SyntheticTranslator(replacements: [item.subject: "2026年的通知"]), confirm: { sending, _ in XCTAssertEqual(sending, 1); return true })
        XCTAssertEqual(result.requestCount, 1)
        XCTAssertEqual(result.translations[item.id]?.subject, "2026年的通知")
    }

    func testV6UnknownUnitsDecimalCurrencyAndUnicodeStillAbstain() async throws {
        let pairs = [("Weight 20XYZ", "重量 99XYZ"), ("Weight 20磅", "重量 20吨"),
                     ("Weight 20 lbs", "重量 20 kg"), ("Total 1299.50", "合计 1299.99"),
                     ("Total $120.50", "合计 ¥120.50"), ("1.299", "1.299"),
                     ("Weight 20kg ⁿ", "重量 20kg ᵐ"), ("Range 20-30 kg", "范围 20-30公斤")]
        for (source, translated) in pairs {
            let comparison = ListTranslationQuantities.comparison(source: source, translation: translated)
            XCTAssertNotEqual(comparison, .equal)
            let item = row("synthetic-rejection", source, "Please reply")
            let cache = SQLiteTranslationCache(path: ":memory:")
            let log = V6Log()
            let result = await ListBatchTranslator(log: log).run(rows: [item], policy: policy, configuration: config,
                cache: cache, translator: SyntheticTranslator(replacements: [source: translated]), confirm: { _, _ in true })
            XCTAssertTrue(result.translations.isEmpty)
            let hit = try await cache.get(ListTranslationCache.key(row: item, configuration: config))
            XCTAssertNil(hit)
            let expected = comparison == .sourceUncertain ? "stage=preflight reason=source_quantity_uncertain attempt=0" : "stage=validate reason=quantity_mismatch attempt=1"
            XCTAssertEqual(log.lines, ["list_translation " + expected])
        }
        for unit in ["磅", "吨", "斤", "两", "升", "英里", "lbs", "oz", "mi", "gal", "XYZ"] {
            XCTAssertEqual(ListTranslationQuantities.comparison(source: "Weight 20" + unit, translation: "20"), .sourceUncertain)
        }
    }

    func testV6StructuredTokensDoNotWeakenNotationAndLiteralIdentities() {
        for (source, translated) in [("Receipt #2079-9123", "收据 #２０７９-９１２３"),
                                     ("Commit a1b2c3 failed", "提交 ａ１ｂ２ｃ３ 失败"),
                                     ("for 2026", "2026 years"), ("Value 1e3000", "值 1e3000"),
                                     ("Run 42: kg", "运行 42: g"), ("5个月", "5个"),
                                     ("Count 20个磅", "20个吨")] {
            XCTAssertFalse(ListTranslationQuantities.matches(source: source, translation: translated))
        }
        for token in ["2026-12-11", "01:30 UTC", "#2079-9123", "INV-2026-0042", "a1b2c3"] {
            for notation in ["ⁿ", "ᵐ", "\u{0302}", "kg", "磅", " / s"] {
                let value = "Value " + token + notation
                XCTAssertFalse(ListTranslationQuantities.matches(source: value, translation: value), "token notation must abstain: " + value)
            }
        }
    }

    func testV6DiagnosticStagesAreClosedAndContainNoPayload() async throws {
        let cases: [(TranslationError, String)] = [
            (.notConfigured, "stage=transport reason=translator_not_configured attempt=1"),
            (.invalidBaseURL, "stage=transport reason=translator_not_configured attempt=1"),
            (.rateLimited(retryAfter: 3600), "stage=transport reason=rate_limited_aborted attempt=1 http_status=429"),
            (.timeout, "stage=transport reason=transport_retries_exhausted attempt=1"),
            (.network("sensitive-body@example.invalid"), "stage=transport reason=transport_retries_exhausted attempt=1"),
            (.http(status: 401, message: "sensitive-body@example.invalid"), "stage=transport reason=http_error_non_retryable attempt=1 http_status=401"),
            (.http(status: 503, message: "private"), "stage=transport reason=transport_retries_exhausted attempt=1 http_status=503"),
            (.invalidResponse, "stage=decode reason=response_schema_invalid attempt=1"),
            (.misaligned, "stage=decode reason=response_id_mismatch attempt=1"),
        ]
        for (error, expected) in cases {
            let log = V6Log()
            _ = await ListBatchTranslator(maxRetries: 0, log: log).run(rows: [row("private-id")], policy: policy, configuration: config,
                cache: SQLiteTranslationCache(path: ":memory:"), translator: SyntheticTranslator(failSubjects: ["Hello": [error]]), confirm: { _, _ in true })
            XCTAssertEqual(log.lines, ["list_translation " + expected])
        }
        for (mode, reason) in [(SyntheticMalformedTranslator.Mode.crossRowIDs, "response_id_mismatch"), (.duplicateID, "response_id_mismatch"), (.emptyField, "translated_field_blank")] {
            let log = V6Log()
            _ = await ListBatchTranslator(log: log).run(rows: [row("private-id")], policy: policy, configuration: config,
                cache: SQLiteTranslationCache(path: ":memory:"), translator: SyntheticMalformedTranslator(mode: mode), confirm: { _, _ in true })
            XCTAssertEqual(log.lines, ["list_translation stage=\(mode == .emptyField ? "validate" : "decode") reason=\(reason) attempt=1"])
        }
        let log = V6Log()
        _ = await ListBatchTranslator(log: log).run(rows: [row("private-id", "Weight 20kg", "")], policy: policy, configuration: config,
            cache: SQLiteTranslationCache(path: ":memory:"), translator: SyntheticTranslator(replacements: ["Weight 20kg": "重量 20磅"]), confirm: { _, _ in true })
        XCTAssertEqual(log.lines, ["list_translation stage=validate reason=translated_quantity_uncertain attempt=1"])
        for fault in [V6CacheFault.get, .begin, .write] {
            let cacheLog = V6Log()
            _ = await ListBatchTranslator(log: cacheLog).run(rows: [row("private-id")], policy: policy, configuration: config,
                cache: V6FaultCache(fault: fault), translator: SyntheticTranslator(), confirm: { _, _ in true })
            XCTAssertEqual(cacheLog.lines, [fault == .write ? "list_translation stage=cache_write reason=cache_write_failed attempt=0" : "list_translation stage=cache_read reason=cache_read_failed attempt=0"])
        }
        let retryLog = V6Log()
        _ = await ListBatchTranslator(log: retryLog, sleep: { _ in }).run(rows: [row("private-id")], policy: policy, configuration: config,
            cache: SQLiteTranslationCache(path: ":memory:"), translator: SyntheticTranslator(failSubjects: ["Hello": [.timeout, .timeout, .timeout]]), confirm: { _, _ in true })
        XCTAssertEqual(retryLog.lines, ["list_translation stage=transport reason=transport_retries_exhausted attempt=3"])
    }

    func testV6CacheDoesNotReuseV5AndLeavesWholeMailAlone() async throws {
        let item = row("version", "for 2026", "Please reply")
        XCTAssertEqual(ListTranslationCache.strategyVersion, "row-v2:quantities-v9:language-v2")
        let oldHash = TranslationCacheKey.sourceHash(subject: "row-v2:quantities-v5:language-v2\n" + item.subject, body: item.snippet, isHTML: false)
        let oldKey = TranslationCacheKey(accountID: item.accountID, mailID: ListTranslationCache.cacheMailID(item.id), bodyHash: oldHash, configuration: config)
        let wholeKey = TranslationCacheKey(accountID: item.accountID, mailID: item.id, bodyHash: oldHash, configuration: config)
        let cache = SQLiteTranslationCache(path: ":memory:")
        let oldValue = CachedTranslation(subject: "old", body: "old")
        try await cache.put(oldValue, for: try await cache.begin(oldKey), validated: true)
        try await cache.put(oldValue, for: try await cache.begin(wholeKey), validated: true)
        let result = await ListBatchTranslator().run(rows: [item], policy: policy, configuration: config, cache: cache,
            translator: SyntheticTranslator(replacements: [item.subject: "2026年"]), confirm: { _, _ in true })
        XCTAssertEqual(result.requestCount, 1)
        XCTAssertEqual(result.translations[item.id]?.subject, "2026年")
        let whole = try await cache.get(wholeKey)
        XCTAssertEqual(whole, oldValue)
    }
}

private final class V6Log: TranslationLogging, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private var summaries: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return entries }
    var infoLines: [String] { lock.lock(); defer { lock.unlock() }; return summaries }
    func info(_ message: String) { lock.lock(); defer { lock.unlock() }; summaries.append(message) }
    func error(_ message: String) { lock.lock(); defer { lock.unlock() }; entries.append(message) }
}
private enum V6CacheFault { case get, begin, write }
private actor V6FaultCache: TranslationCache {
    let fault: V6CacheFault
    let memory = SQLiteTranslationCache(path: ":memory:")
    init(fault: V6CacheFault) { self.fault = fault }
    func get(_ key: TranslationCacheKey) async throws -> CachedTranslation? {
        if fault == .get { throw TranslationError.network("private-account") }
        return try await memory.get(key)
    }
    func begin(_ key: TranslationCacheKey) async throws -> SQLiteTranslationCache.Ticket {
        if fault == .begin { throw TranslationError.network("private-account") }
        return try await memory.begin(key)
    }
    func put(_ value: CachedTranslation, for ticket: SQLiteTranslationCache.Ticket, validated: Bool) async throws {
        try await memory.put(value, for: ticket, validated: validated)
    }
    func putAll(_ entries: [(value: CachedTranslation, ticket: SQLiteTranslationCache.Ticket)], validated: Bool) async throws {
        throw TranslationError.network("private-account")
    }
    func clear() async throws { try await memory.clear() }
    func purge(accountID: String) async throws { try await memory.purge(accountID: accountID) }
}

private struct SyntheticPolicy: TranslationPolicy {
    func permission(forAccount accountID: String) -> TranslationPermission { .allowed }
}
private struct SyntheticKey: KeyStore {
    func apiKey() throws -> String? { "synthetic-only" }
    func setAPIKey(_ value: String) -> Bool { false }
}
private struct SyntheticLog: TranslationLogging {
    func info(_ message: String) {}
    func error(_ message: String) {}
}
private actor SyntheticWaits {
    var delays: [Double] = []
    func record(_ delay: Double) { delays.append(delay) }
}
private actor SyntheticTranslator: SegmentTranslator {
    var calls: [[TranslationSegment]] = []
    var peak = 0
    private var active = 0
    private var failSubjects: [String: [TranslationError]]
    private let replacements: [String: String]
    private var hook: (@Sendable () async throws -> Void)?
    init(failSubjects: [String: [TranslationError]] = [:], replacements: [String: String] = [:],
         hook: (@Sendable () async throws -> Void)? = nil) {
        self.failSubjects = failSubjects; self.replacements = replacements; self.hook = hook
    }
    func translate(_ segments: [TranslationSegment]) async throws -> [TranslationSegment] {
        calls.append(segments); active += 1; peak = max(peak, active)
        defer { active -= 1 }
        let action = hook; hook = nil
        try await action?()
        try await Task.sleep(for: .milliseconds(2))
        if let subject = segments.first?.text, var errors = failSubjects[subject], !errors.isEmpty {
            let error = errors.removeFirst(); failSubjects[subject] = errors; throw error
        }
        return segments.map { .init(id: $0.id, text: replacements[$0.text] ?? "译:" + $0.text) }
    }
}
private actor SyntheticGate: SegmentTranslator {
    private let started: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    init(started: XCTestExpectation) { self.started = started }
    func translate(_ segments: [TranslationSegment]) async throws -> [TranslationSegment] {
        await withCheckedContinuation { continuation in
            self.continuation = continuation; started.fulfill()
        }
        return segments.map { .init(id: $0.id, text: "译:" + $0.text) }
    }
    func resume() { continuation?.resume(); continuation = nil }
}
private actor SyntheticHTTPTransport: HTTPTransport {
    var requests: [URLRequest] = []
    private var rateLimitedSubject: String?
    init(rateLimitedSubject: String? = nil) { self.rateLimitedSubject = rateLimitedSubject }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let messages = body["messages"] as! [[String: String]]
        let items = try JSONDecoder().decode([TranslationItem].self, from: Data(messages[1]["content"]!.utf8))
        if let target = rateLimitedSubject, items.contains(where: { $0.t == target }) {
            rateLimitedSubject = nil
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "3"])!)
        }
        let output = items.map { TranslationItem(i: $0.i, t: "译:" + $0.t) }
        let content = String(decoding: try JSONEncoder().encode(output), as: UTF8.self)
        let data = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]])
        return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private struct SyntheticMalformedTranslator: SegmentTranslator {
    enum Mode { case crossRowIDs, emptyField, duplicateID }
    let mode: Mode
    func translate(_ segments: [TranslationSegment]) async throws -> [TranslationSegment] {
        switch mode {
        case .crossRowIDs: return segments.map { .init(id: $0.id + 2, text: "不属于本行") }
        case .emptyField: return segments.map { .init(id: $0.id, text: "   ") }
        case .duplicateID: return segments.map { .init(id: segments[0].id, text: $0.text) }
        }
    }
}

private struct V9CountingPolicy: TranslationPolicy {
    func permission(forAccount accountID: String) -> TranslationPermission { accountID == "blocked.invalid" ? .disabled : .allowed }
}

/// Returns a cached value even after cancellation to exercise the caller's stale-hit guard.
private actor V9GatedCache: TranslationCache {
    private let started: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    init(started: XCTestExpectation) { self.started = started }
    func get(_ key: TranslationCacheKey) async throws -> CachedTranslation? {
        await withCheckedContinuation { continuation in self.continuation = continuation; started.fulfill() }
        return CachedTranslation(subject: "缓存主题", body: "缓存摘要")
    }
    func resume() { continuation?.resume(); continuation = nil }
    func begin(_ key: TranslationCacheKey) async throws -> SQLiteTranslationCache.Ticket { throw CancellationError() }
    func put(_ value: CachedTranslation, for ticket: SQLiteTranslationCache.Ticket, validated: Bool) async throws { throw CancellationError() }
    func putAll(_ entries: [(value: CachedTranslation, ticket: SQLiteTranslationCache.Ticket)], validated: Bool) async throws { throw CancellationError() }
    func clear() async throws {}
    func purge(accountID: String) async throws {}
}
