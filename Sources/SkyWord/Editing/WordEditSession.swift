import Foundation
import Observation
import SkyDocs
import SkyOPC

/// 工具栏要显示的：选中的字、光标所在的段落现在是什么样。
public struct WordFormatState: Equatable, Sendable {
    public var bold = false, italic = false, underline = false, strike = false
    /// 段落样式的编号和名字。
    public var style = ""
    public var styleName = ""
    public var heading: Int?
    public var align = "left"
    public var list: WordListKind?
    public var size: Double?
    public var font: String?
    public var color: String?
    public var link: String?
    public var isInTable = false
    public var hasSelection = false
}

/// 正在编辑的一份 Word 文档：现在的内容、选区、撤销。三端共用；画面在网页视图里，改动都由这里做，网页只负责显示和输入。
///
/// 打字例外：字由系统直接写进网页（输入法、听写、自动更正都靠它），写完把整段文字告诉这里，这里算出差在哪、改到文档上。
@MainActor
@Observable
public final class WordEditSession {
    private struct Step {
        let file: WordFile
        let selection: WordSelection?
        let title: String
        /// 连着打的字并成一步：同一段、接着上次的位置、隔得不久。
        var typing: (paragraph: Int, next: Int, at: ContinuousClock.Instant)?
    }

    public private(set) var file: WordFile
    public private(set) var selection: WordSelection?
    public private(set) var format = WordFormatState()
    /// 每改一次（撤销也算）加一。
    public private(set) var revision = 0
    public private(set) var problem: String?
    public var undoTitle: String? { undoSteps.last?.title }
    public var redoTitle: String? { redoSteps.last?.title }
    public var isLocked = false
    /// 正在用输入法拼字：这时外面不能换内容。
    public private(set) var isComposing = false

    /// 内容变了。第二个参数是真的话是打字，可以攒一攒再存。
    @ObservationIgnored public var onChange: ((_ title: String, _ isTyping: Bool) -> Void)?
    /// 把更新送到网页（工具栏、撤销、AI 引起的；网页自己发来的走返回值）。
    @ObservationIgnored public var onUpdate: (([String: Any]) -> Void)?
    @ObservationIgnored public var onOpenLink: ((String) -> Void)?
    @ObservationIgnored public let names = WordBlockNames()
    @ObservationIgnored public private(set) var page: WordPage
    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    /// 没选字就按了粗体：下一个打的字带上。
    @ObservationIgnored private var pending: [WordTextChange] = []
    @ObservationIgnored private var content: (revision: Int, model: DocumentModel)?

    public init(_ file: WordFile) {
        self.file = file
        page = WordPage(file)
        _ = try? model()
    }

    public var canEdit: Bool { file.lock == nil && !isLocked }

    /// AI 读的内容。同一版只算一次。
    public func model() throws -> DocumentModel {
        if let content, content.revision == revision { return content.model }
        let model = try file.model(names: names)
        content = (revision, model)
        return model
    }

    // MARK: - 改

    /// 所有改动都从这里过。`edit` 改一份副本，返回改完选区在哪；出错就当没发生。返回要送给网页的更新。
    @discardableResult
    public func perform(_ title: String, _ edit: (inout WordFile) throws -> WordSelection?) throws -> [String: Any] {
        guard canEdit else { throw WordEditError.locked(file.lock ?? .unsupported) }
        var next = file
        let selected = try edit(&next)
        return commit(next, selected: selected, title: title, typing: nil)
    }

    /// 同上，再把更新送到网页。
    public func change(_ title: String, _ edit: (inout WordFile) throws -> WordSelection?) {
        do {
            let update = try perform(title, edit)
            problem = nil
            onUpdate?(update)
        } catch { problem = error.localizedDescription }
    }

