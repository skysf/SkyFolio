import Foundation

/// AI 往 Word、PPT 里写内容时用的那一小套 Markdown：标题、列表、引用、表格，字里的粗体、斜体、删除线、代码和链接。
/// 认不出来的写法当普通文字，一个字不丢。
public enum RichMarkdown {
    public static func blocks(_ text: String) -> [RichBlock] {
        let lines = RichText.cleaned(text).components(separatedBy: "\n")
        var result: [RichBlock] = []
        var paragraph: [String] = []
        func flush() {
            // 挨着的几行是同一段；行尾两个空格或反斜杠是段内换行。
            guard !paragraph.isEmpty else { return }
            var joined = ""
            for (index, line) in paragraph.enumerated() {
                let breaks = line.hasSuffix("  ") || line.hasSuffix("\\")
                var body = Substring(line)
                if line.hasSuffix("\\") { body = body.dropLast() }
                joined += body.trimmingCharacters(in: .whitespaces)
                if index < paragraph.count - 1 { joined += breaks ? "\n" : joinsWithoutSpace(joined, paragraph[index + 1]) ? "" : " " }
            }
            result.append(.paragraph(.body, runs(joined)))
            paragraph = []
        }
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
            } else if let table = table(lines[index...]) {
                flush()
                result.append(table.block)
                index += table.lines
                continue
            } else if let heading = heading(trimmed) {
                flush()
                result.append(heading)
            } else if trimmed == "---" || trimmed == "***" || trimmed == "\\newpage" {
                flush()
                if trimmed == "\\newpage" { result.append(.pageBreak) }
            } else if let item = item(line) {
                flush()
                result.append(item)
            } else if trimmed.hasPrefix(">") {
                flush()
                result.append(.paragraph(.quote, runs(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))))
            } else {
                paragraph.append(line)
            }
            index += 1
        }
        flush()
        return result
    }

    /// 中文断行不加空格。
    private static func joinsWithoutSpace(_ before: String, _ after: String) -> Bool {
        func isWide(_ scalar: Unicode.Scalar?) -> Bool { scalar.map { (0x2E80...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) } ?? false }
        return isWide(before.unicodeScalars.last) || isWide(after.trimmingCharacters(in: .whitespaces).unicodeScalars.first)
    }

    private static func heading(_ line: String) -> RichBlock? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
        return .paragraph(.heading(level), runs(line.dropFirst(level).trimmingCharacters(in: .whitespaces)))
    }

    private static func item(_ line: String) -> RichBlock? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let body = line.trimmingCharacters(in: .whitespaces)
        let level = min(8, indent / 2)
        if let first = body.first, "-*+•".contains(first), body.dropFirst().first == " " {
            return .paragraph(.bullet(level), runs(body.dropFirst(2).trimmingCharacters(in: .whitespaces)))
        }
        let digits = body.prefix(while: \.isNumber)
        guard (1...4).contains(digits.count), let mark = body.dropFirst(digits.count).first, mark == "." || mark == ")",
              body.dropFirst(digits.count + 1).first == " " else { return nil }
        return .paragraph(.numbered(level), runs(body.dropFirst(digits.count + 2).trimmingCharacters(in: .whitespaces)))
    }

    private static func table(_ lines: ArraySlice<String>) -> (block: RichBlock, lines: Int)? {
        func cells(_ line: String) -> [String]? {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("|") else { return nil }
            var cells = [""]
            var escaped = false
            for character in line.dropFirst() {
                if escaped {
                    cells[cells.count - 1] += character == "|" ? "|" : "\\" + String(character)
                    escaped = false
                } else if character == "\\" { escaped = true }
                else if character == "|" { cells.append("") }
                else { cells[cells.count - 1].append(character) }
            }
            if cells.count > 1, cells.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { cells.removeLast() }
            return cells.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard let first = lines.first, let header = cells(first), lines.count > 1, let divider = cells(lines[lines.startIndex + 1]),
              divider.count == header.count, divider.allSatisfy({ !$0.isEmpty && $0.contains("-") && $0.allSatisfy { "-: ".contains($0) } }) else { return nil }
        var rows = [header]
        var count = 2
        for line in lines.dropFirst(2) {
            guard let row = cells(line) else { break }
            rows.append(Array(row.prefix(header.count)) + Array(repeating: "", count: max(0, header.count - row.count)))
            count += 1
        }
        let hasHeader = header.contains { !$0.isEmpty }
        return (.table((hasHeader ? rows : Array(rows.dropFirst())).map { $0.map(runs) }, hasHeader: hasHeader), count)
    }

    // MARK: - 字里的写法

    /// 从左往右找成对的记号。配不上对的记号就是普通的字：`2 * 3`、`a_b_c` 不会变样。
    public static func runs(_ text: String) -> [RichRun] {
        var result: [RichRun] = []
        parse(Array(text), RichRun(""), into: &result)
        return result
    }

    private static func parse(_ text: [Character], _ style: RichRun, into result: inout [RichRun]) {
        var plain = ""
        func flush() {
            guard !plain.isEmpty else { return }
            var run = style
            run.text = plain
            result.append(run)
            plain = ""
        }
        var index = 0
        while index < text.count {
            let character = text[index]
            if character == "\\", index + 1 < text.count, "\\`*_{}[]()#+-.!|~>".contains(text[index + 1]) {
                plain.append(text[index + 1])
                index += 2
                continue
            }
            if character == "`", let end = text[(index + 1)...].firstIndex(of: "`"), end > index + 1 {
                flush()
                var run = style
                run.text = String(text[(index + 1)..<end])
                run.code = true
                result.append(run)
                index = end + 1
                continue
            }
            if character == "[", style.link == nil, let link = link(text, from: index) {
                flush()
                var inner = style
                inner.link = link.target
                parse(link.label, inner, into: &result)
                index = link.end
                continue
            }
            if let mark = mark(text, at: index), let end = closing(mark, in: text, from: index + mark.count) {
                flush()
                var inner = style
                switch mark {
                case ["*", "*"], ["_", "_"]: inner.bold = true
                case ["~", "~"]: inner.strike = true
                default: inner.italic = true
                }
                parse(Array(text[(index + mark.count)..<end]), inner, into: &result)
                index = end + mark.count
                continue
            }
            plain.append(character)
            index += 1
        }
        flush()
    }

    private static func mark(_ text: [Character], at index: Int) -> [Character]? {
        let character = text[index]
        guard "*_~".contains(character) else { return nil }
        let isDouble = index + 1 < text.count && text[index + 1] == character
        if character == "~", !isDouble { return nil }
        let length = isDouble ? 2 : 1
        // 记号后面得紧跟着字；下划线还不能夹在单词中间。
        guard index + length < text.count, !text[index + length].isWhitespace else { return nil }
        if character == "_", index > 0, text[index - 1].isLetter || text[index - 1].isNumber { return nil }
        return Array(repeating: character, count: length)
    }

    private static func closing(_ mark: [Character], in text: [Character], from start: Int) -> Int? {
        var index = start
        while index + mark.count <= text.count {
            if text[index] == "\\" { index += 2; continue }
            if text[index] == "`", let end = text[(index + 1)...].firstIndex(of: "`") { index = end + 1; continue }
            if Array(text[index..<(index + mark.count)]) == mark, index > start, !text[index - 1].isWhitespace {
                let isLonger = mark.count == 1 && ((index + 1 < text.count && text[index + 1] == mark[0]) || text[index - 1] == mark[0])
                let next = index + mark.count
                let splitsWord = mark[0] == "_" && next < text.count && (text[next].isLetter || text[next].isNumber)
                if !isLonger, !splitsWord { return index }
                if isLonger { index += 2; continue }
            }
            index += 1
        }
        return nil
    }

    private static func link(_ text: [Character], from start: Int) -> (label: [Character], target: String, end: Int)? {
        var depth = 0
        var index = start
        while index < text.count {
            if text[index] == "\\" { index += 2; continue }
            if text[index] == "[" { depth += 1 }
            if text[index] == "]" { depth -= 1; if depth == 0 { break } }
            index += 1
        }
        guard index + 1 < text.count, text[index + 1] == "(", index > start + 1 else { return nil }
        var target = ""
        var position = index + 2
        var open = 1
        while position < text.count {
            if text[position] == "(" { open += 1 }
            if text[position] == ")" { open -= 1; if open == 0 { break } }
            target.append(text[position])
            position += 1
        }
        guard position < text.count else { return nil }
        target = target.trimmingCharacters(in: .whitespaces)
        if target.hasPrefix("<"), target.hasSuffix(">") { target = String(target.dropFirst().dropLast()) }
        guard RichText.isWebLink(target) else { return nil }
        return (Array(text[(start + 1)..<index]), target, position + 1)
    }
}

extension RichMarkdown {
    /// 反过来：几小段字写成 Markdown。写出来的再读回去还是这几段。
    public static func written(_ runs: [RichRun]) -> String {
        var merged: [RichRun] = []
        for run in runs where !run.text.isEmpty {
            var plain = run
            plain.text = merged.last?.text ?? ""
            if let last = merged.last, last == plain { merged[merged.count - 1].text += run.text } else { merged.append(run) }
        }
        return merged.map { run in
            // 记号得紧贴着字：两头的空格放在外面。
            let body = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty, let range = run.text.range(of: body) else { return run.text }
            var text = run.code ? "`\(body)`" : body.reduce(into: "") { $0 += "\\`*_~[]".contains($1) ? "\\" + String($1) : String($1) }
            if run.bold { text = "**\(text)**" }
            if run.italic { text = "_\(text)_" }
            if run.strike { text = "~~\(text)~~" }
            if let link = run.link { text = "[\(text)](<\(link.replacingOccurrences(of: ">", with: "%3E"))>)" }
            return run.text[..<range.lowerBound] + text + run.text[range.upperBound...]
        }.joined()
    }
}
