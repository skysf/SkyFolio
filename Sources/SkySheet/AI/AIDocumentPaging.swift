import Foundation
import SkyDocs
import SkySheetMCPKit

@MainActor
extension AIDocumentTools {
    static func blockRange(_ arguments: AIToolArguments, model: DocumentModel) throws -> Range<Int> {
        if let section = try arguments.string("section") {
            guard !arguments.has("from"), !arguments.has("to") else {
                throw AIToolError("Pass either section or a block range.")
            }
            let headings = model.blocks.indices.filter {
                let block = model.blocks[$0]
                return block.level != nil && (block.id.caseInsensitiveCompare(section) == .orderedSame
                                              || block.text.caseInsensitiveCompare(section) == .orderedSame)
            }
            let idMatch = model.index(of: section).flatMap { model.blocks[$0].level != nil ? $0 : nil }
            guard let heading = idMatch ?? (headings.count == 1 ? headings[0] : nil) else {
                throw AIToolError("Use an unambiguous heading title or a heading block id from describe_document.")
            }
            return model.section(at: heading)
        }
        func index(_ key: String, fallback: Int) throws -> Int {
            guard let id = try arguments.string(key) else { return fallback }
            guard let index = model.index(of: id) else { throw AIToolError("No block \(id).") }
            return index
        }
        let start = try index("from", fallback: 0)
        let end = try index("to", fallback: model.blocks.count - 1) + 1
        guard start <= end, start < end || model.blocks.isEmpty else { throw AIToolError("from must precede or equal to.") }
        return start..<end
    }

    struct Page {
        var items: [JSONValue] = []
        var annotations: [JSONValue] = []
        var ids: Set<String> = []
        var next: String?
    }

    static func readPage(_ arguments: AIToolArguments, model: DocumentModel, range: Range<Int>,
                         includes: Set<DocumentAnnotation.Kind>, rawBlock: (DocumentBlock) -> String?) throws -> Page {
        // 批注和脚注也跟正文一起分页，否则一条很长的批注仍能挤满对话。
        let annotations = model.annotations.filter { annotation in
            includes.contains(annotation.kind) && (annotation.anchors.isEmpty ? range == model.blocks.indices
                : annotation.anchors.contains { model.index(of: $0).map(range.contains) ?? false })
        }
        let indexByID = Dictionary(uniqueKeysWithValues: annotations.enumerated().map { ($0.element.id, $0.offset + range.count) })
        let count = range.count + annotations.count
        var first = 0, offset = 0
        if let next = try arguments.string("next") {
            let parts = next.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let value = Int(parts[1]), value >= 0 else { throw AIToolError("Use the next cursor returned by read_document.") }
            let id = String(parts[0])
            if let index = model.index(of: id), range.contains(index) { first = index - range.lowerBound }
            else if let index = indexByID[id] { first = index }
            else { throw AIToolError("The next cursor does not belong to this selection.") }
            offset = value
        }
        var remaining = 20_000
        var page = Page()
        for index in first..<count {
            let block = index < range.count ? model.blocks[range.lowerBound + index] : nil
            let annotation = block == nil ? annotations[index - range.count] : nil
            let id = block?.id ?? annotation!.id
            if remaining <= 160 { page.next = "\(id):0"; break }
            let raw = block.flatMap(rawBlock)
            let text = raw ?? block?.markdown ?? annotation!.text
            let scalars = text.unicodeScalars
            guard let start = scalars.index(scalars.startIndex, offsetBy: offset, limitedBy: scalars.endIndex) else {
                throw AIToolError("The next cursor is past the end of that block.")
            }
            let end = scalars.index(start, offsetBy: remaining - 160, limitedBy: scalars.endIndex) ?? scalars.endIndex
            let excerpt = String(scalars[start..<end])
            var item: [String: JSONValue] = [
                "id": .string(id), "text": .string(excerpt), "offset": .number(Double(offset))
            ]
            if let block {
                // 整页的指纹管着这一页上所有的东西，删一页就对它。
                if let raw { item["fingerprint"] = .string(AIMarkdownTools.fingerprint(block.kind == .slide ? AISlideTools.contents(of: block.id, in: model) : raw)) }
                item["kind"] = .string(block.kind.rawValue)
                if let shape = block.shape { item["shape"] = .string(shape) }
                if let lines = block.lines {
                    item["line"] = .number(Double(lines.lowerBound))
                    item["end_line"] = .number(Double(lines.upperBound))
                }
                page.items.append(.object(item))
            } else if let annotation {
                item["kind"] = .string(annotation.kind.rawValue)
                item["anchors"] = .array(annotation.anchors.prefix(50).map(JSONValue.string))
                item["anchors_truncated"] = .bool(annotation.anchors.count > 50)
                item["author"] = annotation.author.map { .string(String($0.prefix(240))) }
                item["date"] = annotation.date.map { .string(String($0.prefix(100))) }
                item["change"] = annotation.change.map(JSONValue.string)
                page.annotations.append(.object(item))
            }
            page.ids.insert(id)
            remaining -= excerpt.unicodeScalars.count + 160
            if end != scalars.endIndex {
                page.next = "\(id):\(offset + excerpt.unicodeScalars.count)"
                break
            }
            offset = 0
        }
        return page
    }

    static func readTable(_ table: DocumentTable, id: String, arguments: AIToolArguments,
                          result: inout [String: JSONValue]) throws {
        let start = try arguments.int("start_row") ?? 0
        guard start >= 0, start <= table.rows.count else { throw AIToolError("start_row is outside the table.") }
        var remaining = 20_000
        var rows: [JSONValue] = []
        var truncatedCells = false
        for row in table.rows.dropFirst(start) {
            let limit = max(1, min(4_000, 19_000 / max(1, row.count) - 4))
            let values = row.map { String($0.unicodeScalars.prefix(limit)) }
            let cost = values.reduce(4) { $0 + $1.unicodeScalars.count + 4 }
            if !rows.isEmpty, cost > remaining || rows.count == 250 { break }
            if zip(row, values).contains(where: { $0 != $1 }) { truncatedCells = true }
            rows.append(.array(values.map(JSONValue.string)))
            remaining -= cost
        }
        let end = start + rows.count
        result["table"] = .string(id)
        result["rows"] = .array(rows)
        result["columns"] = .number(Double(table.columns))
        result["header_rows"] = .number(Double(table.headerRows))
        result["start_row"] = .number(Double(start))
        result["next_row"] = end < table.rows.count ? .number(Double(end)) : .null
        result["truncated_cells"] = .bool(truncatedCells)
        let merges = table.merged.filter { $0.row < end && $0.row + $0.rows > start }
        result["merges_truncated"] = .bool(merges.count > 500)
        result["merged"] = .array(merges.prefix(500).map { [
            "row": .number(Double($0.row)), "column": .number(Double($0.column)),
            "rows": .number(Double($0.rows)), "columns": .number(Double($0.columns))
        ] })
    }
}