    private func commit(_ next: WordFile, selected: WordSelection?, title: String, typing: (paragraph: Int, from: Int, next: Int)?) -> [String: Any] {
        let now = ContinuousClock.now
        var step = Step(file: file, selection: selection, title: title)
        if let typing { step.typing = (typing.paragraph, typing.next, now) }
        if let typing, let last = undoSteps.last?.typing, redoSteps.isEmpty, last.paragraph == typing.paragraph, last.next == typing.from,
           now - last.at < .seconds(2) {
            undoSteps[undoSteps.count - 1].typing = step.typing
        } else {
            undoSteps.append(step)
            if undoSteps.count > 200 { undoSteps.removeFirst() }
        }
        redoSteps = []
        return show(next, selected: selected, title: title, isTyping: typing != nil)
    }

    private func show(_ next: WordFile, selected: WordSelection?, title: String, isTyping: Bool) -> [String: Any] {
        let before = page
        file = next
        page = WordPage(next)
        revision += 1
        selection = selected
        pending = []
        refreshFormat()
        onChange?(title, isTyping)
        return message(page.update(from: before), selected: selected)
    }

    public func undo() {
        guard canEdit, !isComposing, let step = undoSteps.popLast() else { return }
        redoSteps.append(Step(file: file, selection: selection, title: step.title))
        onUpdate?(show(step.file, selected: step.selection, title: step.title, isTyping: false))
    }

    public func redo() {
        guard canEdit, !isComposing, let step = redoSteps.popLast() else { return }
        undoSteps.append(Step(file: file, selection: selection, title: step.title))
        onUpdate?(show(step.file, selected: step.selection, title: step.title, isTyping: false))
    }

    /// 换成另一份内容（恢复旧版本、外面改过重新载入）。`keepsUndo` 为真时能撤回来。
    public func replace(with new: WordFile, title: String, keepsUndo: Bool) {
        if keepsUndo {
            undoSteps.append(Step(file: file, selection: selection, title: title))
        } else {
            undoSteps = []
        }
        redoSteps = []
        pending = []
        file = new
        page = WordPage(new)
        selection = nil
        revision += 1
        content = nil
        refreshFormat()
        if keepsUndo { onChange?(title, false) }
        onUpdate?(["html": page.html()])
    }

    // MARK: - 网页发来的

    /// 网页视图里发生的事。返回要它做的：换掉哪几块、光标放哪。
    public func handle(_ message: [String: Any]) -> [String: Any] {
        guard let type = message["type"] as? String else { return [:] }
        switch type {
        case "select":
            selection = Self.selection(message)
            pending = []
            refreshFormat()
            return [:]
        case "composing":
            isComposing = message["on"] as? Bool == true
            return [:]
        case "text": return typed(message)
        case "undo": undo(); return [:]
        case "redo": redo(); return [:]
        case "refresh": return self.message(redrawn, selected: selection)
        case "open":
            if let link = message["link"] as? String { onOpenLink?(link) }
            return [:]
        case "tidy":
            // 光标离开一段：系统在里面打过字，换成标准的画法。
            guard let id = message["paragraph"] as? Int, let place = file.place(of: id) else { return [:] }
            let root = place.path.first { $0.local == "body" } ?? place.path[0]
            guard root.id == place.parent.id else { return [:] }
            return ["tidy": id, "tidyHTML": page.block(place.element, part: place.part), "tidyText": file.text(of: id) ?? ""]
        default: break
        }
        guard let selection = Self.selection(message) ?? self.selection else { return [:] }
        self.selection = selection
        do {
            let result = try input(type, message, selection)
            problem = nil
            return result
        } catch {
            problem = error.localizedDescription
            // 网页那边什么都没做成，也把光标放回去。
            return self.message(WordPageUpdate(), selected: selection)
        }
    }

