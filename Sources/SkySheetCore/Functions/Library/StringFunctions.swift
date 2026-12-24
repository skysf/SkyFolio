import Foundation

/// 文字函数里补的一批（2026-12-24）。位置、个数都按 Unicode 标量数，道理见 TextFunctions。
enum StringFunctions {
    static let all: [FunctionSpec] = [
        changing("UPPER") { cased($0, \.uppercaseMapping) }, changing("LOWER") { cased($0, \.lowercaseMapping) }, changing("PROPER", capitalized),
        changing("CLEAN") { String(String.UnicodeScalarView($0.unicodeScalars.filter { $0.value >= 32 })) },
        FunctionSpec("REPT", 2...2, { arguments throws(CellError) in
            let text = try arguments.text(0), count = try arguments.integer(1)
            guard count >= 0, text.isEmpty || count <= limit / text.utf16.count else { throw CellError.value }
            return .text(String(repeating: text, count: count))
        }),
        FunctionSpec("REPLACE", 4...4, { arguments throws(CellError) in
            let text = Array(try arguments.text(0).unicodeScalars)
            let start = try arguments.integer(1), count = try arguments.integer(2), new = try arguments.text(3)
            guard start >= 1, count >= 0 else { throw CellError.value }
            let from = min(start - 1, text.count), to = from + min(count, text.count - from)
            return .text(string(text[..<from]) + new + string(text[to...]))
        }),
        FunctionSpec("SEARCH", 2...3, search),
        FunctionSpec("EXACT", 2...2, { arguments throws(CellError) in
            .bool(ExactText(try arguments.text(0)) == ExactText(try arguments.text(1)))
        }),
        FunctionSpec("VALUE", 1...1, value),
        FunctionSpec("FIXED", 1...3, fixed),
        FunctionSpec("CHAR", 1...1, { arguments throws(CellError) in
            let code = try arguments.integer(0)
            guard (1...255).contains(code) else { throw CellError.value }
            // 这张代码表里有几个编号没有字，Excel 返回同号的控制字符。
            return .text(String(data: Data([UInt8(code)]), encoding: .windowsCP1252) ?? String(Unicode.Scalar(UInt8(code))))
        }),
        FunctionSpec("CODE", 1...1, { arguments throws(CellError) in
            guard let first = try arguments.text(0).unicodeScalars.first else { throw CellError.value }
            let code = String(first).data(using: .windowsCP1252)?.first.map { Int($0) } ?? (first.value < 256 ? Int(first.value) : 63)
            return .number(Decimal(code))
        }),
        FunctionSpec("UNICHAR", 1...1, { arguments throws(CellError) in
            let code = try arguments.integer(0)
            guard (1...0x10FFFF).contains(code) else { throw CellError.value }
            guard let scalar = Unicode.Scalar(UInt32(code)) else { throw CellError.na }
            return .text(String(scalar))
        }),
        FunctionSpec("UNICODE", 1...1, { arguments throws(CellError) in
            guard let first = try arguments.text(0).unicodeScalars.first else { throw CellError.value }
            return .number(Decimal(Int(first.value)))
        }),
        FunctionSpec("T", 1...1, { arguments throws(CellError) in
            let value = arguments.scalar(0)
            if case .error(let error) = value { throw error }
            if case .text = value { return value }
            return .text("")
        }),
        FunctionSpec("TEXTJOIN", 3...252, takes: .ranges, join),
        FunctionSpec("TEXTBEFORE", 2...6, takes: ParameterKinds(.value, .range), { arguments throws(CellError) in try cut(arguments, before: true) }),
        FunctionSpec("TEXTAFTER", 2...6, takes: ParameterKinds(.value, .range), { arguments throws(CellError) in try cut(arguments, before: false) }),
        FunctionSpec("TEXTSPLIT", 2...6, takes: ParameterKinds(.value, .range, .range), returns: .array, split),
    ]

    /// 一格最多放这么多字（UTF-16），超了 Excel 报 #VALUE!。
    private static let limit = 32_767

