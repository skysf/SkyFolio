import Foundation
import Observation
import SkyDocs

/// 正在编辑的一份文件（Word、PPT）：现在的内容、选区、撤销。三端共用；画面在网页视图里，改动都由这里做，网页只负责显示和输入。
///
/// 打字例外：字由系统直接写进网页（输入法、听写、自动更正都靠它），写完把整段文字告诉这里，这里算出差在哪、改到文档上。
@MainActor
@Observable
public final class EditSession<File: EditableFile> {
    private struct Step {
        let file: File
        let selection: RichSelection?
        let title: String
        /// 连着打的字并成一步：同一段、接着上次的位置、隔得不久。
        var typing: (paragraph: Int, next: Int, at: ContinuousClock.Instant)?
    }

    public private(set) var file: File
    public private(set) var selection: RichSelection?
    /// 选中的是一整个东西（PPT 里的形状、图片），不是字。
    public private(set) var object: Int?
    /// 用户在哪一页（PPT）。
    public private(set) var section: Int?
    public private(set) var format = RichFormat()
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
    @ObservationIgnored public let names = BlockNames()
    @ObservationIgnored public private(set) var page: File.Page
    private var undoSteps: [Step] = []
    private var redoSteps: [Step] = []
    /// 没选字就按了粗体：下一个打的字带上。
    @ObservationIgnored private var pending: [RichChange] = []
    @ObservationIgnored private var content: (revision: Int, model: DocumentModel)?

    public init(_ file: File) {
        self.file = file
        page = File.Page(file)
        _ = try? model()
    }

    public var canEdit: Bool { file.lockMessage == nil && !isLocked }
    private var locked: EditError { .locked(file.lockMessage ?? EditError.unsupportedPlace.localizedDescription) }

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
    public func perform(_ title: String, _ edit: (inout File) throws -> RichSelection?) throws -> [String: Any] {
        guard canEdit else { throw locked }
        var next = file
        let selected = try edit(&next)
        return commit(next, selected: selected, title: title, typing: nil)
    }

    private func commit(_ next: File, _ outcome: EditOutcome) -> [String: Any] {
        // 没说光标去哪的（复制一页、隐藏一页），字还在就留在原处。
        let kept = outcome.object == nil ? selection.flatMap { next.text(of: $0.start.paragraph) != nil && next.text(of: $0.end.paragraph) != nil ? $0 : nil } : nil
        var update = commit(next, selected: outcome.selection ?? kept, title: outcome.title, typing: nil)
        if let object = outcome.object {
            self.object = object
            update["object"] = object
        }
        return update
    }

    /// 改整个形状、整页的（工具栏）：做完选中谁、光标放哪由它说。
    public func act(_ edit: (inout File) throws -> EditOutcome?) {
        do {
            guard canEdit else { throw locked }
            var next = file
            guard let outcome = try edit(&next) else { return }
            problem = nil
            onUpdate?(commit(next, outcome))
        } catch { problem = error.localizedDescription }
    }

    /// 同上，再把更新送到网页。
    public func change(_ title: String, _ edit: (inout File) throws -> RichSelection?) {
        do {
            let update = try perform(title, edit)
            problem = nil
            onUpdate?(update)
        } catch { problem = error.localizedDescription }
    }