    private func input(_ type: String, _ message: [String: Any], _ selection: WordSelection) throws -> [String: Any] {
        let data = message["data"] as? String ?? ""
        func collapsed(_ point: WordPoint) -> WordSelection { WordSelection(at: point) }
        switch type {
        case "insert":
            let changes = pending
            let end = selection.isCollapsed ? selection.start : nil
            guard canEdit else { throw WordEditError.locked(file.lock ?? .unsupported) }
            var next = file
            let caret = try next.replaceText(in: selection, with: data, changes: changes)
            let typing = end.map { (paragraph: $0.paragraph, from: $0.offset, next: caret.offset) }
            return commit(next, selected: collapsed(caret), title: String(localized: "Typing"), typing: typing)
        case "break": return try perform(String(localized: "Typing")) { collapsed(try $0.insertBreak(in: selection)) }
        case "delete": return try perform(String(localized: "Delete")) { collapsed(try $0.delete(selection)) }
        case "backward": return try perform(String(localized: "Delete")) { collapsed(try $0.deleteBackward(at: selection.start.paragraph)) }
        case "forward": return try perform(String(localized: "Delete")) { collapsed(try $0.deleteForward(at: selection.start.paragraph)) }
        case "tab":
            let isBack = message["back"] as? Bool == true
            if file.isInTable(selection.start.paragraph) { return try moveCell(from: selection.start.paragraph, back: isBack) }
            if file.listKind(file.place(of: selection.start.paragraph)?.element.child("pPr")) != nil || !selection.isCollapsed || isBack {
                return try perform(String(localized: "Indent")) { try $0.indent(selection, by: isBack ? -1 : 1); return selection }
            }
            return try perform(String(localized: "Typing")) { collapsed(try $0.replaceText(in: selection, with: "\t")) }
        case "paste":
            let blocks = try Self.blocks(message["blocks"])
            guard !blocks.isEmpty || data.utf8.lazy.filter({ $0 == 10 }).count < Self.pasteLimit else { throw WordEditError.tooMuch }
            return try perform(String(localized: "Paste")) { file in
                if !blocks.isEmpty { return collapsed(try file.insert(blocks, in: selection)) }
                return collapsed(try file.insert(lines: data, in: selection))
            }
        case "image":
            guard let bytes = Data(base64Encoded: data) else { throw WordEditError.unsupportedImage }
            return try perform(String(localized: "Insert Picture")) { collapsed(try $0.insertImage(bytes, description: "", in: selection)) }
        case "format":
            guard let change = Self.change(data, format: format) else { return [:] }
            return try apply(change)
        default: return [:]
        }
    }

    /// 系统已经把字写进网页了：算出这一段里换了哪几个字，改到文档上。
    private func typed(_ message: [String: Any]) -> [String: Any] {
        guard let id = message["paragraph"] as? Int, let before = message["before"] as? String, let after = message["after"] as? String,
              let offset = message["offset"] as? Int else { return [:] }
        isComposing = false
        guard canEdit, let current = file.text(of: id), Self.shown(current) == before else {
            // 网页上的这一段不是现在的内容（同一刻 AI 改了它）：以文档为准，重画。
            return redraw(id)
        }
        let old = Array(before.utf16), new = Array(after.utf16)
        // 光标后面的没动过，先对上它，再对开头：「aa」里再打一个 a，认成在光标这里打的，不是最前面。
        let limit = min(old.count, new.count)
        var suffix = 0
        while suffix < min(limit, max(0, new.count - offset)), old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        var prefix = 0
        while prefix < limit - suffix, old[prefix] == new[prefix] { prefix += 1 }
        // 不切开一个字的两半。
        if prefix > 0, UTF16.isTrailSurrogate(prefix < new.count ? new[prefix] : 0) || UTF16.isTrailSurrogate(prefix < old.count ? old[prefix] : 0) { prefix -= 1 }
        if suffix > 0, UTF16.isTrailSurrogate(new[new.count - suffix]) || UTF16.isTrailSurrogate(old[old.count - suffix]) { suffix -= 1 }
        let removed = prefix..<(old.count - suffix)
        let inserted = String(decoding: new[prefix..<(new.count - suffix)], as: UTF16.self)
        guard !removed.isEmpty || !inserted.isEmpty else { return [:] }
        var next = file
        do {
            let range = WordSelection(start: WordPoint(paragraph: id, offset: removed.lowerBound), end: WordPoint(paragraph: id, offset: removed.upperBound))
            if inserted.isEmpty { try next.delete(range) } else { try next.replaceText(in: range, with: inserted, changes: removed.isEmpty ? pending : []) }
        } catch {
            problem = error.localizedDescription
            return redraw(id)
        }
        problem = nil
        let caret = WordSelection(at: WordPoint(paragraph: id, offset: offset))
        // 连着退格是往前删，连着按向前删除是停在原地删，都接得上刚才打字的位置。
        let isForward = undoSteps.last?.typing.map { $0.paragraph == id && $0.next == removed.lowerBound } ?? false
        let from = inserted.isEmpty && !isForward ? removed.upperBound : removed.lowerBound
        let to = inserted.isEmpty ? removed.lowerBound : removed.lowerBound + inserted.utf16.count
        var reply = commit(next, selected: caret, title: String(localized: "Typing"), typing: (id, from, to))
        // 网页上已经是这个样子，不用重画，除非字落进了别的格式里。
        let spans = (message["spans"] as? [Int])?.filter { $0 > 0 }
        if page.spanLengths(of: id) == spans, Self.shown(file.text(of: id) ?? "") == after {
            reply["patches"] = [] as [Any]
            reply["start"] = nil
            reply["end"] = nil
        }
        return reply
    }