    private static func changing(_ name: String, _ body: @escaping @Sendable (String) -> String) -> FunctionSpec {
        FunctionSpec(name, 1...1, { arguments throws(CellError) in .text(body(try arguments.text(0))) })
    }

    private static func string(_ scalars: some Sequence<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    /// 大小写只换一个换一个的：Excel 的 UPPER("ß") 还是 ß，不变成 SS。
    private static func cased(_ text: String, _ mapping: KeyPath<Unicode.Scalar.Properties, String>) -> String {
        string(text.unicodeScalars.map { scalar in
            let mapped = scalar.properties[keyPath: mapping].unicodeScalars
            return mapped.count == 1 ? mapped.first! : scalar
        })
    }

    /// 每个词第一个字母大写，其余小写；字母以外的都隔开词（2-way → 2-Way）。
    private static func capitalized(_ text: String) -> String {
        var result = ""
        var inWord = false
        for character in text {
            result += cased(String(character), inWord ? \.lowercaseMapping : \.uppercaseMapping)
            inWord = character.isLetter
        }
        return result
    }

    /// SEARCH(找什么, 在哪找, [从第几个起])：不分大小写，认 ? * ~。
    private static func search(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        var pattern = try arguments.text(0)
        let text = Array(try arguments.text(1).unicodeScalars)
        // 末尾单独一个 ~ 后面没有字可转义，Excel 当它不存在。
        if !pattern.reversed().prefix(while: { $0 == "~" }).count.isMultiple(of: 2) { pattern.removeLast() }
        let start = try arguments.integer(2, default: 1)
        guard start >= 1, start <= text.count + 1 else { throw CellError.value }
        guard !pattern.isEmpty else {
            guard start <= text.count else { throw CellError.value }
            return .number(Decimal(start))
        }
        // 从每个位置起看后面能不能配上「模板 + 随便什么」。
        let matcher = Wildcard.Pattern(pattern + "*")
        for position in (start - 1)..<max(text.count, start - 1) where matcher.matches(string(text[position...])) {
            return .number(Decimal(position + 1))
        }
        throw CellError.value
    }

    /// VALUE("12%")、VALUE("2026/1/5")：和在格子里输入一样认。
    static func value(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let value = arguments.scalar(0)
        switch value {
        case .number: return value
        case .empty: return .number(0)
        case .error(let error): throw error
        case .bool: throw CellError.value
        case .text(let text):
            guard let number = TextNumber.parse(text, system: arguments.context.dateSystem) else { throw CellError.value }
            return .number(number)
        }
    }

    private static func fixed(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let places = try arguments.integer(1, default: 2)
        guard places <= 127 else { throw CellError.value }
        let number = DecimalMath.round(try arguments.number(0), scale: places)
        let pattern = (try arguments.bool(2, default: false) ? "0" : "#,##0") + (places > 0 ? "." + String(repeating: "0", count: min(places, 30)) : "")
        return .text(ValueFormatter.format(.number(number), code: pattern, dateSystem: .from1900).text)
    }

    // MARK: - 拼起来、拆开

    private static func texts(_ arguments: FunctionArguments, _ index: Int) throws(CellError) -> [String] {
        var result: [String] = []
        for value in try arguments.matrix(index).values { result.append(try Coercion.text(value)) }
        return result
    }

    /// TEXTJOIN(分隔, 空的跳过, 文字或区域, …)：分隔可以是一串，轮着用。
    private static func join(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let separators = try texts(arguments, 0), skipping = arguments.isOmitted(1) ? true : try Coercion.bool(arguments.scalar(1))
        var parts: [String] = []
        for index in 2..<arguments.count { parts += try texts(arguments, index).filter { !skipping || !$0.isEmpty } }
        var result = ""
        for (index, part) in parts.enumerated() { result += (index > 0 ? separators[(index - 1) % separators.count] : "") + part }
        guard result.utf16.count <= limit else { throw CellError.value }
        return .text(result)
    }

    /// 几个分隔符里最靠前的那个；一样靠前取长的。空的分隔符不算。
    private static func next(_ delimiters: [[Unicode.Scalar]], in text: ArraySlice<Unicode.Scalar>) -> Range<Int>? {
        for position in text.indices {
            let found = delimiters.filter { !$0.isEmpty && text[position...].starts(with: $0) }.map(\.count).max()
            if let found { return position..<(position + found) }
        }
        return nil
    }

    private static func scalars(_ text: String, ignoringCase: Bool) -> [Unicode.Scalar] {
        Array((ignoringCase ? text.lowercased() : text).unicodeScalars)
    }

    /// TEXTBEFORE / TEXTAFTER(文字, 分隔, [第几个=1], [不分大小写=0], [末尾也算=0], [找不到时])。第几个是负的从尾数。
    private static func cut(_ arguments: FunctionArguments, before: Bool) throws(CellError) -> CellValue {
        let text = try arguments.text(0)
        guard let instance = DecimalMath.int(DecimalMath.floor(try arguments.number(2, default: 1))), instance != 0,
              instance.magnitude <= max(text.unicodeScalars.count, 1) else { throw CellError.value }
        let ignoringCase = try arguments.integer(3, default: 0) != 0
        let original = Array(text.unicodeScalars)
        var source = scalars(text, ignoringCase: ignoringCase)
        if source.count != original.count { source = original }   // 大小写转换改了长度的字（ß），按原文找
        let delimiters = try texts(arguments, 1).map { scalars($0, ignoringCase: ignoringCase) }
        if delimiters.contains(where: \.isEmpty) {
            return .text((instance > 0) == before ? "" : text)
        }
        var found: [Range<Int>] = []
        var cursor = 0
        while let match = next(delimiters, in: source[cursor...]) {
            found.append(match)
            cursor = match.upperBound
        }
        if try arguments.bool(4, default: false) {
            if instance > 0 { found.append(original.count..<original.count) } else { found.insert(0..<0, at: 0) }
        }
        let index = instance > 0 ? instance - 1 : found.count + instance
        guard found.indices.contains(index) else {
            guard !arguments.isOmitted(5) else { throw CellError.na }
            return arguments.scalar(5)
        }
        return .text(before ? string(original[..<found[index].lowerBound]) : string(original[found[index].upperBound...]))
    }

    /// TEXTSPLIT(文字, 分列的, [分行的], [空的跳过], [不分大小写], [补什么=#N/A])。
    private static func split(_ arguments: FunctionArguments) throws(CellError) -> EvalValue {
        let text = try arguments.text(0)
        let skipping = try arguments.bool(3, default: false), ignoringCase = try arguments.integer(4, default: 0) != 0
        let pad = arguments.isOmitted(5) ? CellValue.error(.na) : arguments.scalar(5)
        guard !arguments.isOmitted(1) || !arguments.isOmitted(2) else { throw CellError.value }
        func pieces(_ text: ArraySlice<Unicode.Scalar>, _ index: Int) throws(CellError) -> [ArraySlice<Unicode.Scalar>] {
            guard !arguments.isOmitted(index) else { return [text] }
            let delimiters = try texts(arguments, index).map { scalars($0, ignoringCase: ignoringCase) }
            guard !delimiters.contains(where: \.isEmpty) else { throw CellError.value }
            let source = ignoringCase ? ArraySlice(text.map { $0.properties.lowercaseMapping.unicodeScalars.first ?? $0 }) : text
            var result: [ArraySlice<Unicode.Scalar>] = []
            var start = 0
            let all = Array(text)
            let lowered = Array(source)
            while let match = next(delimiters, in: lowered[start...]) {
                result.append(all[start..<match.lowerBound])
                start = match.upperBound
            }
            result.append(all[start...])
            return skipping ? result.filter { !$0.isEmpty } : result
        }
        var rows: [[String]] = []
        for row in try pieces(ArraySlice(Array(text.unicodeScalars)), 2) { rows.append(try pieces(row, 1).map { string($0) }) }
        let columns = rows.map(\.count).max() ?? 0
        guard !rows.isEmpty, columns > 0 else { throw ArrayFunctions.noResult }
        return .array(try Grid(rows: rows.count, columns: columns) { $1 < rows[$0].count ? .text(rows[$0][$1]) : pad })
    }
}
