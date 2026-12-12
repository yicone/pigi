import Foundation
import NaturalLanguage

/// A conservative, local data guard, NOT semantic verification. Compare complete decimal strings
/// and adjacent currency/unit identities per field. Unknown notation abstains instead of guessing.
enum ListTranslationQuantities {
    private struct Quantity: Hashable {
        let value: String
        let unit: String
    }

    static func matches(source: String, translation: String) -> Bool {
        comparison(source: source, translation: translation) == .equal
    }

    enum Comparison { case equal, sourceUncertain, translationUncertain, mismatch }

    static func comparison(source: String, translation: String) -> Comparison {
        let locale = sourceFormat(source)
        guard let original = quantities(source, format: locale) else { return .sourceUncertain }
        guard let translated = quantities(translation, format: locale) else { return .translationUncertain }
        if original == translated { return .equal }
        // Bilingual addresses may repeat an ordinary integer. Only allow removal of
        // duplicate occurrences, never a new value, an added occurrence, or a typed quantity.
        let bilingual = source.range(of: "[A-Za-z]", options: .regularExpression) != nil
            && source.range(of: "\\p{Han}", options: .regularExpression) != nil
            && source.range(of: #"[0-9][.,'’\u00a0\u202f][0-9]"#, options: .regularExpression) == nil
        let chineseTranslation = translation.range(of: "\\p{Han}", options: .regularExpression) != nil
            && translation.unicodeScalars.allSatisfy { scalar in
                // Han plus non-letter punctuation/digits only. Reject foreign letters
                // and combining marks regardless of script, including non-ASCII Latin.
                guard CharacterSet.letters.contains(scalar) || CharacterSet.nonBaseCharacters.contains(scalar) else { return true }
                return String(scalar).range(of: "\\p{Han}", options: .regularExpression) != nil
            }
        guard bilingual, chineseTranslation, Set(original.keys) == Set(translated.keys) else { return .mismatch }
        return original.allSatisfy { quantity, count in
            let other = translated[quantity]!
            if quantity.unit.isEmpty, quantity.value.allSatisfy(\.isNumber) {
                return other > 0 && other <= count
            }
            return other == count
        } ? .equal : .mismatch
    }

    private enum Format { case decimalPoint, decimalComma, unknown }

    private static func sourceFormat(_ text: String) -> Format {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2).sorted { $0.value > $1.value }
        guard let (language, confidence) = hypotheses.first, confidence >= 0.60,
              confidence - (hypotheses.dropFirst().first?.value ?? 0) >= 0.30 else { return .unknown }
        switch language {
        case .german, .french, .spanish, .italian, .portuguese: return .decimalComma
        case .english, .simplifiedChinese, .traditionalChinese, .japanese: return .decimalPoint
        default: return .unknown
        }
    }

    private static let unitAliases: [String: String] = [
        "$": "USD", "US$": "USD", "USD": "USD", "美元": "USD", "美金": "USD",
        "€": "EUR", "EUR": "EUR", "Euro": "EUR", "euro": "EUR", "euros": "EUR", "欧元": "EUR", "歐元": "EUR",
        "£": "GBP", "GBP": "GBP", "英镑": "GBP", "英鎊": "GBP",
        "¥": "yen-or-yuan", "￥": "yen-or-yuan", "CNY": "CNY", "人民币": "CNY", "人民幣": "CNY", "元": "CNY",
        "JPY": "JPY", "日元": "JPY", "日圓": "JPY", "CAD": "CAD", "AUD": "AUD", "CHF": "CHF",
        "SGD": "SGD", "新加坡元": "SGD", "HKD": "HKD", "港元": "HKD", "NZD": "NZD", "KRW": "KRW", "INR": "INR",
        "%": "%", "％": "%", "percent": "%", "折": "折",
        "kg": "kg", "kilograms": "kg", "千克": "kg", "公斤": "kg",
        "g": "g", "grams": "g", "克": "g", "mg": "mg", "毫克": "mg",
        "km": "km", "公里": "km", "千米": "km", "m": "m", "米": "m", "cm": "cm", "厘米": "cm",
        "GB": "GB", "MB": "MB", "TB": "TB", "KB": "KB", "GB/s": "GB/s", "Mbps": "Mbps",
        "hours": "hour", "hour": "hour", "小时": "hour", "小時": "hour",
        "seconds": "second", "second": "second", "sec": "second", "秒": "second",
        "days": "day", "day": "day", "天": "day", "months": "month", "month": "month", "个月": "month", "月": "month",
        "years": "year", "year": "year", "年": "year", "°C": "C", "℃": "C", "°F": "F", "℉": "F"
    ]