    /// 正文里真有的 U+FEFF 在网页上换成了 U+2060（WordPage.escaped）。
    private static func shown(_ text: String) -> String { text.replacingOccurrences(of: "\u{FEFF}", with: "\u{2060}") }

    private var redrawn: WordPageUpdate {
        var update = WordPageUpdate()
        update.redrawsAll = true
        return update
    }

    private func redraw(_ paragraph: Int) -> [String: Any] {
        guard let place = file.place(of: paragraph) else { return ["html": page.html()] }
        // 段落在表格里时，页面上整张表是一块。
        let shown = place.path.first { $0.isTable } ?? place.element
        guard let index = place.path.firstIndex(where: { $0 === shown }), index > 0 else { return [:] }
        var container = place.path[index - 1]
        for element in place.path[..<index].reversed() where ["body", "hdr", "ftr", "footnote", "endnote", "tc"].contains(element.local) { container = element; break }
        let blocks = WordPage.shownBlocks(in: container)
        let position = blocks.firstIndex { $0.id == shown.id } ?? 0
        var update = WordPageUpdate()
        update.patches = [.init(container: container.id, after: position > 0 ? blocks[position - 1].id : nil, remove: [shown.id], html: page.block(shown, part: place.part))]
        return message(update, selected: selection)
    }

    private func moveCell(from paragraph: Int, back: Bool) throws -> [String: Any] {
        guard let place = file.place(of: paragraph), let table = place.path.lastIndex(where: \.isTable) else { return [:] }
        let cells = WordPage.tableCells(of: place.path[table])
        guard let index = cells.firstIndex(where: { cell in place.path.contains { $0 === cell } }) else { return [:] }
        let next = index + (back ? -1 : 1)
        if next == cells.count {
            return try perform(String(localized: "Add Row")) { try $0.changeTable(at: paragraph, .addRow(above: false)).map(WordSelection.init(at:)) }
        }
        guard cells.indices.contains(next), let target = WordFile.paragraphs(in: cells[next]).first else { return [:] }
        let selected = WordSelection(start: WordPoint(paragraph: target.id, offset: 0), end: WordPoint(paragraph: target.id, offset: file.text(of: target.id)?.utf16.count ?? 0))
        selection = selected
        refreshFormat()
        return message(WordPageUpdate(), selected: selected)
    }

    // MARK: - 工具栏

