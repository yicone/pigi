import Foundation
import NaturalLanguage

/// A local high-risk data guard, not semantic verification. Ordinary numbers, dates,
/// identifiers and prose are deliberately outside this contract.
enum ListTranslationQuantities {
    private struct Quantity: Hashable {
        let value: String
        let unit: String
    }

    enum Comparison { case equal, sourceUncertain, translationUncertain, mismatch }

    static func matches(source: String, translation: String) -> Bool {
        comparison(source: source, translation: translation) == .equal
    }

    static func comparison(source: String, translation: String) -> Comparison {
        let format = sourceFormat(source)
        guard let original = quantities(source, format: format) else { return .sourceUncertain }
        guard let translated = quantities(translation, format: format) else { return .translationUncertain }
        return original == translated ? .equal : .mismatch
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

    // ASCII aliases are matched case-insensitively; Chinese aliases may touch prose.
    // Different units retain distinct identities: no implicit unit or currency conversion.
    private static let currencies: [String: String] = [
        "$": "USD", "US$": "USD", "USD": "USD", "美元": "USD", "美金": "USD",
        "dollar": "USD", "dollars": "USD",
        "€": "EUR", "EUR": "EUR", "euro": "EUR", "euros": "EUR", "欧元": "EUR", "歐元": "EUR",
        "£": "GBP", "GBP": "GBP", "英镑": "GBP", "英鎊": "GBP",
        "¥": "yen-or-yuan", "￥": "yen-or-yuan",
        "CNY": "CNY", "RMB": "CNY", "人民币": "CNY", "人民幣": "CNY", "元": "CNY",
        "JPY": "JPY", "日元": "JPY", "日圓": "JPY", "yen": "JPY", "yuan": "CNY",
        "HK$": "HKD", "HKD": "HKD", "港元": "HKD",
        "CAD": "CAD", "AUD": "AUD", "CHF": "CHF", "SGD": "SGD", "新加坡元": "SGD",
        "NZD": "NZD", "KRW": "KRW", "INR": "INR"
    ]

    private static let physicalUnits: [String: String] = [
        "kg": "kg", "kilogram": "kg", "kilograms": "kg", "千克": "kg", "公斤": "kg",
        "g": "g", "gram": "g", "grams": "g", "克": "g", "mg": "mg", "毫克": "mg",
        "lb": "lb", "lbs": "lb", "pound": "lb", "pounds": "lb", "磅": "lb",
        "oz": "oz", "ounce": "oz", "ounces": "oz", "盎司": "oz",
        "ton": "ton", "tons": "ton", "吨": "ton", "噸": "ton", "斤": "jin", "两": "liang", "兩": "liang",
        "km": "km", "kilometer": "km", "kilometers": "km", "公里": "km", "千米": "km",
        "m": "m", "meter": "m", "meters": "m", "米": "m",
        "cm": "cm", "厘米": "cm", "mm": "mm", "毫米": "mm",
        "mi": "mi", "mile": "mi", "miles": "mi", "英里": "mi",
        "yd": "yd", "yard": "yd", "yards": "yd", "码": "yd", "碼": "yd",
        "ft": "ft", "foot": "ft", "feet": "ft", "英尺": "ft", "inch": "inch", "inches": "inch", "英寸": "inch",
        "l": "l", "liter": "l", "liters": "l", "litre": "l", "litres": "l", "升": "l", "ℓ": "l",
        "ml": "ml", "毫升": "ml", "gal": "gal", "gallon": "gal", "gallons": "gal", "加仑": "gal", "加侖": "gal",
        "pt": "pt", "pint": "pt", "pints": "pt",
        "°C": "C", "℃": "C", "°F": "F", "℉": "F",
        "KB": "KB", "MB": "MB", "GB": "GB", "TB": "TB",
        "KB/s": "KB/s", "MB/s": "MB/s", "GB/s": "GB/s", "TB/s": "TB/s", "Mbps": "Mbps"
    ]

    private static let periods = [
        "year": "year", "years": "year", "年": "year",
        "month": "month", "months": "month", "月": "month",
        "week": "week", "weeks": "week", "周": "week", "週": "week",
        "day": "day", "days": "day", "天": "day", "日": "day"
    ]

    private static func alternatives(_ aliases: [String: String]) -> String {
        aliases.keys.sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count }
            .map { alias in
                let literal = NSRegularExpression.escapedPattern(for: alias)
                if alias == "m" { return literal + "(?![A-Za-z])" } // 1M is an ordinary scale abbreviation.
                return alias.last?.isASCII == true && alias.last?.isLetter == true
                    ? "(?i:" + literal + ")(?![A-Za-z])" : literal
            }.joined(separator: "|")
    }

    private static func identity(_ alias: String, in aliases: [String: String]) -> String? {
        aliases[alias] ?? aliases.first { $0.key.lowercased() == alias.lowercased() }?.value
    }