    private static let currencyUnits: Set<String> = ["USD", "EUR", "GBP", "yen-or-yuan", "CNY", "JPY", "CAD", "AUD", "CHF", "SGD", "HKD", "NZD", "KRW", "INR"]

    // These are closed grammars, not punctuation exemptions. Every consumed token is
    // retained with its type and complete identity, including date components and timezone.
    private static func structured(_ raw: String, original: String, format: Format) -> (String, [Quantity: Int]) {
        let text = raw as NSString
        // Width folding above preserves UTF-16 offsets. Identifiers/hashes retain their
        // original characters; numeric formatting normalisation is not an ID exemption.
        let originalText = original as NSString
        var spans: [NSRange] = []
        var result: [Quantity: Int] = [:]
        let identifierPrefix = #"(?:#\s*|(?:编号|收据号|订单号|单号)\s*:?\s*)"#
        let identifierBody = #"[0-9]+(?:-[0-9]+)*"#
        // Bare identifiers need at least three groups; a two-number range is not an ID.
        let bareIdentifier = #"[0-9]+(?:-[0-9]+){2,}"#
        let identifierEnd = #"(?![A-Za-z0-9_./−+^-]|[\p{M}\p{Lm}\p{Sm}\p{No}])"#
        let nextIdentifier = "(?:" + identifierPrefix + identifierBody + "|" + bareIdentifier + ")" + identifierEnd
        let slashSeparator = try! NSRegularExpression(pattern: #"^[ \t]+/[ \t]+(?="# + nextIdentifier + ")")
        let colonSeparator = try! NSRegularExpression(pattern: #"^[ \t]*:[ \t]*(?=[\p{Latin}\p{Han}])"#)
        func extract(_ pattern: String, allowsTrailingEllipsis: Bool = false, allowsIdentifierSeparators: Bool = false, _ identity: (NSTextCheckingResult) -> Quantity?) {
            let regex = try! NSRegularExpression(pattern: pattern)
            for match in regex.matches(in: raw, range: NSRange(location: 0, length: text.length)) {
                guard !spans.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                      let token = identity(match) else { continue }
                var tail = text.substring(from: NSMaxRange(match.range))
                var consumed = match.range
                var followedByIdentifier = false
                if allowsIdentifierSeparators {
                    let range = NSRange(location: 0, length: (tail as NSString).length)
                    // Consume separators only AFTER a complete ID. Slash requires another
                    // complete ID; colon requires prose, never another number/time/price.
                    if let separator = slashSeparator.firstMatch(in: tail, range: range) {
                        consumed.length += separator.range.length
                        tail = (tail as NSString).substring(from: separator.range.length)
                        followedByIdentifier = true
                    } else if let separator = colonSeparator.firstMatch(in: tail, range: range) {
                        let rest = (tail as NSString).substring(from: separator.range.length)
                        guard ordinaryProse(String(unitToken(in: rest))) else { continue }
                        consumed.length += separator.range.length
                        tail = rest
                    }
                }
                // Only a terminal identifier preview may end in an ellipsis. Never
                // discard a number, unit, or notation following that ellipsis.
                if allowsTrailingEllipsis, ["…", "..."].contains(tail.trimmingCharacters(in: .whitespacesAndNewlines)) { tail = "" }
                if !followedByIdentifier, let first = tail.first, !first.isWhitespace, first.isLetter,
                   !ordinaryProse(String(unitToken(in: tail))) { continue }
                let trimmedTail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
                if !followedByIdentifier, !trimmedTail.isEmpty, unitCharacter(in: trimmedTail, at: trimmedTail.startIndex) == .notation { continue }
                spans.append(consumed)
                result[token, default: 0] += 1
            }
        }
        func group(_ match: NSTextCheckingResult, _ index: Int) -> String {
            match.range(at: index).location == NSNotFound ? "" : text.substring(with: match.range(at: index))
        }
        func literal(_ match: NSTextCheckingResult, _ index: Int) -> String {
            originalText.substring(with: match.range(at: index))
        }
        func integer(_ match: NSTextCheckingResult, _ index: Int) -> String {
            String(Int(group(match, index)) ?? 0)
        }
        // ASCII token boundaries prevent recognising a date/hash inside an unknown unit.
        let left = #"(?<![A-Za-z0-9_+−.$¥€£/-])"#
        let right = #"(?![A-Za-z0-9_./−+^-]|[\p{M}\p{Lm}\p{Sm}\p{No}])"#
        // Closed price-per-period grammar. Bind the currency AND billing period to
        // the complete signed decimal; annual/monthly prices cannot interchange.
        let currencies = unitAliases.keys.filter { currencyUnits.contains(unitAliases[$0]!) }
            .sorted { $0.count > $1.count }.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        let amount = #"[+−-]?[0-9]+(?:[.,'’\u00a0\u202f][0-9]+)*"#
        let periods = ["year": "year", "年": "year", "month": "month", "月": "month",
                       "week": "week", "周": "week", "週": "week", "day": "day", "天": "day", "日": "day"]
        let period = "(?:year|month|week|day|年|月|周|週|天|日)"
        func price(_ value: String, _ currency: String, _ period: String) -> Quantity? {
            guard let value = decimal(value, format: format), let currency = unitAliases[currency],
                  let period = periods[period] else { return nil }
            return Quantity(value: value, unit: currency + "/" + period)
        }
        extract(left + "([+−-]?)(" + currencies + ")\\s*(" + amount + ")\\s*/\\s*(" + period + ")" + right) { m in
            // A sign may precede the currency OR amount, never both.
            let sign = group(m, 1), value = group(m, 3)
            guard sign.isEmpty || !["+", "−", "-"].contains(value.first.map(String.init) ?? "") else { return nil }
            return price(sign + value, group(m, 2), group(m, 4))
        }
        extract(left + "(" + amount + ")\\s*(" + currencies + ")\\s*/\\s*(" + period + ")" + right) { m in
            price(group(m, 1), group(m, 2), group(m, 3))
        }
        extract(left + "每(" + period + ")\\s*(" + amount + ")\\s*(" + currencies + ")" + right) { m in
            price(group(m, 2), group(m, 3), group(m, 1))
        }
        // Scale letters are typed, case-sensitive quantities, not identifier exemptions.
        extract(left + "(" + amount + ")([KMB])" + right) { m in
            guard let value = decimal(group(m, 1), format: format) else { return nil }
            return Quantity(value: value, unit: "scale:" + group(m, 2))
        }

        let monthNames = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
        let englishDate = #"(?i:Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:tember)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\s+[0-9]{1,2},?\s+[0-9]{4}"#
        let chineseDate = #"[0-9]{4}\s*年\s*[0-9]{1,2}月\s*[0-9]{1,2}日"#
        let isoDate = #"[0-9]{4}-[0-9]{2}-[0-9]{2}"#
        let date = "(?:" + englishDate + "|" + chineseDate + "|" + isoDate + ")"
        func dateIdentity(_ raw: String) -> String? {
            let numbers = raw.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init)
            let year: Int, month: Int, day: Int
            if let first = raw.first, first.isASCII, first.isLetter {
                let name = raw.prefix(while: { $0.isLetter }).lowercased()
                guard numbers.count == 2, let index = monthNames.firstIndex(where: { $0 == name || $0.prefix(3) == name }) else { return nil }
                year = numbers[1]; month = index + 1; day = numbers[0]
            } else {
                guard numbers.count == 3 else { return nil }
                year = numbers[0]; month = numbers[1]; day = numbers[2]
            }
            guard (1...12).contains(month), (1...31).contains(day) else { return nil }
            return "\(year)-\(month)-\(day)"
        }
        // Consume the entire range, including its connector. This preserves endpoint
        // order without treating arbitrary dashes or Unicode math as safe punctuation.
        extract(left + "(" + date + ")\\s*(?:–|—|至|到| +to +| +- +)\\s*(" + date + ")" + right) { m in
            guard let start = dateIdentity(group(m, 1)), let end = dateIdentity(group(m, 2)) else { return nil }
            return Quantity(value: start + "/" + end, unit: "date-range")
        }
        extract(left + "(" + englishDate + ")" + right) { m in
            dateIdentity(group(m, 1)).map { Quantity(value: $0, unit: "date") }
        }
        extract(left + #"([0-9]{4})-([0-9]{2})-([0-9]{2})"# + right) { m in
            guard (1...12).contains(Int(group(m, 2)) ?? 0), (1...31).contains(Int(group(m, 3)) ?? 0) else { return nil }
            return Quantity(value: "\(integer(m, 1))-\(integer(m, 2))-\(integer(m, 3))", unit: "date")
        }
        extract(left + #"([0-9]{4})\s*年\s*([0-9]{1,2})月\s*([0-9]{1,2})日"# + right) { m in
            guard (1...12).contains(Int(group(m, 2)) ?? 0), (1...31).contains(Int(group(m, 3)) ?? 0) else { return nil }
            return Quantity(value: "\(integer(m, 1))-\(integer(m, 2))-\(integer(m, 3))", unit: "date")
        }
        extract(left + #"([0-9]{2}):([0-9]{2})(?::([0-9]{2}))?(?:[ \t]+((?i:UTC|GMT|PST|PDT|MST|MDT|CST|CDT|EST|EDT|CET|CEST|EET|EEST|JST|KST|IST|HKT|SGT|AEST|AEDT)|[A-Z]{2,5}))?+"# + right) { m in
            guard (0...23).contains(Int(group(m, 1)) ?? -1), (0...59).contains(Int(group(m, 2)) ?? -1),
                  group(m, 3).isEmpty || (0...59).contains(Int(group(m, 3)) ?? -1) else { return nil }
            return Quantity(value: "\(integer(m, 1)):\(integer(m, 2)):\(group(m, 3).isEmpty ? "absent" : integer(m, 3)):\(group(m, 4))", unit: "time")
        }
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        extract(left + #"(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) +([0-9]{1,2})"# + right) { m in
            guard (1...31).contains(Int(group(m, 2)) ?? 0) else { return nil }
            return Quantity(value: "\(months.firstIndex(of: group(m, 1))! + 1)-\(integer(m, 2))", unit: "month-day")
        }
        extract(left + #"([0-9]{1,2})月\s*([0-9]{1,2})日"# + right) { m in
            guard (1...12).contains(Int(group(m, 1)) ?? 0), (1...31).contains(Int(group(m, 2)) ?? 0) else { return nil }
            return Quantity(value: "\(integer(m, 1))-\(integer(m, 2))", unit: "month-day")
        }
        extract(#"\b(?:for|in) +([0-9]{4})"# + right) { m in
            // A card ending in four digits is not a calendar expression.
            let context = text.substring(to: m.range.location)
            guard context.range(of: #"(?i:ending)\s+$"#, options: .regularExpression) == nil else { return nil }
            return Quantity(value: integer(m, 1), unit: "calendar-year")
        }
        extract(left + #"([0-9]{4})\s*年"# + right) { m in Quantity(value: integer(m, 1), unit: "calendar-year") }
        // Prefix spelling may change; the original identifier body is always exact.
        let identifierRight = "(?:" + right + #"|(?=\.\.\.\s*$))"#
        extract(left + identifierPrefix + "(" + identifierBody + ")" + identifierRight,
                allowsTrailingEllipsis: true, allowsIdentifierSeparators: true) { m in
            Quantity(value: literal(m, 1), unit: "identifier")
        }
        extract(left + "(" + bareIdentifier + ")" + identifierRight,
                allowsTrailingEllipsis: true, allowsIdentifierSeparators: true) { m in
            Quantity(value: literal(m, 1), unit: "identifier")
        }
        // A truncated bare number still retains every available digit and its sign.
        // Typed amounts/units cannot enter this grammar through the token boundary.
        extract(left + "(" + amount + #")(?=…\s*$|\.\.\.\s*$)"#, allowsTrailingEllipsis: true) { m in
            guard let value = decimal(group(m, 1), format: format) else { return nil }
            return Quantity(value: value, unit: "")
        }
        extract(left + #"([A-Z]{2,10}-[0-9]+(?:-[0-9]+)+)"# + right) { m in
            Quantity(value: literal(m, 1), unit: "identifier")
        }
        // Mixed hex needs both letters and digits. Pure hex requires explicit hash context
        // on BOTH sides; otherwise an ordinary number remains an ordinary quantity.
        extract(left + #"([0-9a-f]{6,40})"# + right) { m in
            let value = group(m, 1)
            let context = text.substring(to: m.range.location)
            let explicit = context.range(of: #"(?:[Cc]ommit|[Hh]ash|提交|哈希)\s*$"#, options: .regularExpression) != nil
            guard (value.contains(where: { $0.isNumber }) && value.contains(where: { $0.isLetter })) || explicit else { return nil }
            return Quantity(value: literal(m, 1), unit: "hash")
        }
        let masked = NSMutableString(string: raw)
        for span in spans.sorted(by: { $0.location > $1.location }) {
            masked.replaceCharacters(in: span, with: String(repeating: " ", count: span.length))
        }
        return (masked as String, result)
    }

    private static let proseWords: Set<String> = ["times", "items", "failed", "completed"]
    // High-risk unknown measurements remain unsupported, even if their values match.
    private static let unsupportedUnits: Set<String> = [
        "磅", "吨", "噸", "斤", "两", "兩", "升", "毫升", "英里", "英寸", "英尺", "加仑", "加侖", "盎司",
        "lbs", "lb", "oz", "mi", "yd", "ft", "gal", "pt", "δραμ",
        "pound", "pounds", "ounce", "ounces", "mile", "miles", "yard", "yards", "foot", "feet",
        "inch", "inches", "gallon", "gallons", "liter", "liters", "litre", "litres", "ml", "l",
        "dollar", "dollars", "yen", "yuan"
    ]

    private static func ordinaryProse(_ token: String) -> Bool {
        guard !token.isEmpty else { return true }
        if unitAliases[token] != nil { return false }
        // Preview ellipses may terminate ordinary prose, never a physical unit or
        // unknown notation. Re-enter the same checks before accepting the base word.
        for ellipsis in ["…", "..."] where token.hasSuffix(ellipsis) {
            let base = String(token.dropLast(ellipsis.count))
            return !base.isEmpty && ordinaryProse(base)
        }
        // A failed scale token cannot hide an attached unit as an ordinary word.
        if let first = token.first, "KMB".contains(first), token.count > 1,
           !ordinaryProse(String(token.dropFirst())) { return false }
        // Folding is used only to reject unit spellings, never to assign an identity:
        // e.g. MB and mb must not become interchangeable quantities.
        let folded = token.lowercased()
        if unsupportedUnits.contains(where: { unit in
            if unit.first?.isASCII == true {
                guard folded.hasPrefix(unit.lowercased()) else { return false }
                let next = folded.dropFirst(unit.count).first
                return next == nil || next?.isASCII != true || next?.isLetter != true
            }
            let afterCounter = token.drop(while: { "个個次条條封项項".contains($0) })
            return token.hasPrefix(unit) || afterCounter.hasPrefix(unit)
        }) { return false }
        // Known units cannot hide compounds, powers, or unknown continuations in prose.
        if unitAliases.keys.contains(where: { unit in
            guard folded.unicodeScalars.starts(with: unit.lowercased().unicodeScalars) else { return false }
            // A single Latin letter can also start an ordinary word (messages, grams).
            let continuation = token.unicodeScalars.dropFirst(unit.unicodeScalars.count).first
            let hasMark = continuation.map {
                [.nonspacingMark, .spacingMark, .enclosingMark].contains($0.properties.generalCategory)
            } ?? false
            return unit.count > 1 || unit.first?.isASCII != true || hasMark
        }) { return false }
        if token.range(of: "^[A-Z]{2,}|^[A-Z](?:$|[^A-Za-z])", options: .regularExpression) != nil { return false }
        // Ordinary Latin/Han words (including proper names and apostrophes) are prose.
        // Use the same Unicode classifier as unit scanning so marks cannot vanish here.
        for index in token.indices {
            if token[index] == "'" || token[index] == "’" { continue }
            guard unitCharacter(in: token, at: index) == .word else { return false }
            let c = token[index]
            guard c.isASCII || String(c).range(of: "\\p{Latin}|\\p{Han}", options: .regularExpression) != nil else { return false }
        }
        return true
    }

    private static func suffixUnit(_ token: String) -> String? {
        if unitAliases[token] != nil { return token }
        // A Chinese unit can touch ordinary Chinese prose; unsupported unit extensions
        // (公斤力 etc.) and Unicode notation are deliberately not treated as prose.
        for unit in unitAliases.keys.sorted(by: { $0.count > $1.count }) where token.hasPrefix(unit) {
            let rest = String(token.dropFirst(unit.count))
            if rest.first.map({ String($0).range(of: "\\p{Han}", options: .regularExpression) != nil }) == true,
               !rest.hasPrefix("力"), ordinaryProse(rest) { return unit }
        }
        return nil
    }

    private static func quantities(_ raw: String, format: Format) -> [Quantity: Int]? {
        // Fold only fullwidth ASCII and ideographic space. ICU width transforms can
        // canonically erase letterlike symbols (K -> K) before notation classification.
        let normalized = String(String.UnicodeScalarView(raw.unicodeScalars.map { scalar in
            if (0xFF01...0xFF5E).contains(scalar.value) { return UnicodeScalar(scalar.value - 0xFEE0)! }
            if scalar.value == 0x3000 { return UnicodeScalar(0x20)! }
            return scalar
        }))
        // Reject unsupported numeric notation before masking structured identities: a
        // long scientific number can also happen to spell a mixed hexadecimal token.
        if normalized.range(of: #"(?<![A-Za-z0-9_])[0-9]+(?:\.[0-9]+)?[eE][+−-]?[0-9]+(?![A-Za-z0-9_])|[+−-]\s+[0-9]"#, options: .regularExpression) != nil { return nil }
        let (text, structuredTokens) = structured(normalized, original: raw, format: format)
        // Unhandled numeral systems cannot be silently ignored.
        if text.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) && !(48...57).contains($0.value) }) { return nil }
        let numberPattern = #"[+−-]?[0-9]+(?:[.,'’\u00a0\u202f][0-9]+)*"#
        guard let regex = try? NSRegularExpression(pattern: numberPattern) else { return nil }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var result = structuredTokens
        let units = unitAliases.keys.sorted { $0.count > $1.count }
        for match in matches {
            let preceding = ns.substring(to: match.range.location).last
            let following = ns.substring(from: NSMaxRange(match.range))
            let rawNumber = ns.substring(with: match.range)
            // The only confirmed numeric identifier exception is the complete 2FA token.
            // Chinese prose can follow it, but ASCII token continuations (2FAX/2FA20) cannot.
            let identifierEnd = following.dropFirst(2).first
            let beginsToken = preceding.map { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")) } ?? true
            let endsToken = identifierEnd.map { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_")) } ?? true
            if rawNumber == "2", following.hasPrefix("FA"), beginsToken, endsToken { continue }
            guard let value = decimal(rawNumber, format: format) else { return nil }
            let before = ns.substring(to: match.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
            var start = following.startIndex
            while start < following.endIndex && unitCharacter(in: following, at: start) == .whitespace {
                start = following.index(after: start)
            }
            let after = String(following[start...])
            let prefix = units.first { unit in
                guard currencyUnits.contains(unitAliases[unit]!), before.hasSuffix(unit) else { return false }
                // Don't read the last 'm' in a preceding English word as metres.
                let rest = before.dropLast(unit.count)
                return unit.first?.isASCII != true || unit.first?.isLetter != true || rest.last?.isLetter != true
            }
            // A colon directly after a bare run number is a prose separator only
            // before a closed status word. Colons inside/after units remain unknown notation.
            let colonBody = following.hasPrefix(":") ? following.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let bareColon = proseWords.contains(String(unitToken(in: colonBody))) || ["失败", "完成"].contains(colonBody)
            var token = String(unitToken(in: after))
            if following.hasPrefix(":"), bareColon { token = "" }
            if let unit = suffixUnit(token) { token = unit }
            else if ordinaryProse(token) { token = "" }
            // Lookup the COMPLETE token. kg/s, m², 公斤力, etc. must not collapse to a
            // recognised prefix. Only explicitly supported complete units may be cached.
            let suffix = token.isEmpty ? nil : unitAliases[String(token)]
            if !token.isEmpty && suffix == nil { return nil }
            // Unknown ASCII prefixes are unsupported notation, not a reason to discard digits.
            if preceding?.isASCII == true, preceding?.isLetter == true, prefix == nil { return nil }
            let identities = [prefix.flatMap { unitAliases[$0] }, suffix].compactMap { $0 }
            guard Set(identities).count <= 1 else { return nil }
            // Detect unrecognised currency symbols; don't reduce them to a unitless number.
            if prefix == nil, before.last?.unicodeScalars.contains(where: CharacterSet.symbols.contains) == true { return nil }
            let quantity = Quantity(value: value, unit: identities.first ?? "")
            result[quantity, default: 0] += 1
        }
        return result
    }

    private enum UnitCharacter { case whitespace, terminator, word, notation }

    /// One classification for both attached and whitespace-separated notation. Anything
    /// outside ordinary prose/digits and explicit safe boundaries is unknown notation.
    private static func unitCharacter(in text: String, at index: String.Index) -> UnitCharacter {
        let character = text[index]
        let original = String(character)
        let canonical = original.precomposedStringWithCanonicalMapping
        let notation = original.unicodeScalars.contains { scalar in
            return (0x2070...0x209F).contains(scalar.value) // superscripts/subscripts
                || (0x2100...0x214F).contains(scalar.value) // letterlike symbols, before NFC
                || scalar.properties.isMath
                || [.modifierLetter, .modifierSymbol, .letterNumber, .otherNumber].contains(scalar.properties.generalCategory)
        } || canonical.unicodeScalars.contains {
            [.nonspacingMark, .spacingMark, .enclosingMark].contains($0.properties.generalCategory)
        }
        // Check marks BEFORE isWhitespace: a combining mark can attach to a space.
        // Canonical composition keeps ordinary accented prose such as e + acute valid.
        if notation { return .notation }
        if character.isWhitespace { return .whitespace }
        // Width normalisation also produces halfwidth ideographic punctuation ｡ and ､.
        let terminators = ",;!?，。；！？、｡､)]}）】」』"
        if terminators.contains(character) { return .terminator }
        if character == "." {
            let next = text.index(after: index)
            if next == text.endIndex || text[next].isWhitespace || terminators.contains(text[next]) { return .terminator }
        }
        // Compatibility presentations are detected for abstention, never folded into
        // ordinary letters. Pure Unicode whitespace was already handled above.
        if canonical.decomposedStringWithCompatibilityMapping != canonical.decomposedStringWithCanonicalMapping {
            return .notation
        }
        if character.isLetter || (character.isASCII && character.isNumber) { return .word }
        return .notation
    }

    /// Whitespace can end a unit before ordinary prose or another quantity. It cannot
    /// detach unknown punctuation/symbols/powers: kg#s and kg # s both stay unsupported.
    private static func unitToken(in text: String) -> Substring {
        var end = text.startIndex
        while end < text.endIndex {
            switch unitCharacter(in: text, at: end) {
            case .terminator:
                return text[..<end]
            case .whitespace:
                var next = end
                while next < text.endIndex && unitCharacter(in: text, at: next) == .whitespace { next = text.index(after: next) }
                guard next < text.endIndex, unitCharacter(in: text, at: next) == .notation else { return text[..<end] }
                // Keep the whitespace AND notation in the token; exact unit lookup rejects it.
                end = text.index(after: next)
            case .word, .notation:
                end = text.index(after: end)
            }
        }
        return text[..<end]
    }

    private static func decimal(_ raw: String, format: Format) -> String? {
        var number = raw.replacingOccurrences(of: "−", with: "-")
        var sign = ""
        if number.hasPrefix("-") || number.hasPrefix("+") { sign = String(number.removeFirst()) }
        // Space/apostrophe grouping has one explicit purpose and must be grouped in threes.
        for separator in ["'", "’", "\u{00a0}", "\u{202f}"] where number.contains(separator) {
            let groups = number.components(separatedBy: separator)
            guard let first = groups.first, (1...3).contains(first.count),
                  groups.dropFirst().allSatisfy({ $0.prefix(while: { $0.isNumber }).count == 3 }) else { return nil }
            number = groups.joined()
        }
        let dots = number.filter { $0 == "." }.count
        let commas = number.filter { $0 == "," }.count
        var integer: String
        var fraction = ""
        if dots > 0 && commas > 0 {
            // Both separators specify the notation: 1,299.50 or 1.299,50.
            let decimalSeparator: Character = number.lastIndex(of: ".")! > number.lastIndex(of: ",")! ? "." : ","
            let grouping: Character = decimalSeparator == "." ? "," : "."
            let parts = number.split(separator: decimalSeparator, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty, parts[1].allSatisfy(\.isNumber),
                  let parsed = grouped(String(parts[0]), separator: grouping) else { return nil }
            integer = parsed; fraction = String(parts[1])
        } else if dots + commas > 0 {
            let separator: Character = dots > 0 ? "." : ","
            let parts = number.split(separator: separator, omittingEmptySubsequences: false)
            if parts.count > 2 {
                guard format != .unknown,
                      (format == .decimalPoint ? separator == "," : separator == "."),
                      let parsed = grouped(number, separator: separator) else { return nil }
                integer = parsed
            } else {
                guard parts.count == 2, !parts[1].isEmpty else { return nil }
                if parts[1].count == 3 {
                    guard format != .unknown else { return nil }
                    if format == .decimalPoint ? separator == "," : separator == "." {
                        guard let parsed = grouped(number, separator: separator) else { return nil }
                        integer = parsed
                    } else { integer = String(parts[0]); fraction = String(parts[1]) }
                } else { integer = String(parts[0]); fraction = String(parts[1]) }
            }
        } else { integer = number }
        guard integer.allSatisfy(\.isNumber), fraction.allSatisfy(\.isNumber) else { return nil }
        integer = String(integer.drop(while: { $0 == "0" }))
        if integer.isEmpty { integer = "0" }
        while fraction.last == "0" { fraction.removeLast() }
        return sign + integer + (fraction.isEmpty ? "" : "." + fraction)
    }

    private static func grouped(_ text: String, separator: Character) -> String? {
        let groups = text.split(separator: separator, omittingEmptySubsequences: false)
        guard let first = groups.first, (1...3).contains(first.count), first.allSatisfy(\.isNumber),
              groups.dropFirst().allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isNumber) }) else { return nil }
        return groups.joined()
    }
}