    /// 选中的字换格式；只有光标时记下来，给接着打的字用。
    @discardableResult
    public func apply(_ change: WordTextChange) throws -> [String: Any] {
        guard let selection else { return [:] }
        guard selection.isCollapsed else { return try perform(String(localized: "Format")) { try $0.format(selection, change); return selection } }
        let kept = pending + [change]
        refreshFormat(pending: kept)
        pending = kept
        return ["pending": true]
    }

    public func toggle(_ change: WordTextChange) {
        do { onUpdate?(try apply(change)) } catch { problem = error.localizedDescription }
    }

    public func edit(_ title: String, _ body: (inout WordFile, WordSelection) throws -> WordSelection?) {
        guard let selection else { return }
        change(title) { try body(&$0, selection) }
    }

    public func select(_ new: WordSelection?) {
        selection = new
        pending = []
        refreshFormat()
    }

    private func refreshFormat() { refreshFormat(pending: pending) }

    private func refreshFormat(pending: [WordTextChange]) {
        let new = selection.flatMap { file.formatState($0, pending: pending) } ?? WordFormatState()
        if new != format { format = new }
    }

    // MARK: - 换算

    private func message(_ update: WordPageUpdate, selected: WordSelection?) -> [String: Any] {
        var result: [String: Any] = [:]
        if update.redrawsAll {
            result["html"] = page.html()
        } else {
            result["patches"] = update.patches.map { patch in
                ["container": patch.container, "after": patch.after as Any? ?? NSNull(), "remove": patch.remove, "html": patch.html] as [String: Any]
            }
            result["markers"] = Dictionary(uniqueKeysWithValues: update.markers.map { (String($0.key), $0.value) })
        }
        if let selected {
            result["start"] = [selected.start.paragraph, selected.start.offset]
            result["end"] = [selected.end.paragraph, selected.end.offset]
        }
        return result
    }

    private static func selection(_ message: [String: Any]) -> WordSelection? {
        func point(_ name: String) -> WordPoint? {
            guard let pair = message[name] as? [Int], pair.count == 2 else { return nil }
            return WordPoint(paragraph: pair[0], offset: max(0, pair[1]))
        }
        guard let start = point("start"), let end = point("end") else { return nil }
        return WordSelection(start: start, end: end)
    }

    private static func change(_ name: String, format: WordFormatState) -> WordTextChange? {
        switch name {
        case "bold": .bold(!format.bold)
        case "italic": .italic(!format.italic)
        case "underline": .underline(!format.underline)
        case "strike": .strike(!format.strike)
        default: nil
        }
    }

    /// 一次最多贴多少段（表格每一格算一段）。再多画面会卡很久；截掉一截又等于悄悄丢东西，所以超了就整个不贴，选中的也不动。
    private static let pasteLimit = 20_000

    /// 粘贴来的网页内容，由网页那边拆成一块一块。
    private static func blocks(_ value: Any?) throws -> [WordNewBlock] {
        let list = value as? [[String: Any]] ?? []
        var count = 0
        for block in list {
            let rows = block["rows"] as? [[Any]] ?? []
            // Word 的表格最多 63 列。
            guard rows.allSatisfy({ $0.count <= 63 }) else { throw WordEditError.tooMuch }
            count += max(1, rows.reduce(0) { $0 + $1.count })
        }
        guard count <= pasteLimit else { throw WordEditError.tooMuch }
        func runs(_ value: Any?) -> [WordNewRun] {
            (value as? [[String: Any]] ?? []).compactMap { run in
                guard let text = run["t"] as? String, !text.isEmpty else { return nil }
                func on(_ key: String) -> Bool { run[key] as? Bool == true }
                return WordNewRun(text, bold: on("b"), italic: on("i"), underline: on("u"), strike: on("s"), link: run["a"] as? String)
            }
        }
        return list.compactMap { block in
            let level = block["level"] as? Int ?? 0
            switch block["kind"] as? String {
            case "body": return .paragraph(.body, runs(block["runs"]))
            case "heading": return .paragraph(.heading(max(1, min(6, level))), runs(block["runs"]))
            case "bullet": return .paragraph(.bullet(level), runs(block["runs"]))
            case "numbered": return .paragraph(.numbered(level), runs(block["runs"]))
            case "table":
                let rows = (block["rows"] as? [[Any]] ?? []).map { $0.map(runs) }
                return rows.isEmpty ? nil : .table(rows, hasHeader: false)
            default: return nil
            }
        }
    }
}