    private func commit(_ next: File, selected: RichSelection?, title: String, typing: (paragraph: Int, from: Int, next: Int)?) -> [String: Any] {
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

    private func show(_ next: File, selected: RichSelection?, title: String, isTyping: Bool) -> [String: Any] {
        let before = page
        file = next
        if let object, next.trail(to: object).isEmpty { self.object = nil }
        page = File.Page(next)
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
    public func replace(with new: File, title: String, keepsUndo: Bool) {
        if keepsUndo {
            undoSteps.append(Step(file: file, selection: selection, title: title))
        } else {
            undoSteps = []
        }
        redoSteps = []
        pending = []
        file = new
        page = File.Page(new)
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
            object = message["object"] as? Int
            section = message["section"] as? Int ?? section
            pending = []
            refreshFormat()
            return [:]
        case "composing":
            isComposing = message["on"] as? Bool == true
            return [:]
        case "text": return typed(message)
        case "undo": undo(); return [:]
        case "redo": redo(); return [:]
        case "refresh": return self.message(PageUpdate.everything, selected: selection)
        case "open":
            if let link = message["link"] as? String { onOpenLink?(link) }
            return [:]
        case "tidy":
            // 光标离开一段：系统在里面打过字，换成标准的画法。
            guard let id = message["paragraph"] as? Int, let html = page.tidied(id) else { return [:] }
            return ["tidy": id, "tidyHTML": html, "tidyText": file.text(of: id) ?? ""]
        case "act":
            // 只有这种文件才有的事，和选中的字无关。
            do {
                guard canEdit else { throw locked }
                var next = file
                guard let outcome = try next.act(message) else { return [:] }
                problem = nil
                return commit(next, outcome)
            } catch {
                problem = error.localizedDescription
                return self.message(PageUpdate.everything, selected: nil)
            }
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
            return self.message(PageUpdate(), selected: selection)
        }
    }

    private func input(_ type: String, _ message: [String: Any], _ selection: RichSelection) throws -> [String: Any] {
        let data = message["data"] as? String ?? ""
        func collapsed(_ point: RichPoint) -> RichSelection { RichSelection(at: point) }
        switch type {
        case "insert":
            let changes = pending
            let end = selection.isCollapsed ? selection.start : nil
            guard canEdit else { throw locked }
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
            if file.format(at: selection, pending: [])?.list != nil || !selection.isCollapsed || isBack {
                return try perform(String(localized: "Indent")) { try $0.indent(selection, by: isBack ? -1 : 1); return selection }
            }
            return try perform(String(localized: "Typing")) { collapsed(try $0.replaceText(in: selection, with: "\t", changes: [])) }
        case "paste":
            let blocks = try Self.blocks(message["blocks"])
            guard !blocks.isEmpty || data.utf8.lazy.filter({ $0 == 10 }).count < Self.pasteLimit else { throw EditError.tooMuch }
            return try perform(String(localized: "Paste")) { file in
                if !blocks.isEmpty { return collapsed(try file.insert(blocks, in: selection)) }
                return collapsed(try file.insert(lines: data, in: selection))
            }
        case "image":
            guard let bytes = Data(base64Encoded: data) else { throw EditError.unsupportedImage }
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
            let range = RichSelection(start: RichPoint(paragraph: id, offset: removed.lowerBound), end: RichPoint(paragraph: id, offset: removed.upperBound))
            if inserted.isEmpty { _ = try next.delete(range) } else { _ = try next.replaceText(in: range, with: inserted, changes: removed.isEmpty ? pending : []) }
        } catch {
            problem = error.localizedDescription
            return redraw(id)
        }
        problem = nil
        let caret = RichSelection(at: RichPoint(paragraph: id, offset: offset))
        // 连着退格是往前删，连着按向前删除是停在原地删，都接得上刚才打字的位置。
        let isForward = undoSteps.last?.typing.map { $0.paragraph == id && $0.next == removed.lowerBound } ?? false
        let from = inserted.isEmpty && !isForward ? removed.upperBound : removed.lowerBound
        let to = inserted.isEmpty ? removed.lowerBound : removed.lowerBound + inserted.utf16.count
        var reply = commit(next, selected: caret, title: String(localized: "Typing"), typing: (id, from, to))
        // 网页上已经是这个样子，不用重画，除非字落进了别的格式里。
        let spans = (message["spans"] as? [Int])?.filter { $0 > 0 }
        if page.spanLengths(of: id) == spans, Self.shown(file.text(of: id) ?? "") == after {
            reply["patches"] = [] as [Any]
            // PPT 的空段落不显示符号，打出第一个字才有。
            var markers = reply["markers"] as? [String: String] ?? [:]
            markers[String(id)] = page.marker(of: id) ?? ""
            reply["markers"] = markers
            reply["start"] = nil
            reply["end"] = nil
        }
        return reply
    }

    /// 正文里真有的 U+FEFF 在网页上换成了 U+2060（PageText.escaped）。
    private static func shown(_ text: String) -> String { text.replacingOccurrences(of: "\u{FEFF}", with: "\u{2060}") }

    private func redraw(_ paragraph: Int) -> [String: Any] { message(page.redraw(paragraph), selected: selection) }

    private func moveCell(from paragraph: Int, back: Bool) throws -> [String: Any] {
        guard let (cells, index) = file.cells(around: paragraph) else { return [:] }
        let next = index + (back ? -1 : 1)
        if next == cells.count {
            return try perform(String(localized: "Add Row")) { try $0.changeTable(at: paragraph, .addRow(above: false)).map(RichSelection.init(at:)) }
        }
        guard cells.indices.contains(next) else { return [:] }
        let selected = file.whole(cells[next])
        selection = selected
        refreshFormat()
        return message(PageUpdate(), selected: selected)
    }

    // MARK: - 工具栏

    /// 选中的字换格式；只有光标时记下来，给接着打的字用。
    @discardableResult
    public func apply(_ change: RichChange) throws -> [String: Any] {
        guard let selection, selection.isCollapsed else {
            let targets = targets
            guard !targets.isEmpty else { return [:] }
            return try perform(String(localized: "Format")) { file in
                for target in targets { try file.format(target, change) }
                return selection
            }
        }
        let kept = pending + [change]
        refreshFormat(pending: kept)
        pending = kept
        return ["pending": true]
    }

    public func toggle(_ change: RichChange) {
        do { onUpdate?(try apply(change)) } catch { problem = error.localizedDescription }
    }

    /// 工具栏要改的范围：选中的字；选中的是一整个形状，就是它里面所有的字。
    private var targets: [RichSelection] { selection.map { [$0] } ?? object.map(file.wholeParagraphs) ?? [] }

    public func edit(_ title: String, _ body: (inout File, RichSelection) throws -> RichSelection?) {
        let targets = targets, isObject = selection == nil
        guard !targets.isEmpty else { return }
        change(title) { file in
            var result: RichSelection?
            for target in targets { result = try body(&file, target) }
            return isObject ? nil : result
        }
    }

    /// 加减行列。只在光标所在的那一格做一次。
    public func changeTable(_ change: RichTableChange, title: String) {
        guard let selection else { return }
        self.change(title) { try $0.changeTable(at: selection.start.paragraph, change).map(RichSelection.init(at:)) }
    }

    /// 选中一个形状，页面上也跟着。
    public func pick(_ element: Int?) {
        object = element
        if element != nil { selection = nil }
        refreshFormat()
        onUpdate?(["object": element as Any? ?? NSNull()])
    }

    public func select(_ new: RichSelection?) {
        selection = new
        pending = []
        refreshFormat()
    }

    private func refreshFormat() { refreshFormat(pending: pending) }

    private func refreshFormat(pending: [RichChange]) {
        var new = targets.first.flatMap { file.format(at: $0, pending: pending) } ?? RichFormat()
        // 加减行列要知道是哪一格：选中的是整张表时没有。
        if selection == nil { new.isInTable = false }
        if new != format { format = new }
    }

    // MARK: - 换算

    private func message(_ update: PageUpdate, selected: RichSelection?) -> [String: Any] {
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

    private static func selection(_ message: [String: Any]) -> RichSelection? {
        func point(_ name: String) -> RichPoint? {
            guard let pair = message[name] as? [Int], pair.count == 2 else { return nil }
            return RichPoint(paragraph: pair[0], offset: max(0, pair[1]))
        }
        guard let start = point("start"), let end = point("end") else { return nil }
        return RichSelection(start: start, end: end)
    }

    private static func change(_ name: String, format: RichFormat) -> RichChange? {
        switch name {
        case "bold": .bold(!format.bold)
        case "italic": .italic(!format.italic)
        case "underline": .underline(!format.underline)
        case "strike": .strike(!format.strike)
        default: nil
        }
    }

    /// 一次最多贴多少段（表格每一格算一段）。再多画面会卡很久；截掉一截又等于悄悄丢东西，所以超了就整个不贴，选中的也不动。
    private static var pasteLimit: Int { 20_000 }

    /// 粘贴来的网页内容，由网页那边拆成一块一块。
    private static func blocks(_ value: Any?) throws -> [RichBlock] {
        let list = value as? [[String: Any]] ?? []
        var count = 0
        for block in list {
            let rows = block["rows"] as? [[Any]] ?? []
            // Word 的表格最多 63 列。
            guard rows.allSatisfy({ $0.count <= 63 }) else { throw EditError.tooMuch }
            count += max(1, rows.reduce(0) { $0 + $1.count })
        }
        guard count <= pasteLimit else { throw EditError.tooMuch }
        func runs(_ value: Any?) -> [RichRun] {
            (value as? [[String: Any]] ?? []).compactMap { run in
                guard let text = run["t"] as? String, !text.isEmpty else { return nil }
                func on(_ key: String) -> Bool { run[key] as? Bool == true }
                return RichRun(text, bold: on("b"), italic: on("i"), underline: on("u"), strike: on("s"), link: run["a"] as? String)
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

// MARK: - AI 用的编号

extension EditSession {
    /// 这个元素画在页面上的哪一块里（最外面的段落或表格）。
    public func shownBlock(of element: Int) -> Int? { page.shownBlock(of: element) }

    /// AI 那边叫它什么（b12、t1）。
    public func blockName(_ element: Int) -> String? { file.trail(to: element).reversed().lazy.compactMap { self.names.name(of: $0) }.first }

    /// 从这一段到那一段，经过了哪几块。
    public func blockNames(from start: Int, to end: Int) -> [String] {
        guard let first = blockName(start), let last = blockName(end), let model = try? model(),
              let from = model.index(of: first), let to = model.index(of: last) else { return [] }
        return model.blocks[min(from, to)...max(from, to)].map(\.id)
    }

    /// AI 说的编号在页面上是哪一块；图片在它所在的那一段。
    public func shownBlock(named name: String) -> Int? { names.element(named: name).flatMap { page.shownBlock(of: $0) } }

    /// 几块里最前面的一块。
    public func first(of blocks: Set<Int>) -> Int? {
        let named = blocks.compactMap { block in blockName(block).map { (block, $0) } }
        guard let model = try? model() else { return blocks.min() }
        return named.min { (model.index(of: $0.1) ?? .max) < (model.index(of: $1.1) ?? .max) }?.0 ?? blocks.min()
    }
}
