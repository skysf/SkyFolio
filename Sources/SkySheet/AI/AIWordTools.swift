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
    /// 一条改动，定位和核对都做完了，还没动手。要动的地方都已经按原来的样子换成了元素编号和第几个字，所以先后可以重排：
    /// 先改字（同一段从后往前），再加新的，最后换整块、删。
    private struct Plan {
        enum Stage: Int { case text, insert, look, replace, remove, append }
        let stage: Stage
        /// 从最外层到要动的那个元素。
        var trail: [Int] = []
        /// 只动一段里的几个字。
        var range: WordSelection?
        /// 字数会变（只改格式的不会）。
        var movesText = true
        /// 接在后面的倒着加，出来才是给的顺序。
        var isAfter = false
        let run: (inout WordFile) throws -> [Int]
        let block: String?
        let before: String
        let after: String

        /// 整个换掉、删掉它。
        var isWhole: Bool { stage == .replace || stage == .remove }

        /// 两条改动碰到同一处，先后不同结果就不同。
        func collides(with other: Plan) -> Bool {
            if let range, let theirs = other.range {
                return (movesText || other.movesText) && range.start.paragraph == theirs.start.paragraph
                    && range.start.offset < theirs.end.offset && theirs.start.offset < range.end.offset
            }
            func covers(_ whole: Plan, _ inner: Plan) -> Bool {
                guard whole.isWhole, let element = whole.trail.last, inner.trail.contains(element) else { return false }
                return !(inner.stage == .insert && inner.trail.last == element)   // 加在它旁边的不碰它
            }
            return covers(self, other) || covers(other, self)
        }
    }

    /// 动手的先后。
    private static func ordered(_ plans: [Plan]) -> [Plan] {
        func key(_ index: Int) -> (Int, Int, Int) {
            let plan = plans[index]
            return (plan.stage.rawValue, plan.range.map { -$0.start.offset } ?? 0, plan.isAfter ? -index : index)
        }
        return plans.indices.sorted { key($0) < key($1) }.map { plans[$0] }
    }

    static func edit(_ document: WordDocument, _ arguments: AIToolArguments) throws -> AIToolResult {
        guard let session = document.session else { throw AIToolError("This document is still opening.") }
        if let lock = session.file.lock { throw AIToolError("\(AIDocumentTools.label(document)) can't be edited. \(englishReason(lock))") }
        guard !session.isLocked else { throw AIToolError("This Word document is not ready for edits.") }
        guard !session.isComposing else { throw AIToolError("The user is composing text in this document. Wait until they finish, then read it again.") }
        guard let edits = try arguments.array("edits"), (1...100).contains(edits.count) else { throw AIToolError("Pass 1 to 100 edits.") }
        let model = try session.model()
        let plans = try edits.map { try plan(AIToolArguments($0), raw: $0, session: session, model: model) }
        for (index, plan) in plans.enumerated() {
            guard !plans[..<index].contains(where: plan.collides) else { throw AIToolError("Several edits touch the same place in \(plan.block ?? "one block"). Combine them, or send separate calls.") }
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
                for plan in ordered(plans) { touched.formUnion(try plan.run(&file)) }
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
        if let first = shown.compactMap({ session.shownBlock(of: $0) }).min(by: session.precedes) { document.editor?.page.show(first, at: "nearest") }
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
            return Plan(stage: .append, run: { try $0.insertBlocks(blocks, after: nil) }, block: nil, before: "", after: content)
        }
        let id = try arguments.requiredString("block").lowercased()
        guard let position = model.index(of: id), let element = session.names.element(named: id) else { throw AIToolError("No block \(id). Call read_document again.") }
        let block = model.blocks[position]
        guard [.paragraph, .heading, .table].contains(block.kind) else {
            throw AIToolError("Block \(id) is a \(block.kind.rawValue), which can't be edited here. Choose a paragraph, heading or table.")
        }
        let isTable = block.kind == .table
        let trail = session.file.trail(to: element)
        let find = raw["find"]?.stringValue
        if !isTable, session.file.joinsNext(element), operation != "replace_text", !(operation == "format" && find != nil) {
            // 读到的一块其实是两段：中间的段落标记被修订删掉了、还没定。整块动只会动到前一段。
            throw AIToolError("\(id) runs into the next paragraph through a tracked deletion. Ask the user to accept or reject that change in Word first; replace_text still works.")
        }

        switch operation {
        case "replace":
            try check(expect, [block.markdown, block.text], id)
            guard !isTable else { throw AIToolError("\(id) is a table. Use replace_text, set_cell, insert_row, delete_row, insert_after or delete.") }
            let content = withoutMarker(try text(), session.page.marker(of: element))
            let blocks = WordMarkdown.blocks(content)
            return Plan(stage: .replace, trail: trail, run: { file in
                guard !blocks.isEmpty else { try file.replaceText(in: file.whole(element), with: ""); return [element] }
                return try file.replaceParagraph(element, with: blocks)
            }, block: id, before: block.markdown, after: content)
        case "insert_after":
            try check(expect, [block.markdown, block.text], id)
            let content = try text()
            let blocks = WordMarkdown.blocks(content)
            guard !blocks.isEmpty else { throw AIToolError("There is nothing to insert.") }
            return Plan(stage: .insert, trail: trail, isAfter: true, run: { try $0.insertBlocks(blocks, after: element) }, block: id, before: "", after: content)
        case "delete":
            try check(expect, [block.markdown, block.text], id)
            return Plan(stage: .remove, trail: trail, run: { try $0.deleteBlocks([element]); return [] }, block: id, before: block.markdown, after: "")
        case "replace_text":
            try check(expect, [block.markdown, block.text], id)
            guard let find, !find.isEmpty else { throw AIToolError("replace_text needs a nonempty find string.") }
            let new = try text()
            let matches = session.file.matches(of: find, in: element)
            guard let match = matches.first else { throw AIToolError("find is absent from \(id). Give the plain text, without Markdown marks or the list number.") }
            guard matches.count == 1 else { throw AIToolError("find occurs more than once in \(id). Include more surrounding text.") }
            return Plan(stage: .text, trail: session.file.trail(to: match.start.paragraph), range: match, run: { file in
                try file.replaceText(in: match, with: new)
                return [match.start.paragraph]
            }, block: id, before: find, after: new)
        case "set_cell":
            guard isTable, let table = block.table else { throw AIToolError("set_cell needs a table id such as t1.") }
            let row = try arguments.requiredInt("row"), column = try arguments.requiredInt("column")
            guard table.rows.indices.contains(row), table.rows[row].indices.contains(column) else { throw AIToolError("Row \(row), column \(column) is outside \(id). Both are zero-based.") }
            try check(expect ?? "", [table.rows[row][column]], "That cell")
            let content = try text()
            guard let paragraphs = session.file.cellParagraphs(in: element, row: row, column: column), let first = paragraphs.first else {
                throw AIToolError("Row \(row), column \(column) is inside a merged cell. Use its first cell.")
            }
            return Plan(stage: .replace, trail: session.file.trail(to: first).dropLast(), run: { try $0.setCell(paragraphs, to: content) },
                        block: id, before: table.rows[row][column], after: content)
        case "insert_row", "delete_row":
            guard isTable, let table = block.table else { throw AIToolError("\(operation) needs a table id such as t1.") }
            let row = try arguments.requiredInt("row")
            if operation == "delete_row" {
                guard table.rows.indices.contains(row), let target = session.file.rowElement(in: element, row: row) else { throw AIToolError("Row \(row) is outside \(id). Rows are zero-based.") }
                try check(expect, [table.rows[row].joined(separator: " | ")], "That row")
                return Plan(stage: .remove, trail: trail + [target], run: { try $0.deleteRow(target); return [element] },
                            block: id, before: table.rows[row].joined(separator: " | "), after: "")
            }
            guard (-1..<table.rows.count).contains(row), let target = session.file.rowElement(in: element, row: max(0, row)) else {
                throw AIToolError("insert_row adds a row after row; use -1 for the top. \(id) has \(table.rows.count) rows.")
            }
            let cells = try arguments.stringArray("cells") ?? []
            guard cells.count <= table.columns else { throw AIToolError("\(id) has \(table.columns) columns; cells has \(cells.count).") }
            return Plan(stage: .insert, trail: trail + [target], isAfter: row >= 0, run: { [try $0.insertRow(beside: target, above: row < 0, cells: cells)] },
                        block: id, before: "", after: cells.joined(separator: " | "))
        case "format":
            try check(expect, [block.markdown, block.text], id)
            let changes = try textChanges(arguments)
            let align = try arguments.string("align"), style = try arguments.string("style")
            guard !changes.isEmpty || align != nil || style != nil else { throw AIToolError("format needs bold, italic, underline, strike, color, highlight, size, font, align or style.") }
            if let align, !["left", "center", "right", "justify"].contains(align) { throw AIToolError("align is left, center, right or justify.") }
            func apply(_ range: WordSelection, _ file: inout WordFile) throws -> Int {
                if let style { try file.setStyle(range, try file.style(style)) }
                for change in changes { try file.format(range, change) }
                if let align { try file.align(range, align == "justify" ? "both" : align) }
                return range.start.paragraph
            }
            guard let find else {
                return Plan(stage: .look, trail: trail, run: { file in try file.wholeParagraphs(in: element).map { try apply($0, &file) } },
                            block: id, before: block.text, after: block.text)
            }
            let matches = session.file.matches(of: find, in: element)
            guard let match = matches.first, matches.count == 1 else { throw AIToolError("find must occur exactly once in \(id).") }
            return Plan(stage: .text, trail: session.file.trail(to: match.start.paragraph), range: match, movesText: false, run: { [try apply(match, &$0)] },
                        block: id, before: find, after: find)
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