extension WordFile {
    /// 选中的字、光标所在的段落是什么样。一部分粗一部分不粗的，算不粗。
    func formatState(_ selection: WordSelection, pending: [WordTextChange]) -> WordFormatState? {
        guard let spans = try? spans(of: selection), let first = spans.first, let names = names(in: first.part) else { return nil }
        var state = WordFormatState()
        let properties = first.paragraph.child("pPr")
        let style = properties?.child("pStyle")?["val"] ?? styleSheet.defaultParagraph ?? ""
        state.style = style
        state.styleName = styleSheet.styles[style]?.name ?? ""
        state.heading = styleSheet.headingLevel(properties)
        state.align = Self.plainAlignment(styleSheet.look(paragraph: properties, level: listIndent).align)
        state.list = listKind(properties)
        state.isInTable = isInTable(first.paragraph.id)
        state.hasSelection = !selection.isCollapsed
        var looks: [WordTextLook] = []
        for span in spans.prefix(200) {
            let content = WordParagraph(span.paragraph, names: names)
            let base = styleSheet.base(paragraphStyle: span.paragraph.child("pPr")?.child("pStyle")?["val"])
            if selection.isCollapsed {
                var own = content.look(at: span.range.lowerBound)
                if !pending.isEmpty, let place = place(of: span.paragraph.id) { own = look(pending, in: place)?(own) }
                looks.append(styleSheet.look(base, run: own))
            } else {
                looks += content.looks(in: span.range).map { styleSheet.look(base, run: $0) }
            }
        }
        guard let one = looks.first else { return state }
        state.bold = looks.allSatisfy(\.bold)
        state.italic = looks.allSatisfy(\.italic)
        state.underline = looks.allSatisfy { $0.underline != nil }
        state.strike = looks.allSatisfy(\.strike)
        state.size = looks.allSatisfy { $0.size == one.size } ? one.size : nil
        state.color = looks.allSatisfy { $0.color == one.color } ? one.color : nil
        state.font = one.eastAsian != nil && first.paragraph.child("r") != nil ? one.latin ?? one.eastAsian : one.latin
        if let start = spans.first {
            let content = WordParagraph(start.paragraph, names: names)
            state.link = content.link(at: start.range.lowerBound).flatMap { link in
                link.attribute("id", .relationships).flatMap { id in relationships(of: start.part).first { $0.id == id }?.target }
            }
        }
        return state
    }

    /// 段落样式里给用户挑的几种：正文、标题、各级标题、引用。只列文档里有的，标题样式没有也能加。
    public var styleChoices: [(id: String, name: String)] {
        var result: [(String, String)] = []
        if let normal = styleSheet.defaultParagraph.flatMap({ styleSheet.styles[$0] }) { result.append((normal.id, normal.name)) }
        for name in ["Title", "Subtitle", "heading 1", "heading 2", "heading 3", "heading 4", "Quote", "Intense Quote", "caption"] {
            if let style = styleSheet.style(named: name) { result.append((style.id, style.name)) }
        }
        return result
    }
}

extension WordParagraph {
    /// 光标所在（或者选区开头）的链接。
    func link(at offset: Int) -> MarkupElement? {
        var start = 0
        for item in items {
            let end = start + item.length
            if item.length > 0, offset >= start, offset < end {
                return item.chain.first { $0.namespace == .word && $0.local == "hyperlink" }
            }
            start = end
        }
        return nil
    }
}
