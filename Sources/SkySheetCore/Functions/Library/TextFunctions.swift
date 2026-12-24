import Foundation

/// Excel 版本 2 按 Unicode 标量计数；保留组合音标和选择符的位置，同时不切开代理对。
enum TextFunctions {
    static let all: [FunctionSpec] = [
        FunctionSpec("TEXT", 2...2, text),
        FunctionSpec("CONCAT", 1...FunctionSpec.many, takes: .ranges, concat),
        FunctionSpec("CONCATENATE", 1...FunctionSpec.many, concatenate),
        FunctionSpec("LEFT", 1...2, left),
        FunctionSpec("RIGHT", 1...2, right),
        FunctionSpec("MID", 3...3, middle),
        FunctionSpec("LEN", 1...1, length),
        FunctionSpec("TRIM", 1...1, trim),
        FunctionSpec("FIND", 2...3, find),
        FunctionSpec("SUBSTITUTE", 3...4, substitute),
    ]

    /// TEXT(值, 格式)：和格子按这个格式显示出来的一样（同一个 ValueFormatter）。像数字的文字先转成数字。
    private static func text(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        var value = arguments.scalar(0)
        if case .error(let error) = value { throw error }
        if case .text(let text) = value, let number = DecimalMath.parse(text) { value = .number(number) }
        let code = try arguments.text(1)
        // TEXT 里的「常规」和格子里一样最多 11 个字符宽，不是接文字时的 15 位。
        if code.caseInsensitiveCompare("General") == .orderedSame, let number = value.number { return .text(cellGeneral(number)) }
        let shown = ValueFormatter.format(value, code: code, dateSystem: arguments.context.dateSystem).text
        // 格子里显示一串 # 的日期（负数、9999 年以后），TEXT 报错。
        guard shown != DateRenderer.invalid else { throw CellError.value }
        return .text(shown)
    }

    private static func cellGeneral(_ number: Decimal) -> String {
        guard number != 0 else { return "0" }
        let magnitude = abs(number)
        let digits = DecimalMath.exponent10(magnitude) + 1
        if digits > 11 || digits < -3 { return ValueFormatter.format(.number(number), code: "0.#####E+00").text.replacingOccurrences(of: ".E", with: "E") }
        // 整数部分加小数点一共 11 个字符，剩下的都给小数。
        let scale = digits >= 10 ? 0 : 10 - max(digits, 1)
        return DecimalMath.plainString(DecimalMath.round(number, scale: scale))
    }

    /// CONCAT 可以给区域，按行优先接起来；CONCATENATE 是老函数，区域按隐式交集取一格。
    private static func concat(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        var result = ""
        for argument in arguments.values {
            switch argument {
            case .missing: continue
            case .value(let value): result += try Coercion.text(value)
            case .area(let area):
                for (_, value) in arguments.context.entries(in: area) { result += try Coercion.text(value) }
            case .array(let grid):
                for value in grid.values { result += try Coercion.text(value) }
            }
        }
        return .text(result)
    }

    private static func concatenate(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        var result = ""
        for index in 0..<arguments.count { result += try arguments.text(index) }
        return .text(result)
    }

    private static func left(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let units = try arguments.text(0).unicodeScalars
        let count = try arguments.integer(1, default: 1)
        guard count >= 0 else { throw CellError.value }
        return .text(String(units.prefix(min(count, units.count))))
    }

    private static func right(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let units = try arguments.text(0).unicodeScalars
        let count = try arguments.integer(1, default: 1)
        guard count >= 0 else { throw CellError.value }
        return .text(String(units.suffix(min(count, units.count))))
    }

    /// MID(文字, 从第几个起, 取几个)，从 1 数起。
    private static func middle(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let start = try arguments.integer(1)
        let count = try arguments.integer(2)
        guard start >= 1, count >= 0 else { throw CellError.value }
        let units = try arguments.text(0).unicodeScalars
        let length = units.count
        guard start <= length else { return .text("") }
        // 字符串视图的偏移运算也会溢出；先收窄到真实长度，不能把 Int.max 交给它。
        return .text(String(units.dropFirst(start - 1).prefix(min(count, length - start + 1))))
    }

    private static func length(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        .number(Decimal(try arguments.text(0).unicodeScalars.count))
    }

    private static func trim(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let text = try arguments.text(0)
        // 按标量拆分，普通空格即使连着组合音标也照样算空格。
        return .text(text.unicodeScalars.split(separator: " ").map { String($0) }.joined(separator: " "))
    }

    private static func find(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let needle = try arguments.text(0)
        let text = try arguments.text(1)
        let units = text.unicodeScalars
        let position = try arguments.number(2, default: 1)
        guard let start = DecimalMath.int(position), start >= 1, start <= units.count + 1 else { throw CellError.value }
        guard !needle.isEmpty else { return .number(Decimal(start)) }
        let lower = units.index(units.startIndex, offsetBy: start - 1)
        guard let match = text.range(of: needle, options: .literal, range: lower..<units.endIndex) else { throw CellError.value }
        return .number(Decimal(units.distance(from: units.startIndex, to: match.lowerBound) + 1))
    }

    private static func substitute(_ arguments: FunctionArguments) throws(CellError) -> CellValue {
        let text = try arguments.text(0)
        let old = try arguments.text(1)
        let replacement = try arguments.text(2)
        if arguments.count > 3 {
            if case .bool = arguments.scalar(3) { throw CellError.value }
            if arguments.isOmitted(3) { throw CellError.value }
        }
        let requested = try arguments.number(3, default: 1)
        guard requested >= 1 else { throw CellError.value }
        let replaceAll = arguments.isOmitted(3)
        let instance = DecimalMath.int(requested)
        let input = text as NSString
        let length = input.length
        var count = 0
        var selected: NSRange?
        if !old.isEmpty, replaceAll || instance != nil {
            var start = 0
            while start < length {
                let match = input.range(of: old, options: .literal, range: NSRange(location: start, length: length - start))
                guard match.location != NSNotFound else { break }
                count += 1
                if !replaceAll, count == instance {
                    selected = match
                    break
                }
                start = NSMaxRange(match)
            }
        }

        let replacements = replaceAll ? count : (selected == nil ? 0 : 1)
        // Excel 按 UTF-16 限制存入格子的长度。匹配互不重叠，移除部分至多等于原串；用除法检查剩余容量。
        let remaining = length - old.utf16.count * replacements
        let limit = 32_767
        let replacementLength = replacement.utf16.count
        guard remaining <= limit,
              replacements == 0 || replacementLength <= (limit - remaining) / replacements else { throw CellError.value }
        if let selected { return .text(input.replacingCharacters(in: selected, with: replacement)) }
        if replacements > 0 {
            return .text(input.replacingOccurrences(of: old, with: replacement, options: .literal,
                                                    range: NSRange(location: 0, length: length)))
        }
        return .text(text)
    }
}
