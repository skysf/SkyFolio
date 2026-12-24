import Foundation

struct WordStyles {
    struct Properties {
        var outline: Int?
        var numbering: String?
        var depth: Int?

        init(_ node: WordElement?) {
            outline = node?.child("outlineLvl")?.val.flatMap(Int.init)
            numbering = node?.child("numPr")?.child("numId")?.val
            depth = node?.child("numPr")?.child("ilvl")?.val.flatMap(Int.init)
        }

        init(numbering: String, depth: Int) {
            self.numbering = numbering
            self.depth = depth
        }

        mutating func inherit(_ other: Properties) {
            if outline == nil { outline = other.outline }
            if numbering == nil { numbering = other.numbering }
            if depth == nil { depth = other.depth }
        }
    }

    private let styles: [String: WordElement]
    private let defaultParagraph: String?

    init(_ root: WordElement?) {
        var styles: [String: WordElement] = [:]
        var defaultParagraph: String?
        for style in root?.wordChildren("style") ?? [] where style["type"] == "paragraph" {
            guard let id = style["styleId"] else { continue }
            styles[id] = style
            if style["default"].map(WordElement.onOff) == true { defaultParagraph = id }
        }
        self.styles = styles
        self.defaultParagraph = defaultParagraph
    }

    func properties(_ node: WordElement?) -> Properties {
        var result = Properties(node)
        var styleID = node?.child("pStyle")?.val ?? defaultParagraph
        var visited = Set<String>()
        var inferredOutline: Int?
        // Word 另存的派生标题需要沿 basedOn 找大纲级别，环形样式只走一遍。
        while let id = styleID, visited.insert(id).inserted, visited.count <= 128 {
            let style = styles[id]
            result.inherit(Properties(style?.child("pPr")))
            if inferredOutline == nil {
                inferredOutline = heading(style?.child("name")?.val) ?? heading(id)
            }
            styleID = style?.child("basedOn")?.val
        }
        if result.outline == nil { result.outline = inferredOutline }
        return result
    }

    private func heading(_ name: String?) -> Int? {
        guard let name = name?.lowercased().filter({ !$0.isWhitespace }), name.hasPrefix("heading"),
              let level = Int(name.dropFirst(7)), (1...9).contains(level) else { return nil }
        return level - 1
    }
}

struct WordNumbering {
    private struct Level {
        var start: Int
        let format: String
        let pattern: String
        let suffix: String
        let restart: Int?
        let legal: Bool

        init(_ node: WordElement) {
            start = min(1_000_000, max(0, node.child("start")?.val.flatMap(Int.init) ?? 1))
            format = node.child("numFmt")?.val ?? "decimal"
            pattern = node.child("lvlText")?.val ?? "%1."
            suffix = switch node.child("suff")?.val {
            case "nothing": ""
            default: " "
            }
            restart = node.child("lvlRestart")?.val.flatMap(Int.init)
            legal = WordDocumentReader.enabled(node.child("isLgl"))
        }
    }

    private var definitions: [String: [Int: Level]] = [:]
    private var counters: [String: [Int: Int]] = [:]

    init(_ root: WordElement?) {
        var abstracts: [String: [Int: Level]] = [:]
        for abstract in root?.wordChildren("abstractNum") ?? [] {
            guard let id = abstract["abstractNumId"] else { continue }
            for level in abstract.wordChildren("lvl") {
                guard let depth = level["ilvl"].flatMap(Int.init), (0...8).contains(depth) else { continue }
                abstracts[id, default: [:]][depth] = Level(level)
            }
        }
        for instance in root?.wordChildren("num") ?? [] {
            guard let id = instance["numId"], let target = instance.child("abstractNumId")?.val,
                  var levels = abstracts[target] else { continue }
            for override in instance.wordChildren("lvlOverride") {
                guard let level = override["ilvl"].flatMap(Int.init), (0...8).contains(level) else { continue }
                if let detail = override.child("lvl") { levels[level] = Level(detail) }
                if let start = override.child("startOverride")?.val.flatMap(Int.init) {
                    levels[level]?.start = min(1_000_000, max(0, start))
                }
            }
            definitions[id] = levels
        }
    }

    /// 给 AI 读的写法：缩进、编号、后面的空格连在一起。
    mutating func prefix(_ properties: WordStyles.Properties) -> String {
        guard let marker = marker(properties) else { return "" }
        return String(repeating: "  ", count: marker.depth) + marker.text + marker.suffix
    }

    /// 这一段前面的编号。每段都得按先后问一次：后面的编号是接着前面数的。
    mutating func marker(_ properties: WordStyles.Properties) -> (text: String, suffix: String, depth: Int)? {
        guard let id = properties.numbering, id != "0" else { return nil }
        let depth = min(8, max(0, properties.depth ?? 0))
        guard let levels = definitions[id], let level = levels[depth] else { return ("•", " ", depth) }
        var values = counters[id, default: [:]]
        // lvlRestart 用从 1 开始的级别；0 表示该级一直续号。
        for child in values.keys where child > depth {
            let restart = levels[child]?.restart ?? child
            if restart > 0, depth < restart { values[child] = nil }
        }
        values[depth] = values[depth].map { $0 + 1 } ?? level.start
        counters[id] = values
        if level.format == "bullet" {
            return (Self.bullet(level.pattern), level.suffix, depth)
        }
        if level.format == "none" { return ("", "", depth) }
        var marker = level.pattern
        for rank in 0...8 {
            let value = values[rank] ?? levels[rank]?.start ?? 1
            marker = marker.replacingOccurrences(of: "%\(rank + 1)",
                                                with: Self.format(value, as: level.legal ? "decimal" : levels[rank]?.format ?? "decimal"))
        }
        return (marker, level.suffix, depth)
    }

    /// 项目符号多半是符号字体里的一个编码，换成普通的字；Word 第二级的空心圆是 Courier New 的字母 o。
    private static func bullet(_ pattern: String) -> String {
        switch pattern {
        case "o": "◦"
        case "\u{F0A7}": "▪"
        case "\u{F0FC}": "✓"
        case "\u{F0D8}": "➢"
        default: pattern.unicodeScalars.contains { (0xF000...0xF0FF).contains($0.value) } ? "•" : pattern
        }
    }

    private static func format(_ value: Int, as format: String) -> String {
        switch format {
        case "decimalZero": return value < 10 ? "0\(value)" : String(value)
        case "upperLetter", "lowerLetter":
            guard value > 0 else { return String(value) }
            var result = "", number = value
            while number > 0 {
                number -= 1
                result = String(Unicode.Scalar(65 + number % 26)!) + result
                number /= 26
            }
            return format == "lowerLetter" ? result.lowercased() : result
        case "upperRoman", "lowerRoman":
            guard (1...3999).contains(value) else { return String(value) }
            let values = [(1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"),
                          (50, "L"), (40, "XL"), (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")]
            var result = "", number = value
            for (amount, label) in values {
                result += String(repeating: label, count: number / amount)
                number %= amount
            }
            return format == "lowerRoman" ? result.lowercased() : result
        case "chineseCounting", "chineseCountingThousand", "ideographTraditional", "ideographDigital":
            guard (0...99).contains(value) else { return String(value) }
            let digits = Array("零一二三四五六七八九")
            if value < 10 { return String(digits[value]) }
            return (value >= 20 ? String(digits[value / 10]) : "") + "十"
                + (value % 10 == 0 ? "" : String(digits[value % 10]))
        default: return String(value)
        }
    }
}
