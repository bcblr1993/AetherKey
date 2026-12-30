import Foundation
import os

/// V-Mode calculation engine and macro expansion for AetherKey.
/// Supports safe recursive-descent mathematical evaluation, date/time/symbol macros, Chinese numerals, and RMB currency capitalization.
public final class VModeCalculator: Sendable {
    public static let shared = VModeCalculator()

    /// Thread-safe cached ICU formatters so keystroke queries avoid repeated `DateFormatter` allocations.
    private final class FormatterCache: @unchecked Sendable {
        let dateTimeISO = make("yyyy-MM-dd HH:mm:ss", locale: "en_US_POSIX")
        let dateTimeZh = make("yyyy年MM月dd日 HH:mm", locale: "zh_CN")
        let dateZhPadded = make("yyyy年MM月dd日", locale: "zh_CN")
        let dateZhCompact = make("yyyy年M月d日", locale: "zh_CN")
        let dateISO = make("yyyy-MM-dd", locale: "en_US_POSIX")
        let timeFull = make("HH:mm:ss", locale: "en_US_POSIX")
        let timeShort = make("HH:mm", locale: "en_US_POSIX")
        let weekdayZh = make("EEEE", locale: "zh_CN")
        let weekdayEn = make("EEEE", locale: "en_US")
        let iso8601: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.timeZone = .autoupdatingCurrent
            return f
        }()

        func formatISO8601(_ date: Date) -> String {
            let currentTZ = TimeZone.autoupdatingCurrent
            if iso8601.timeZone != currentTZ {
                iso8601.timeZone = currentTZ
            }
            return iso8601.string(from: date)
        }

