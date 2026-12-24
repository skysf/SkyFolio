import AppKit
import SkyDocs
import SkyOfficeEditor
import SkySheetCore
import SkySheetMCPKit
import SkyWord

/// AI 改 Word。规矩和 Markdown 一样：先读后改，`expect` 对不上整批不做；一次调用一步撤销；用户插进来改过就不许整轮撤。
/// 内容用一小套 Markdown 写，长什么样照文档里现成的段落来（WordFile.insertBlocks）。
@MainActor
enum AIWordTools {
    /// 一条改动，定位和核对都做完了，还没动手。
    private struct Plan {
        let run: (inout WordFile) throws -> [Int]
        let block: String?
        let before: String
        let after: String
        /// 动的是哪一块；整块换掉、删掉的不能和别的改动同时动它。
        let target: Int?
        let isWhole: Bool
    }

    static func edit(_ document: WordDocument, _ arguments: AIToolArguments) throws -> AIToolResult {
        guard let session = document.session else { throw AIToolError("This document is still opening.") }
        if let lock = session.file.lock { throw AIToolError("\(AIDocumentTools.label(document)) can't be edited. \(englishReason(lock))") }
        guard !session.isLocked else { throw AIToolError("This Word document is not ready for edits.") }
        guard !session.isComposing else { throw AIToolError("The user is composing text in this document. Wait until they finish, then read it again.") }
        guard let edits = try arguments.array("edits"), (1...100).contains(edits.count) else { throw AIToolError("Pass 1 to 100 edits.") }
        let model = try session.model()
        let plans = try edits.map { try plan(AIToolArguments($0), raw: $0, session: session, model: model) }
        for plan in plans where plan.isWhole {
            guard plans.count(where: { $0.target == plan.target }) == 1 else { throw AIToolError("Several edits touch \(plan.block ?? "one block"). Combine them, or send separate calls.") }
        }

        let before = session.revision
        let client = AISession.shared.clientName
        var round = document.aiRound
        if round?.id != AIMarkdownTools.roundID || round?.client != client {
            round = WordAIRound(id: AIMarkdownTools.roundID, initial: session.file, client: client, ledger: AIRoundLedger(snapshotRevision: before))
            document.aiMarks = []
        }
        guard var round else { return .ok([:]) }
        let contiguous = round.ledger.expectedRevision == before ? round.steps : 0
        if contiguous == 0 { round.marksBeforeSteps.removeAll() }
        round.marksBeforeSteps.append(document.aiMarks)
        document.aiRound = round
        var touched: Set<Int> = []
        do {
            try document.applyAI(String(localized: "Edit Document with AI"), round: round.id) { file in
                for plan in plans { touched.formUnion(try plan.run(&file)) }
                return session.selection
            }
        } catch let error as AIToolError { throw error }
        catch { throw AIToolError("Nothing was changed: \(error.localizedDescription)") }
        round.ledger.noteAIStep(before: before, after: session.revision)
        round.steps = contiguous + 1
        round.changes += plans.count
        document.aiRound = round
        _ = try session.model()   // 新加的块在这里得到编号
        let shown = touched.filter { session.shownBlock(of: $0) != nil }
        document.aiMarks.formUnion(shown.compactMap { session.shownBlock(of: $0) })
        document.tab?.banner = String(localized: "\(round.client) edited \(round.changes) places")
        document.tab?.canUndoRound = true
        if let first = plans.compactMap(\.target).first ?? shown.min(), let block = session.shownBlock(of: first) { document.editor?.page.show(block, at: "nearest") }
        AIDocumentTools.makeCurrent(document)

        var result: [String: JSONValue] = [
            "document": .string(AIDocumentTools.label(document)),
            "changed_blocks": .array(Set(shown.compactMap(session.blockName)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map(JSONValue.string)),
            "changes": .array(plans.prefix(25).map { ["block_before": $0.block.map(JSONValue.string) ?? .null, "before": .string(String($0.before.prefix(160))), "after": .string(String($0.after.prefix(160)))] }),
            "change_count": .number(Double(plans.count)), "changes_truncated": .bool(plans.count > 25),
            "save": document.fileURL == nil ? "unsaved" : "queued",
        ]
        if session.file.tracksChanges { result["notice"] = "Track Changes is on in this document, but SkyFolio saves edits without revision marks. Tell the user." }
        AIDocumentTools.addReloadNotice(document, to: &result)
        return .ok(.object(result), changed: true)
    }

    private static func englishReason(_ lock: WordFile.Lock) -> String {
        switch lock {
        case .protected: "Editing is restricted in Word; the user has to turn that off there."
        case .signed: "It is digitally signed, and any edit would break the signature."
        case .unsupported: "SkyFolio can read it but can't write it back safely."
        }
    }

    // MARK: - 一条改动

    private static func plan(_ arguments: AIToolArguments, raw: JSONValue, session: WordEditSession, model: DocumentModel) throws -> Plan {
        let operation = try arguments.requiredString("op")
        func text() throws -> String {
            guard let text = raw["text"]?.stringValue else { throw AIToolError("text must be a string.") }
            guard text.utf8.count <= 2 * 1024 * 1024 else { throw AIToolError("text is too long.") }
            return text
        }
        func check(_ expected: String?, _ actual: [String], _ what: String) throws {
            guard let expected else { throw AIToolError("\(operation) needs expect from read_document.") }
            guard actual.contains(where: { $0 == expected || AIMarkdownTools.fingerprint($0) == expected }) else {
                throw AIToolError("\(what) changed since you read it. Call read_document again; nothing was edited.")
            }
        }
        let expect = raw["expect"]?.stringValue
        if operation == "append" {
            guard !arguments.has("block") else { throw AIToolError("Omit block for append.") }
            let content = try text()
            let blocks = WordMarkdown.blocks(content)
            guard !blocks.isEmpty else { throw AIToolError("There is nothing to append.") }
            return Plan(run: { try $0.insertBlocks(blocks, after: nil) }, block: nil, before: "", after: content, target: nil, isWhole: false)
        }
        let id = try arguments.requiredString("block").lowercased()
        guard let position = model.index(of: id), let element = session.names.element(named: id) else { throw AIToolError("No block \(id). Call read_document again.") }
        let block = model.blocks[position]
        guard [.paragraph, .heading, .table].contains(block.kind) else {
            throw AIToolError("Block \(id) is a \(block.kind.rawValue), which can't be edited here. Choose a paragraph, heading or table.")
        }
        let isTable = block.kind == .table
        func paragraph() throws -> Int {
            guard !isTable else { throw AIToolError("\(id) is a table. Use replace_text, set_cell, insert_row, delete_row, insert_after or delete.") }
            return element
        }

        switch operation {
        case "replace":
            try check(expect, [block.markdown, block.text], id)
            let target = try paragraph()
            let content = withoutMarker(try text(), session.page.marker(of: target))
            let blocks = WordMarkdown.blocks(content)
            return Plan(run: { file in
                guard !blocks.isEmpty else { try file.replaceText(in: file.whole(target), with: ""); return [target] }
                return try file.replaceParagraph(target, with: blocks)
            }, block: id, before: block.markdown, after: content, target: element, isWhole: true)
        case "insert_after":
            try check(expect, [block.markdown, block.text], id)
            let content = try text()
            let blocks = WordMarkdown.blocks(content)
            guard !blocks.isEmpty else { throw AIToolError("There is nothing to insert.") }
            return Plan(run: { try $0.insertBlocks(blocks, after: element) }, block: id, before: "", after: content, target: element, isWhole: false)
        case "delete":
            try check(expect, [block.markdown, block.text], id)
            return Plan(run: { try $0.deleteBlocks([element]); return [] }, block: id, before: block.markdown, after: "", target: element, isWhole: true)
        case "replace_text":
            try check(expect, [block.markdown, block.text], id)
            guard let find = raw["find"]?.stringValue, !find.isEmpty else { throw AIToolError("replace_text needs a nonempty find string.") }
            let new = try text()
            let matches = session.file.matches(of: find, in: element)
            guard let match = matches.first else { throw AIToolError("find is absent from \(id). Give the plain text, without Markdown marks or the list number.") }
            guard matches.count == 1 else { throw AIToolError("find occurs more than once in \(id). Include more surrounding text.") }
            return Plan(run: { file in
                // 同一段里前面的改动可能挪了位置，动手时重新找一遍。
                guard let match = file.matches(of: find, in: element).first else { throw AIToolError("Two edits in \(id) overlap. Send separate calls.") }
                try file.replaceText(in: match, with: new)
                return [match.start.paragraph]
            }, block: id, before: find, after: new, target: match.start.paragraph == element ? element : nil, isWhole: false)
        case "set_cell":
            guard isTable, let table = block.table else { throw AIToolError("set_cell needs a table id such as t1.") }
            let row = try arguments.requiredInt("row"), column = try arguments.requiredInt("column")
            guard table.rows.indices.contains(row), table.rows[row].indices.contains(column) else { throw AIToolError("Row \(row), column \(column) is outside \(id). Both are zero-based.") }
            try check(expect ?? "", [table.rows[row][column]], "That cell")
            let content = try text()
            guard session.file.cellParagraphs(in: element, row: row, column: column) != nil else { throw AIToolError("Row \(row), column \(column) is inside a merged cell. Use its first cell.") }
            return Plan(run: { try $0.setCell(in: element, row: row, column: column, to: content) }, block: id, before: table.rows[row][column], after: content, target: nil, isWhole: false)
        case "insert_row", "delete_row":
            guard isTable, let table = block.table else { throw AIToolError("\(operation) needs a table id such as t1.") }
            let row = try arguments.requiredInt("row")
            if operation == "delete_row" {
                guard table.rows.indices.contains(row) else { throw AIToolError("Row \(row) is outside \(id). Rows are zero-based.") }
                try check(expect, [table.rows[row].joined(separator: " | ")], "That row")
                return Plan(run: { try $0.deleteRow(in: element, row: row); return [element] }, block: id, before: table.rows[row].joined(separator: " | "), after: "", target: element, isWhole: true)
            }
            guard (-1..<table.rows.count).contains(row) else { throw AIToolError("insert_row adds a row after row; use -1 for the top. \(id) has \(table.rows.count) rows.") }
            let cells = try arguments.stringArray("cells") ?? []
            guard cells.count <= table.columns else { throw AIToolError("\(id) has \(table.columns) columns; cells has \(cells.count).") }
            return Plan(run: { try $0.insertRow(in: element, after: row, cells: cells); return [element] }, block: id, before: "", after: cells.joined(separator: " | "), target: element, isWhole: true)
        case "format":
            try check(expect, [block.markdown, block.text], id)
            let changes = try textChanges(arguments)
            let align = try arguments.string("align"), style = try arguments.string("style")
            guard !changes.isEmpty || align != nil || style != nil else { throw AIToolError("format needs bold, italic, underline, strike, color, highlight, size, font, align or style.") }
            if let align, !["left", "center", "right", "justify"].contains(align) { throw AIToolError("align is left, center, right or justify.") }
            let find = raw["find"]?.stringValue
            if let find, session.file.matches(of: find, in: element).count != 1 { throw AIToolError("find must occur exactly once in \(id).") }
            return Plan(run: { file in
                let ranges = find.map { file.matches(of: $0, in: element) } ?? file.wholeParagraphs(in: element)
                for range in ranges {
                    if let style { try file.setStyle(range, try file.style(style)) }
                    for change in changes { try file.format(range, change) }
                    if let align { try file.align(range, align == "justify" ? "both" : align) }
                }
                return ranges.map(\.start.paragraph)
            }, block: id, before: find ?? block.text, after: find ?? block.text, target: nil, isWhole: false)
        default:
            throw AIToolError("Unknown edit op for Word: \(operation).")
        }
    }

    /// AI 看到的列表项带着编号（「1. 甲」），改的时候常常原样带回来，不能再写进字里。
    private static func withoutMarker(_ text: String, _ marker: String?) -> String {
        guard let marker, !marker.isEmpty else { return text }
        let trimmed = text.drop(while: \.isWhitespace)
        guard trimmed.hasPrefix(marker) else { return text }
        let rest = trimmed.dropFirst(marker.count)
        return rest.isEmpty || rest.first?.isWhitespace == true || marker.last?.isPunctuation == true ? String(rest.drop(while: \.isWhitespace)) : text
    }

    private static func textChanges(_ arguments: AIToolArguments) throws -> [WordTextChange] {
        var changes: [WordTextChange] = []
        if let on = try arguments.bool("bold") { changes.append(.bold(on)) }
        if let on = try arguments.bool("italic") { changes.append(.italic(on)) }
        if let on = try arguments.bool("underline") { changes.append(.underline(on)) }
        if let on = try arguments.bool("strike") { changes.append(.strike(on)) }
        if let color = try arguments.string("color") {
            let hex = color.hasPrefix("#") ? String(color.dropFirst()) : color
            guard color == "auto" || (hex.count == 6 && hex.allSatisfy(\.isHexDigit)) else { throw AIToolError("color is a hex value such as #C00000, or auto.") }
            changes.append(.color(color == "auto" ? nil : hex.uppercased()))
        }
        if let name = try arguments.string("highlight") {
            guard name == "none" || WordPage.highlights[name] != nil else { throw AIToolError("highlight is none or one of \(WordPage.highlights.keys.sorted().joined(separator: ", ")).") }
            changes.append(.highlight(name == "none" ? nil : name))
        }
        if let size = try arguments.double("size") {
            guard (1...400).contains(size) else { throw AIToolError("size is in points, 1 to 400.") }
            changes.append(.size(size))
        }
        if let font = try arguments.string("font"), !font.isEmpty { changes.append(.font(font)) }
        return changes
    }

    // MARK: - 撤销

    static func undo(_ document: WordDocument, _ arguments: AIToolArguments) throws -> AIToolResult {
        let client = AISession.shared.clientName
        if try arguments.bool("round") == true {
            try undoRound(document, client: client)
            return .ok(["document": .string(AIDocumentTools.label(document)), "undone": "round"])
        }
        guard let session = document.session, !session.isComposing, var round = document.aiRound, round.client == client, round.steps > 0,
              round.ledger.expectedRevision == session.revision else {
            throw AIToolError("There is no consecutive AI edit of yours to undo. Changes made by the user are protected.")
        }
        let before = session.revision
        session.undo()
        guard session.revision != before else { throw AIToolError("There is no edit of yours left to undo.") }
        round.steps -= 1
        round.ledger.noteAIStep(before: before, after: session.revision)
        document.aiMarks = round.marksBeforeSteps.popLast() ?? []
        document.aiRound = round
        return .ok(["document": .string(AIDocumentTools.label(document)), "undone": "last change"])
    }

    static func undoRound(_ document: WordDocument, client: String? = nil) throws {
        guard let session = document.session, session.canEdit, !session.isComposing, let round = document.aiRound, client == nil || client == round.client else {
            throw AIToolError("There is no AI round to undo now.")
        }
        guard round.ledger.onlyAIChanged(currentRevision: session.revision) else {
            throw AIToolError("The user edited this document during or after the round. Undoing the round would remove their changes.")
        }
        try document.applyAI(String(localized: "Undo AI Changes"), round: round.id) { file in
            file = round.initial
            return nil
        }
        document.aiRound = nil
        document.aiMarks = []
        document.tab?.banner = nil
    }
}