    private static func first(_ pattern: String, in text: String) -> NSTextCheckingResult? {
        let regex = try! NSRegularExpression(pattern: pattern)
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func quantities(_ raw: String, format: Format) -> [Quantity: Int]? {
        // Width folding only; never compatibility-fold away illegal unit notation.
        let text = String(String.UnicodeScalarView(raw.unicodeScalars.map { scalar in
            if (0xFF01...0xFF5E).contains(scalar.value) { return UnicodeScalar(scalar.value - 0xFEE0)! }
            if scalar.value == 0x3000 { return UnicodeScalar(0x20)! }
            return scalar
        }))
        let ns = text as NSString
        let currency = alternatives(currencies)
        let unit = alternatives(physicalUnits)
        let period = alternatives(periods)
        let numbers = try! NSRegularExpression(pattern: #"[+−-]?(?:\p{Nd}+(?:[.,'’\u00a0\u202f]\p{Nd}+)*|[.,]\p{Nd}+(?:[.,'’\u00a0\u202f]\p{Nd}+)*)(?:[eE][+−-]?\p{Nd}+)?"#)
        var result: [Quantity: Int] = [:]
        for match in numbers.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let before = ns.substring(to: match.range.location)
            let after = ns.substring(from: NSMaxRange(match.range))
            let prefix = first("(?<![A-Za-z])([+−-]?)(" + currency + #")\s*$"#, in: before)
            let suffix = first(#"^\s*("# + currency + "|" + unit + ")", in: after)
            // No explicit high-risk quantity: don't parse or reject ordinary digits.
            guard prefix != nil || suffix != nil else { continue }
            var value = ns.substring(with: match.range)
            var identities: [String] = []
            var isCurrency = false
            var preceding = before
            var following = after
            if let prefix {
                let pre = before as NSString
                let sign = pre.substring(with: prefix.range(at: 1))
                if !sign.isEmpty {
                    guard !["+", "−", "-"].contains(value.first.map(String.init) ?? "") else { return nil }
                    value = sign + value
                }
                identities.append(identity(pre.substring(with: prefix.range(at: 2)), in: currencies)!)
                isCurrency = true
                preceding = pre.substring(to: prefix.range.location)
            }
            if let suffix {
                let post = after as NSString
                let alias = post.substring(with: suffix.range(at: 1))
                if let id = identity(alias, in: currencies) {
                    identities.append(id); isCurrency = true
                } else { identities.append(identity(alias, in: physicalUnits)!) }
                following = post.substring(from: NSMaxRange(suffix.range))
            }
            guard Set(identities).count == 1, let decimal = decimal(value, format: format) else { return nil }
            var billing = ""
            if isCurrency {
                if let p = first(#"^\s*/\s*("# + period + ")", in: following) {
                    let post = following as NSString
                    billing = "/" + identity(post.substring(with: p.range(at: 1)), in: periods)!
                    following = post.substring(from: NSMaxRange(p.range))
                }
                if let p = first("每(" + period + #")\s*$"#, in: preceding) {
                    let pre = preceding as NSString
                    let leading = "/" + identity(pre.substring(with: p.range(at: 1)), in: periods)!
                    guard billing.isEmpty || billing == leading else { return nil }
                    billing = leading
                }
            }
            // Illegal powers/combining marks and unsupported compounds stay closed,
            // including when whitespace separates them from an explicit unit.
            let rest = following.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = rest.indices.first, unitCharacter(in: rest, at: index) == .notation { return nil }
            // Attached Latin continuations after symbols (e.g. °Cfoo) are unsupported.
            if let first = following.first, !first.isWhitespace, first.isLetter,
               (String(first).range(of: "\\p{Han}", options: .regularExpression) == nil || following.hasPrefix("力")) { return nil }
            result[Quantity(value: decimal, unit: identities[0] + billing), default: 0] += 1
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

    private static func decimal(_ raw: String, format: Format) -> String? {
        var number = raw.replacingOccurrences(of: "−", with: "-")
        var sign = ""
        if number.hasPrefix("-") || number.hasPrefix("+") { sign = String(number.removeFirst()) }
        // A leading decimal separator cannot be a thousands separator. Keep that
        // explicit format even for three fractional digits or decimal-comma sources.
        let decimalFormat: Format
        if number.hasPrefix(".") || number.hasPrefix(",") {
            decimalFormat = number.hasPrefix(".") ? .decimalPoint : .decimalComma
            number = "0" + number
        } else {
            decimalFormat = format
        }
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
                guard decimalFormat != .unknown,
                      (decimalFormat == .decimalPoint ? separator == "," : separator == "."),
                      let parsed = grouped(number, separator: separator) else { return nil }
                integer = parsed
            } else {
                guard parts.count == 2, !parts[1].isEmpty else { return nil }
                // A zero integer part denotes a fraction, not a thousands group;
                // .500 and 0.500 must keep the same value in either source locale.
                if parts[1].count == 3 && parts[0] != "0" {
                    guard decimalFormat != .unknown else { return nil }
                    if decimalFormat == .decimalPoint ? separator == "," : separator == "." {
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
