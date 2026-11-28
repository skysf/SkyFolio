import Foundation
import SkyDocs

extension WordDocumentReader {
    private struct CellSpan {
        let row: Int, column: Int, columns: Int
        var rows = 1
    }

    func table(_ node: WordElement, block: String, story: Story) throws -> DocumentTable {
        let columnLimit = 256
        let gridWidth = node.child("tblGrid")?.wordChildren("gridCol").count ?? 0
        guard gridWidth <= columnLimit else { throw DocumentReadError.tooLarge }
        var width = gridWidth
        var rows: [[String]] = [], spans: [CellSpan] = []
        var previous: [Int: Int] = [:]
        var headers = 0
        for row in children("tr", in: node) {
            try checkTime()
            let properties = row.child("trPr")
            if let deletion = properties?.child("del") {
                annotations.revision("row_deletion", node: deletion, text: row.literalText(), block: block)
                continue
            }
            if let insertion = properties?.child("ins") {
                annotations.revision("row_insertion", node: insertion, text: row.literalText(), block: block)
            }
            if let change = properties?.child("trPrChange") {
                annotations.revision("row_format", node: change, text: row.literalText(), block: block)
            }
            if headers == rows.count, Self.enabled(properties?.child("tblHeader")) { headers += 1 }
            let rowIndex = rows.count
            var column = try gridValue(properties?.child("gridBefore"), default: 0, limit: columnLimit)
            var values = Array(repeating: "", count: column)
            var active: [Int: Int] = [:]
            for cell in children("tc", in: row) {
                let properties = cell.child("tcPr")
                let span = try gridValue(properties?.child("gridSpan"), default: 1, limit: columnLimit)
                guard span > 0, column + span <= columnLimit else { throw DocumentReadError.tooLarge }
                let vertical = properties?.child("vMerge").map { $0.val ?? "continue" }
                if let change = properties?.child("tcPrChange") {
                    annotations.revision("cell_format", node: change, text: cell.literalText(), block: block)
                }
                if vertical == "continue", let index = previous[column], spans[index].columns == span {
                    spans[index].rows += 1
                    active[column] = index
                    values.append(contentsOf: repeatElement("", count: span))
                } else {
                    if vertical == "continue" { unreadable.insert("irregular vertical table merge") }
                    values.append(try cellText(cell, block: block, story: story))
                    values.append(contentsOf: repeatElement("", count: span - 1))
                    if span > 1 || vertical == "restart" {
                        if vertical == "restart" { active[column] = spans.count }
                        spans.append(CellSpan(row: rowIndex, column: column, columns: span))
                    }
                }
                column += span
            }
            let after = try gridValue(properties?.child("gridAfter"), default: 0, limit: columnLimit)
            guard values.count + after <= columnLimit else { throw DocumentReadError.tooLarge }
            values.append(contentsOf: repeatElement("", count: after))
            width = max(width, values.count)
            rows.append(values)
            previous = active
        }
        guard rows.count <= 500_000 / max(1, width) else { throw DocumentReadError.tooLarge }
        let padded = rows.map { $0 + repeatElement("", count: width - $0.count) }
        return DocumentTable(rows: padded, headerRows: headers, merged: spans.compactMap {
            guard $0.rows > 1 || $0.columns > 1 else { return nil }
            return .init(row: $0.row, column: $0.column, rows: $0.rows, columns: $0.columns)
        })
    }

    /// 用于表格单元格、页眉、页脚和文本框，保留段落分隔。嵌套表格在该位置展开供 AI 阅读。
    func cellText(_ container: WordElement, block: String, story: Story) throws -> String {
        var lines: [String] = []
        for child in container.children where child.isWord {
            switch child.name {
            case "p": lines.append(try contents(child, block: block, story: story).plain)
            case "tbl":
                let nested = try table(child, block: block, story: story)
                lines.append(nested.rows.map { $0.joined(separator: " | ") }.joined(separator: "\n"))
            case "sdt":
                if let content = child.child("sdtContent") {
                    lines.append(try cellText(content, block: block, story: story))
                }
            case "ins", "moveTo", "del", "moveFrom":
                if let change = Self.change(for: child.name) {
                    annotations.revision(change, node: child, text: child.literalText(), block: block)
                }
                if child.name == "ins" || child.name == "moveTo" {
                    lines.append(try cellText(child, block: block, story: story))
                }
            case "customXml": lines.append(try cellText(child, block: block, story: story))
            case "altChunk": lines.append(unsupported("embedded external or alternate content"))
            default: break
            }
        }
        return lines.joined(separator: "\n")
    }

    func tableMarkdown(_ table: DocumentTable) -> String {
        guard table.columns > 0, !table.rows.isEmpty else { return "[Empty table]" }
        let divider = "|" + String(repeating: " --- |", count: table.columns)
        var lines = table.rows.map {
            "| " + $0.map { $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " / ") }
                .joined(separator: " | ") + " |"
        }
        lines.insert(divider, at: 1)
        return lines.joined(separator: "\n")
    }

    private func children(_ name: String, in node: WordElement) -> [WordElement] {
        node.children.filter(\.isWord).flatMap { child -> [WordElement] in
            if child.name == name { return [child] }
            if child.name == "sdt", let content = child.child("sdtContent") { return children(name, in: content) }
            if ["customXml", "ins", "moveTo"].contains(child.name) { return children(name, in: child) }
            return []
        }
    }

    private func gridValue(_ element: WordElement?, default fallback: Int, limit: Int) throws -> Int {
        guard let raw = element?.val else { return fallback }
        guard let number = Int(raw), (0...limit).contains(number) else { throw DocumentReadError.tooLarge }
        return number
    }
}