        private static func make(_ format: String, locale: String) -> DateFormatter {
            let df = DateFormatter()
            df.locale = Locale(identifier: locale)
            df.timeZone = .autoupdatingCurrent
            df.dateFormat = format
            return df
        }
    }

    private let formatters = OSAllocatedUnfairLock(initialState: FormatterCache())

    private static let arrowSymbols: [(text: String, comment: String)] = [
        ("→", "右箭头"), ("←", "左箭头"), ("↑", "上箭头"), ("↓", "下箭头"),
        ("↔", "双向箭头"), ("⇒", "右双箭头"), ("⇔", "等价箭头"), ("↗", "右上箭头"), ("↘", "右下箭头")
    ]

    private static let mathSymbols: [(text: String, comment: String)] = [
        ("×", "乘号"), ("÷", "除号"), ("±", "正负号"), ("≈", "约等于"),
        ("≠", "不等于"), ("≤", "小于等于"), ("≥", "大于等于"), ("∞", "无穷"),
        ("√", "根号"), ("∑", "求和"), ("π", "圆周率")
    ]

    private static let greekSymbols: [(text: String, comment: String)] = [
        ("α", "alpha"), ("β", "beta"), ("γ", "gamma"), ("δ", "delta"),
        ("θ", "theta"), ("λ", "lambda"), ("μ", "mu"), ("π", "pi"),
        ("σ", "sigma"), ("φ", "phi"), ("ω", "omega"), ("Δ", "Delta"), ("Ω", "Omega")
    ]

    private static let commonSymbols: [(text: String, comment: String)] = [
        ("✓", "对勾"), ("✗", "叉号"), ("★", "实心星"), ("☆", "空心星"),
        ("•", "圆点"), ("©", "版权"), ("®", "注册"), ("™", "商标"),
        ("°", "度"), ("§", "分节"), ("⌘", "Command"), ("⌥", "Option"),
        ("⇧", "Shift"), ("⌃", "Control")
    ]

    /// Returns true when `buffer` begins with `"v"` followed strictly by one or more ASCII letters.
    public static func isMacroKeywordMode(_ buffer: String) -> Bool {
        guard buffer.hasPrefix("v"), buffer.count > 1 else { return false }
        return buffer.dropFirst().allSatisfy { $0.isASCII && $0.isLetter }
    }

    /// Returns true when pressing `digit` (`1...9`) in V-Mode should select a candidate rather than
    /// append to the expression (true for keyword macros like `vdate` and completed unit conversions
    /// like `v100kg`, while keeping `v100m` + `2` -> `v100m2` and math expressions working).
    public static func isReadyForDigitSelection(_ buffer: String, digit: Character) -> Bool {
        if isMacroKeywordMode(buffer) { return true }
        guard buffer.hasPrefix("v"), buffer.count > 2 else { return false }
        let expr = String(buffer.dropFirst())
        guard parseUnitExpression(expr) != nil else { return false }
        return parseUnitExpression(expr + String(digit)) == nil
    }

    /// Inline real-time date/time/weekday/timestamp candidates surfaced directly for everyday pinyin queries
    /// (`riqi`/`rq`, `shijian`/`sj`, `xingqi`/`xq`, `jintian`, `mingtian`, `zuotian`, `jinnian`, `shijianchuo`/`sjc`)
    /// without requiring the `v` prefix.
    public func liveDateTimeCandidates(for stripped: String, now: Date = Date()) -> [Candidate] {
        switch stripped {
        case "riqi", "rq":
            let (zh, iso) = formatters.withLock { ($0.dateZhCompact.string(from: now), $0.dateISO.string(from: now)) }
            return [
                Candidate(text: zh, comment: "日期", isVMode: true),
                Candidate(text: iso, comment: "日期", isVMode: true)
            ]
        case "jintian":
            let zh = formatters.withLock { $0.dateZhCompact.string(from: now) }
            return [
                Candidate(text: zh, comment: "今天", isVMode: true)
            ]
        case "mingtian":
            let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86_400)
            let (zh, iso) = formatters.withLock { ($0.dateZhCompact.string(from: tomorrow), $0.dateISO.string(from: tomorrow)) }
            return [
                Candidate(text: zh, comment: "明天", isVMode: true),
                Candidate(text: iso, comment: "明天", isVMode: true)
            ]
        case "zuotian":
            let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
            let (zh, iso) = formatters.withLock { ($0.dateZhCompact.string(from: yesterday), $0.dateISO.string(from: yesterday)) }
            return [
                Candidate(text: zh, comment: "昨天", isVMode: true),
                Candidate(text: iso, comment: "昨天", isVMode: true)
            ]
        case "jinnian":
            let year = Calendar.current.component(.year, from: now)
            return [
                Candidate(text: "\(year)年", comment: "今年", isVMode: true)
            ]
        case "shijian", "sj":
            let (short, full) = formatters.withLock { ($0.timeShort.string(from: now), $0.timeFull.string(from: now)) }
            return [
                Candidate(text: short, comment: "时间", isVMode: true),
                Candidate(text: full, comment: "时间", isVMode: true)
            ]
        case "shijianchuo", "sjc":
            let epoch = now.timeIntervalSince1970
            let seconds = Int64(epoch)
            let millis = Int64((epoch * 1000.0).rounded())
            return [
                Candidate(text: String(seconds), comment: "时间戳 (秒)", isVMode: true),
                Candidate(text: String(millis), comment: "时间戳 (毫秒)", isVMode: true)
            ]
        case "xingqi", "xq":
            let weekday = formatters.withLock { $0.weekdayZh.string(from: now) }
            return [
                Candidate(text: weekday, comment: "星期", isVMode: true)
            ]
        default:
            return []
        }
    }

    public func candidates(for input: String) -> [Candidate] {
        guard input.hasPrefix("v"), input.count > 1 else { return [] }

        let expression = String(input.dropFirst())
        var results: [Candidate] = []
        let now = Date()

        // 1. Date / Time / Utility / Symbol macros
        let lower = expression.lowercased()
        if lower == "now" || lower == "dt" || lower == "datetime" {
            let (s1, s2, s3) = formatters.withLock {
                ($0.dateTimeISO.string(from: now), $0.dateTimeZh.string(from: now), $0.formatISO8601(now))
            }
            results.append(Candidate(text: s1, comment: "日期时间", isVMode: true))
            results.append(Candidate(text: s2, comment: "日期时间 (中文)", isVMode: true))
            results.append(Candidate(text: s3, comment: "ISO 8601", isVMode: true))
        } else if lower == "d" || lower == "rq" || lower.starts(with: "date") {
            let (s1, s2) = formatters.withLock {
                ($0.dateZhPadded.string(from: now), $0.dateISO.string(from: now))
            }
            results.append(Candidate(text: s1, comment: "日期 (全称)", isVMode: true))
            results.append(Candidate(text: s2, comment: "日期 (ISO)", isVMode: true))
        }

        if lower == "ts" || lower == "timestamp" {
            let epoch = now.timeIntervalSince1970
            let seconds = Int64(epoch)
            let millis = Int64((epoch * 1000.0).rounded())
            results.append(Candidate(text: String(seconds), comment: "Unix 时间戳 (秒)", isVMode: true))
            results.append(Candidate(text: String(millis), comment: "Unix 时间戳 (毫秒)", isVMode: true))
        } else if lower.starts(with: "time") || lower == "sj" || lower == "t" {
            let (s1, s2) = formatters.withLock {
                ($0.timeFull.string(from: now), $0.timeShort.string(from: now))
            }
            results.append(Candidate(text: s1, comment: "时间 (精准)", isVMode: true))
            results.append(Candidate(text: s2, comment: "时间 (标准)", isVMode: true))
        }

        if lower.starts(with: "week") || lower == "xq" {
            let (zh, en) = formatters.withLock {
                ($0.weekdayZh.string(from: now), $0.weekdayEn.string(from: now))
            }
            results.append(Candidate(text: zh, comment: "星期 (中文)", isVMode: true))
            results.append(Candidate(text: en, comment: "Weekday", isVMode: true))
        }

        if lower == "uuid" {
            let uuid = UUID().uuidString
            results.append(Candidate(text: uuid.lowercased(), comment: "UUID (小写)", isVMode: true))
            results.append(Candidate(text: uuid.uppercased(), comment: "UUID (大写)", isVMode: true))
        }

        if lower == "arrow" || lower == "jt" {
            results.append(contentsOf: Self.symbolCandidates(Self.arrowSymbols))
        } else if lower == "math" || lower == "sx" {
            results.append(contentsOf: Self.symbolCandidates(Self.mathSymbols))
        } else if lower == "greek" || lower == "xl" {
            results.append(contentsOf: Self.symbolCandidates(Self.greekSymbols))
        } else if lower == "fh" || lower == "fuhao" || lower == "sym" {
            results.append(contentsOf: Self.symbolCandidates(Self.commonSymbols))
        }

        // 2. Offline practical unit conversions (e.g. v100km, v37c, v10kg, v10gb, v100m2)
        let unitResults = evaluateUnitConversion(expression)
        if !unitResults.isEmpty {
            results.append(contentsOf: unitResults)
        }

        // 3. Mathematical expression evaluation (safe recursive descent parser, never throws ObjC NSException)
        if let mathResult = evaluateMath(expression) {
            results.append(Candidate(text: mathResult, comment: "= 计算结果", isVMode: true))
            results.append(Candidate(text: "\(expression)=\(mathResult)", comment: "完整算式", isVMode: true))
        }

        // 3. RMB currency capitalization if numeric
        if let num = Double(expression), num > 0, num < 1_000_000_000_000 {
            let rmb = convertToRMB(amount: num)
            results.append(Candidate(text: rmb, comment: "人民币大写", isVMode: true))
        }

        // 4. Lowercase Chinese numeral for non-negative pure integers
        if !expression.isEmpty,
           expression.allSatisfy({ $0.isASCII && $0.isNumber }),
           let intVal = Int64(expression),
           (0...999_999_999_999).contains(intVal) {
            results.append(Candidate(text: convertToChineseNumeral(integer: intVal), comment: "中文数字", isVMode: true))
        }

        return results
    }

    private static func symbolCandidates(_ items: [(text: String, comment: String)]) -> [Candidate] {
        items.map { Candidate(text: $0.text, comment: $0.comment, isVMode: true) }
    }
    
    /// Pure Swift recursive-descent arithmetic evaluator supporting +, -, *, /, %, ^, **, and parentheses.
    /// Safely returns nil on incomplete or malformed expressions during incremental typing.
    private func evaluateMath(_ expr: String) -> String? {
        let sanitized = expr
            .replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "**", with: "^")
            .replacingOccurrences(of: " ", with: "")
        
        guard !sanitized.isEmpty else { return nil }
        let validChars = CharacterSet(charactersIn: "0123456789+-*/.^%()")
        guard sanitized.unicodeScalars.allSatisfy({ validChars.contains($0) }) else {
            return nil
        }
        
        var parser = MathParser(Array(sanitized))
        guard let doubleVal = parser.parseExpression(),
              parser.isAtEnd,
              doubleVal.isFinite,
              !doubleVal.isNaN else {
            return nil
        }
        
        if floor(doubleVal) == doubleVal && abs(doubleVal) < Double(Int64.max) {
            return String(Int64(doubleVal))
        } else {
            let str = String(format: "%.6f", doubleVal)
            return str.replacingOccurrences(of: "\\.?0+$", with: "", options: .regularExpression)
        }
    }
    
    private static func formatCompactNumber(_ value: Double, maxDecimals: Int = 2) -> String {
        guard value.isFinite, !value.isNaN else { return "" }
        let absVal = abs(value)
        if absVal >= 1e15 { return String(format: "%.3g", value) }
        if abs(value.rounded() - value) < 1e-9, absVal < Double(Int64.max) {
            return String(Int64(value.rounded()))
        }
        let decimals = (absVal > 0 && absVal < 0.05) ? max(maxDecimals, 4) : maxDecimals
        let formatted = String(format: "%.\(decimals)f", value)
        return formatted.replacingOccurrences(of: "\\.?0+$", with: "", options: .regularExpression)
    }

    private static let supportedUnits: Set<String> = [
        "c", "f",
        "km", "mi", "cm", "m", "ft", "in", "inch",
        "kg", "lb", "g", "jin",
        "tb", "gb", "mb", "kb",
        "kmh", "mph",
        "m2", "sqm", "ft2"
    ]

    private static func parseUnitExpression(_ expr: String) -> (value: Double, unit: String)? {
        let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count >= 2, trimmed.count <= 32 else { return nil }
        let chars = Array(trimmed)
        var idx = 0
        if chars[idx] == "-" || chars[idx] == "+" { idx += 1 }
        let numStart = idx
        var hasDot = false
        while idx < chars.count {
            if chars[idx].isASCII && chars[idx].isNumber {
                idx += 1
            } else if chars[idx] == "." && !hasDot {
                hasDot = true
                idx += 1
            } else {
                break
            }
        }
        guard idx > numStart, idx < chars.count else { return nil }
        let numStr = String(chars[0..<idx])
        let unit = String(chars[idx..<chars.count])
        guard supportedUnits.contains(unit), let value = Double(numStr), value.isFinite else { return nil }
        return (value, unit)
    }

    /// Evaluates offline unit conversions for temperature, length, weight, data size, speed, and area.
    private func evaluateUnitConversion(_ expr: String) -> [Candidate] {
        guard let (value, unit) = Self.parseUnitExpression(expr) else { return [] }
        let fmt = Self.formatCompactNumber
        switch unit {
        case "c":
            let f = value * 9.0 / 5.0 + 32.0
            let k = value + 273.15
            return [
                Candidate(text: "\(fmt(f, 2)) °F", comment: "摄氏→华氏", isVMode: true),
                Candidate(text: "\(fmt(k, 2)) K", comment: "摄氏→开尔文", isVMode: true)
            ]
        case "f":
            let c = (value - 32.0) * 5.0 / 9.0
            return [
                Candidate(text: "\(fmt(c, 2)) °C", comment: "华氏→摄氏", isVMode: true)
            ]
        case "km":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 0.621371, 2)) mi", comment: "公里→英里", isVMode: true),
                Candidate(text: "\(fmt(value * 1000.0, 2)) m", comment: "公里→米", isVMode: true)
            ]
        case "mi":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 1.609344, 2)) km", comment: "英里→公里", isVMode: true)
            ]
        case "cm":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value / 100.0, 2)) m", comment: "厘米→米", isVMode: true),
                Candidate(text: "\(fmt(value / 2.54, 2)) in", comment: "厘米→英寸", isVMode: true),
                Candidate(text: "\(fmt(value / 30.48, 2)) ft", comment: "厘米→英尺", isVMode: true)
            ]
        case "m":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 3.28084, 2)) ft", comment: "米→英尺", isVMode: true),
                Candidate(text: "\(fmt(value * 100.0, 2)) cm", comment: "米→厘米", isVMode: true)
            ]
        case "ft":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 0.3048, 2)) m", comment: "英尺→米", isVMode: true),
                Candidate(text: "\(fmt(value * 30.48, 2)) cm", comment: "英尺→厘米", isVMode: true)
            ]
        case "in", "inch":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 2.54, 2)) cm", comment: "英寸→厘米", isVMode: true)
            ]
        case "kg":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 2.20462, 2)) lb", comment: "千克→磅", isVMode: true),
                Candidate(text: "\(fmt(value * 2.0, 2)) 斤", comment: "千克→市斤", isVMode: true)
            ]
        case "lb":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 0.453592, 2)) kg", comment: "磅→千克", isVMode: true)
            ]
        case "g":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value / 1000.0, 3)) kg", comment: "克→千克", isVMode: true),
                Candidate(text: "\(fmt(value / 50.0, 2)) 两", comment: "克→市两", isVMode: true)
            ]
        case "jin":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 0.5, 2)) kg", comment: "市斤→千克", isVMode: true),
                Candidate(text: "\(fmt(value * 500.0, 2)) g", comment: "市斤→克", isVMode: true)
            ]
        case "tb":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 1024.0, 2)) GB", comment: "TB→GB", isVMode: true)
            ]
        case "gb":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 1024.0, 2)) MB", comment: "GB→MB", isVMode: true),
                Candidate(text: "\(fmt(value / 1024.0, 4)) TB", comment: "GB→TB", isVMode: true)
            ]
        case "mb":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value / 1024.0, 3)) GB", comment: "MB→GB", isVMode: true),
                Candidate(text: "\(fmt(value * 1024.0, 2)) KB", comment: "MB→KB", isVMode: true)
            ]
        case "kb":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value / 1024.0, 3)) MB", comment: "KB→MB", isVMode: true)
            ]
        case "kmh":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 0.621371, 2)) mph", comment: "km/h→mph", isVMode: true),
                Candidate(text: "\(fmt(value / 3.6, 2)) m/s", comment: "km/h→m/s", isVMode: true)
            ]
        case "mph":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 1.609344, 2)) km/h", comment: "mph→km/h", isVMode: true)
            ]
        case "m2", "sqm":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 10.7639, 2)) ft²", comment: "㎡→平方英尺", isVMode: true),
                Candidate(text: "\(fmt(value / 666.6667, 3)) 亩", comment: "㎡→市亩", isVMode: true)
            ]
        case "ft2":
            guard value >= 0 else { return [] }
            return [
                Candidate(text: "\(fmt(value * 0.092903, 2)) m²", comment: "平方英尺→㎡", isVMode: true)
            ]
        default:
            return []
        }
    }

    private struct MathParser {
        let chars: [Character]
        var pos: Int = 0
        var depth: Int = 0
        private static let maxDepth = 32
        
        init(_ chars: [Character]) {
            self.chars = chars
        }
        
        var isAtEnd: Bool { pos >= chars.count }
        
        mutating func parseExpression() -> Double? {
            guard depth < Self.maxDepth else { return nil }
            depth += 1
            defer { depth -= 1 }
            guard var lhs = parseTerm() else { return nil }
            while !isAtEnd {
                let op = chars[pos]
                if op == "+" || op == "-" {
                    pos += 1
                    guard let rhs = parseTerm() else { return nil }
                    lhs = (op == "+") ? (lhs + rhs) : (lhs - rhs)
                } else {
                    break
                }
            }
            return lhs
        }
        
        mutating func parseTerm() -> Double? {
            guard var lhs = parsePower() else { return nil }
            while !isAtEnd {
                let op = chars[pos]
                if op == "*" || op == "/" || op == "%" {
                    pos += 1
                    guard let rhs = parsePower() else { return nil }
                    if op == "*" {
                        lhs *= rhs
                    } else if op == "/" {
                        guard rhs != 0 else { return nil }
                        lhs /= rhs
                    } else {
                        guard rhs != 0 else { return nil }
                        lhs = lhs.truncatingRemainder(dividingBy: rhs)
                    }
                } else {
                    break
                }
            }
            return lhs
        }
        
        mutating func parsePower() -> Double? {
            guard depth < Self.maxDepth else { return nil }
            depth += 1
            defer { depth -= 1 }
            guard let base = parseUnary() else { return nil }
            if !isAtEnd && chars[pos] == "^" {
                pos += 1
                guard let exponent = parsePower() else { return nil }
                return pow(base, exponent)
            }
            return base
        }
        
        mutating func parseUnary() -> Double? {
            guard depth < Self.maxDepth else { return nil }
            depth += 1
            defer { depth -= 1 }
            if !isAtEnd {
                if chars[pos] == "+" {
                    pos += 1
                    return parseUnary()
                } else if chars[pos] == "-" {
                    pos += 1
                    guard let val = parseUnary() else { return nil }
                    return -val
                }
            }
            return parsePrimary()
        }
        
        mutating func parsePrimary() -> Double? {
            guard !isAtEnd else { return nil }
            if chars[pos] == "(" {
                pos += 1
                guard let val = parseExpression() else { return nil }
                guard !isAtEnd && chars[pos] == ")" else { return nil }
                pos += 1
                return val
            }
            
            let start = pos
            var hasDot = false
            while !isAtEnd {
                let c = chars[pos]
                if c.isNumber {
                    pos += 1
                } else if c == "." && !hasDot {
                    hasDot = true
                    pos += 1
                } else {
                    break
                }
            }
            guard pos > start else { return nil }
            let numStr = String(chars[start..<pos])
            guard numStr != "." else { return nil }
            return Double(numStr)
        }
    }
    
    /// Converts a non-negative integer (`0...999_999_999_999`) to standard lowercase Chinese numerals.
    public func convertToChineseNumeral(integer value: Int64) -> String {
        guard value >= 0 else {
            if value == Int64.min { return "" }
            return "负" + convertToChineseNumeral(integer: -value)
        }
        if value == 0 { return "零" }
        return Self.formatChineseInteger(
            value,
            digits: ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"],
            radices: ["", "十", "百", "千"],
            omitLeadingOneForTen: true
        )
    }

    public func convertToRMB(amount: Double) -> String {
        let digits = ["零", "壹", "贰", "叁", "肆", "伍", "陆", "柒", "捌", "玖"]
        let totalCents = Int64((max(0, amount) * 100.0).rounded())
        let integerPart = totalCents / 100
        let fractionPart = Int(totalCents % 100)

        let intStr = integerPart == 0
            ? digits[0]
            : Self.formatChineseInteger(
                integerPart,
                digits: digits,
                radices: ["", "拾", "佰", "仟"],
                omitLeadingOneForTen: false
            )
        var result = intStr + "元"

        let jiao = fractionPart / 10
        let fen = fractionPart % 10
        if jiao == 0 && fen == 0 {
            result += "整"
        } else {
            if jiao > 0 {
                result += digits[jiao] + "角"
            } else if integerPart > 0 {
                result += "零"
            }
            if fen > 0 {
                result += digits[fen] + "分"
            } else {
                result += "整"
            }
        }
        return result
    }

    private static func formatChineseInteger(
        _ value: Int64,
        digits: [String],
        radices: [String],
        omitLeadingOneForTen: Bool
    ) -> String {
        let bigRadices = ["", "万", "亿", "兆"]

        func formatSection(_ section: Int) -> String {
            var secStr = ""
            var zeroNeeded = false
            var temp = section
            for i in 0..<4 {
                let d = temp % 10
                if d == 0 {
                    if !secStr.isEmpty && !zeroNeeded {
                        zeroNeeded = true
                    }
                } else {
                    if zeroNeeded {
                        secStr = digits[0] + secStr
                        zeroNeeded = false
                    }
                    secStr = digits[d] + radices[i] + secStr
                }
                temp /= 10
            }
            return secStr
        }

        var sections: [Int] = []
        var tempInt = value
        while tempInt > 0 {
            sections.append(Int(tempInt % 10000))
            tempInt /= 10000
        }
        var intStr = ""
        var zeroPending = false
        for idx in stride(from: sections.count - 1, through: 0, by: -1) {
            let sec = sections[idx]
            if sec == 0 {
                if !intStr.isEmpty {
                    zeroPending = true
                }
                continue
            }
            let isLeadingSection = intStr.isEmpty
            if !isLeadingSection && (zeroPending || sec < 1000) {
                intStr += digits[0]
            }
            zeroPending = false
            var secStr = formatSection(sec)
            if omitLeadingOneForTen && isLeadingSection && (10..<20).contains(sec) {
                secStr = String(secStr.dropFirst())
            }
            let unit = idx < bigRadices.count ? bigRadices[idx] : ""
            intStr += secStr + unit
        }
        return intStr
    }
}
