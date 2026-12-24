import Foundation

/// 文字当数用（Excel 的隐式转换）：`="12:00"+0`、`DAY("2026-06-15")`、`COUNTIF(A:A,">=2026/1/1")`、`VALUE("$1,234.50")`。
/// 只管公式里的文字，不管在格子里输入：输入的规矩在 CellInput，那边宁可多留成文字。
enum TextNumber {
    static func parse(_ text: String, system: DateSystem) -> Decimal? {
        if let plain = DecimalMath.parse(text) { return plain }
        // 绝大多数文字里没有数字，先挡掉，别为它们跑一遍日期的几种写法。
        guard text.unicodeScalars.contains(where: FormulaLexer.isDigit) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let amount = amount(trimmed) { return amount }
        return DateText.parse(trimmed, system: system).map { Decimal($0.day ?? 0) + $0.time }
    }

    /// $1,234.50、-¥12、(5)（会计写法的负数）、1,234%。千分位要规整。
    private static func amount(_ text: String) -> Decimal? {
        var body = Substring(text)
        var negative = false
        if body.hasPrefix("("), body.hasSuffix(")") {
            negative = true
            body = body.dropFirst().dropLast()
        }
        func takeSign() {
            if body.hasPrefix("-") { negative.toggle(); body = body.dropFirst() } else if body.hasPrefix("+") { body = body.dropFirst() }
        }
        takeSign()
        if let first = body.first, "$¥￥€£".contains(first) {
            body = body.dropFirst()
            takeSign()
        }
        let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let groups = parts[0].split(separator: ",", omittingEmptySubsequences: false)
        if groups.count > 1 {
            guard (1...3).contains(groups[0].count), groups.dropFirst().allSatisfy({ $0.prefix { $0 != "%" }.count == 3 }) else { return nil }
        }
        guard let first = body.first, first.isNumber || first == "." else { return nil }
        guard let value = DecimalMath.parse(groups.joined() + (parts.count > 1 ? "." + parts[1] : "")) else { return nil }
        return negative ? -value : value
    }
}

/// 文字里的日期和时刻。认年月日、美国的月/日/年、带英文月份的几种，时刻可以带 AM / PM。
enum DateText {
    struct Value {
        /// 日期的序列号；只写了时刻的是 nil。
        var day: Int?
        /// 时刻占一天的几分之几。"30:00" 这种超过一天的照算，大于 1。
        var time: Decimal
    }

    private static func pattern(_ text: String) -> NSRegularExpression { try! NSRegularExpression(pattern: text, options: .caseInsensitive) }
    private static let clock = pattern("^(.*?)[\\sT]*\\b(\\d{1,4}):(\\d{1,2})(?::(\\d{1,2})(?:\\.(\\d+))?)?\\s*(AM|PM)?$")
    private static let hour = pattern("^(.*?)\\s*\\b(\\d{1,2})\\s*(AM|PM)$")
    private static let yearFirst = pattern("^(\\d{4})[-/.年](\\d{1,2})[-/.月](\\d{1,2})日?$")
    private static let monthFirst = pattern("^(\\d{1,2})[-/](\\d{1,2})[-/](\\d{4}|\\d{2})$")
    private static let dayName = pattern("^(\\d{1,2})[-/ ]([A-Z]{3,9})(?:[-/ ,]+(\\d{4}|\\d{2}))?$")
    private static let nameDay = pattern("^([A-Z]{3,9})[-/ ]+(\\d{1,2})(?:,\\s*|\\s+)(\\d{4}|\\d{2})$")
    private static let nameYear = pattern("^([A-Z]{3,9})[-/ ,]+(\\d{4})$")
    private static let monthDay = pattern("^(\\d{1,2})[-/](\\d{1,2})$")
    private static let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
                                 "november", "december"]

    static func parse(_ text: String, system: DateSystem) -> Value? {
        var rest = text
        var time: Decimal?
        if let parts = match(clock, text) {
            guard let value = clockTime(hour: parts[2], minute: parts[3], second: parts[4], fraction: parts[5], half: parts[6]) else { return nil }
            time = value
            rest = parts[1] ?? ""
        } else if let parts = match(hour, text) {
            guard let value = clockTime(hour: parts[2], minute: "0", second: nil, fraction: nil, half: parts[3]) else { return nil }
            time = value
            rest = parts[1] ?? ""
        }
        rest = rest.trimmingCharacters(in: .whitespaces)
        if rest.isEmpty { return time.map { Value(day: nil, time: $0) } }
        guard let day = day(rest, system: system) else { return nil }
        return Value(day: day, time: time ?? 0)
    }

    private static func clockTime(hour: String?, minute: String?, second: String?, fraction: String?, half: String?) -> Decimal? {
        guard var hours = hour.flatMap({ Int($0) }), let minutes = minute.flatMap({ Int($0) }), minutes < 60 else { return nil }
        let seconds = second.flatMap { Int($0) } ?? 0
        guard seconds < 60 else { return nil }
        if let half {
            guard (0...12).contains(hours) else { return nil }
            hours = hours % 12 + (half.uppercased() == "PM" ? 12 : 0)
        }
        let part = fraction.flatMap { DecimalMath.parse("0." + $0) } ?? 0
        return (Decimal(hours * 3600 + minutes * 60 + seconds) + part) / 86_400
    }

    private static func day(_ text: String, system: DateSystem) -> Int? {
        func number(_ text: String?) -> Int { text.flatMap { Int($0) } ?? 0 }
        /// 两位数的年份：00–29 是 20xx，30–99 是 19xx（Excel 默认的分界）。
        func year(_ text: String?) -> Int {
            guard let text else { return CivilDate.today().year }
            return text.count == 4 ? number(text) : number(text) + (number(text) < 30 ? 2000 : 1900)
        }
        func month(_ name: String?) -> Int {
            let name = name?.lowercased() ?? ""
            return (months.firstIndex { $0 == name || (name.count == 3 && $0.hasPrefix(name)) } ?? -1) + 1
        }
        if let p = match(yearFirst, text) { return serial(number(p[1]), number(p[2]), number(p[3]), system) }
        if let p = match(monthFirst, text) { return serial(year(p[3]), number(p[1]), number(p[2]), system) }
        if let p = match(dayName, text) { return serial(year(p[3]), month(p[2]), number(p[1]), system) }
        if let p = match(nameDay, text) { return serial(year(p[3]), month(p[1]), number(p[2]), system) }
        if let p = match(nameYear, text) { return serial(year(p[2]), month(p[1]), 1, system) }
        if let p = match(monthDay, text) { return serial(year(nil), number(p[1]), number(p[2]), system) }
        return nil
    }

    private static func serial(_ year: Int, _ month: Int, _ day: Int, _ system: DateSystem) -> Int? {
        // Excel 的 1900 系统里有并不存在的 1900-02-29，序列号 60。
        if system == .from1900, (year, month, day) == (1900, 2, 29) { return 60 }
        guard (1900...9999).contains(year), (1...12).contains(month),
              (1...DateSerial.daysInMonth(year: year, month: month)).contains(day) else { return nil }
        let serial = DateSerial.serial(from: CivilDate(year: year, month: month, day: day), system: system)
        return serial >= 0 ? serial : nil
    }

    private static func match(_ expression: NSRegularExpression, _ text: String) -> [String?]? {
        guard let found = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<found.numberOfRanges).map { Range(found.range(at: $0), in: text).map { String(text[$0]) } }
    }
}
