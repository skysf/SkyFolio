import Combine
import Foundation
import Observation
import PDFKit
import SkyPDF

public enum PDFEditError: Error, LocalizedError, Equatable {
    case unreadableImage, imageTooLarge

    public var errorDescription: String? {
        switch self {
        case .unreadableImage: String(localized: "SkyFolio couldn’t read this image.")
        case .imageTooLarge: String(localized: "This image is too large. Choose one under 64 MB.")
        }
    }
}

/// 一份打开的 PDF 的编辑状态，三端共用。只管内存里的标注、选中项和撤销；
/// 读写文件、草稿、选图片和导出面板由各端的宿主负责。
///
/// 可以同时给几个 PDFEditorView 用（iPad 上同一份 PDF 开在两个窗口）：内容、选中项、撤销、正在输入的字是同一份，
/// 一边改了另一边马上看到；滚动、缩放、当前页各看各的（PDFCanvasModel）。
///
/// 正在输入的文字先放在 `editing` 里，`finishEditing()` 才落进 `markups`、算一步撤销。
/// 宿主在关闭、退出、进后台和导出之前都要调它，不然最后打的那几个字不在草稿里。
/// 存草稿一律用 `draftMarkups`，不用 `markups`：打到一半的字、没确认过的原来位置都在那里面。
@MainActor
@Observable
public final class PDFEditSession {
    public struct TextEditing: Equatable, Sendable {
        public let id: UUID
        public fileprivate(set) var string: String

        var isBlank: Bool { string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public static let imageByteLimit = 64 * 1024 * 1024

    public let document: PDFDocument
    /// 每页转正以后的大小（点）。打开时算一次：主线程此后不再碰 `document`，它只归后台的渲染用。
    public let pageSizes: [CGSize]
    public private(set) var markups: [PDFMarkup]
    public var selection: UUID? {
        didSet { if let editing, editing.id != selection { finishEditing() } }
    }
    /// 当前页，从 0 开始。新加的内容放在这一页。开着几个视图时，是最近用过的那个正在看的页。
    /// 视图滚动时跟着变；从外面改它，最近用过的那个视图就跳过去，别的视图不动。
    public var page = 0 {
        didSet { if let canvas, canvas.page != currentPage { canvas.show(page: currentPage) } }
    }
    @ObservationIgnored public let undoManager: UndoManager?
    /// 草稿该存了，参数就是 `draftMarkups`。每次改动（包括撤销、重做）之后调；拖动过程中不调，松手才算一次改动。
    /// 打字途中最多隔两秒也调一次：崩溃、断电时不丢刚打的字。这时 `markups` 还没变，也没有撤销步骤。
    @ObservationIgnored public var didChange: (([PDFMarkup]) -> Void)?
    /// 文字输入开始和结束时调用。宿主有事要等输入完再做（比如换成外面改过的新文件）时用。
    @ObservationIgnored public var editingChanged: ((Bool) -> Void)?

    public private(set) var editing: TextEditing?
    /// 在哪个视图里打字。输入框只出现在那一个里，两个窗口不会抢键盘。
    private var typingCanvas: ObjectIdentifier?
    public var isEditingText: Bool { editing != nil }
    /// UndoManager 不可观察，按钮的可用状态从这两个值取。
    public private(set) var canUndo = false
    public private(set) var canRedo = false
    /// 为真时什么都改不了（比如文件正在被移到废纸篓）。
    public var isLocked = false
    /// 正在拖动或缩放的那一项现在的样子。松手才写进 `markups`；手势被系统打断就丢掉，回到原位。
    public internal(set) var preview: PDFMarkup?
    /// 正在显示这份 PDF 的视图，最近用过的排在最后。
    @ObservationIgnored private var canvases: [WeakCanvas] = []
    /// 最近用过的那个视图的滚动和缩放。没有显示时是 nil。
    public var canvas: PDFCanvasModel? { canvases.last { $0.model != nil }?.model }
    @ObservationIgnored let renderer: PDFPageRenderer
    @ObservationIgnored let images = PDFImageCache()
    @ObservationIgnored private var undoEvents: AnyCancellable?
    @ObservationIgnored private var lastColorChange: (id: UUID, date: ContinuousClock.Instant)?
    /// 打字途中等着存的那一次草稿。
    @ObservationIgnored private var typingDraft: Task<Void, Never>?
    /// 草稿里已经有打到一半的字：打完又改回原样，也得再存一次。
    @ObservationIgnored private var draftHasTyping = false
    /// 原来的位置在现在这份 PDF 上放不下、只好挪过的标注，用户还没确认。
    @ObservationIgnored private var displaced: [UUID: Displacement] = [:]

    private struct Displacement {
        let page: Int, origin: CGPoint
        let shownPage: Int, shownOrigin: CGPoint
    }

    /// 小文件用这个最省事。大文件、交叉引用表坏掉要重建的文件会卡住主线程：先 `await PDFEditSession.open(_:)`，
    /// 再用 `init(document:)`。
    public convenience init(bytes: Data, markups: [PDFMarkup] = [], undoManager: UndoManager?) throws {
        self.init(document: try PDFSource.open(bytes), markups: markups, undoManager: undoManager)
    }

    /// 交进来的 document 从此归这个会话，别再在别的线程上用它。
    public init(document: PDFDocument, markups: [PDFMarkup] = [], undoManager: UndoManager?) {
        self.document = document
        let sizes = (0..<document.pageCount).map { document.page(at: $0).map { PDFPageGeometry($0).size } ?? CGSize(width: 612, height: 792) }
        pageSizes = sizes
        // 原文件后来变短、换了纸张：标注照旧留着，落在看得见的地方，由宿主提示用户核对位置。
        // 原来的页码和位置另外记着，确认之前草稿里仍是它们：原文件换回来时，标注能回到原处。
        var displaced: [UUID: Displacement] = [:]
        self.markups = markups.map { original in
            var markup = original
            markup.page = min(max(0, markup.page), sizes.count - 1)
            markup = PDFMarkupGeometry.clamped(markup, in: sizes[markup.page])
            if markup.page != original.page || markup.frame.origin != original.frame.origin {
                displaced[markup.id] = Displacement(page: original.page, origin: original.frame.origin,
                                                    shownPage: markup.page, shownOrigin: markup.frame.origin)
            }
            return markup
        }
        self.displaced = displaced
        self.undoManager = undoManager
        renderer = PDFPageRenderer(source: .init(document: document), pageSizes: sizes)
        observeUndo()
    }

    /// 在后台解析。顺手把每页的大小读一遍：几百页的文件第一次取页面也要时间，PDFKit 会记住结果。
    public nonisolated static func open(_ bytes: Data) async throws -> sending PDFDocument {
        try prepare(bytes)
    }

    /// 已经在后台线程上的宿主用这个同步的。
    public nonisolated static func prepare(_ bytes: Data) throws -> sending PDFDocument {
        let document = try PDFSource.open(bytes)
        for index in 0..<document.pageCount { _ = document.page(at: index).map { PDFPageGeometry($0).size } }
        return document
    }

    public var selectedMarkup: PDFMarkup? { markups.first { $0.id == selection } }

    /// 屏幕上该画成什么样：拖到一半的位置、正在输入的字都算上。
    public func displayed(_ markup: PDFMarkup) -> PDFMarkup {
        if let preview, preview.id == markup.id { return preview }
        guard let editing, editing.id == markup.id, case .text(var text) = markup.content else { return markup }
        text.string = editing.string
        var live = markup
        live.content = .text(text)
        return PDFMarkupGeometry.clamped(PDFMarkupGeometry.fitted(live), in: pageSizes[markup.page])
    }

    /// 该进草稿的标注。平常就是 `markups`，有两处不同：正在输入的字已经算上；原文件变了、用户还没确认位置时，
    /// 被挪过的标注仍记原来的页码和位置。用户自己又动过的，以用户放的地方为准。
    public var draftMarkups: [PDFMarkup] {
        markups.map { markup in
            var saved = markup
            // 全删光了还没打完的，先留着原来的字，不在草稿里提前删掉这个框。
            if let editing, editing.id == markup.id, !editing.isBlank { saved = displayed(markup) }
            if let moved = displaced[markup.id], saved.page == moved.shownPage, saved.frame.origin == moved.shownOrigin {
                saved.page = moved.page
                saved.frame.origin = moved.origin
            }
            return saved
        }
    }

    /// 用户核对过了：现在显示的位置就是对的，原来的页码和位置不用再留。宿主接着用 `draftMarkups` 和新的原文件存一次草稿。
    public func confirmPositions() { displaced = [:] }

    /// 等看得见的页面都画清晰。离屏截图用，平常不用等。
    public func waitUntilDrawn() async {
        for canvas in canvases.compactMap(\.model) {
            // 先等画布停稳，不然等的是马上要换掉的那些图。隐藏着的视图不会停稳，等两秒就算了。
            for _ in 0..<200 where !canvas.isAtRest { try? await Task.sleep(for: .milliseconds(10)) }
            for tile in canvas.tiles { _ = await renderer.image(tile) }
            for page in canvas.visiblePages { _ = await renderer.page(page) }
        }
    }

    // MARK: - 几个视图同时显示

    private struct WeakCanvas { weak var model: PDFCanvasModel? }

    /// 视图出现。从当前页看起；只是换标签再回来的，位置没变就留在原处。
    func attach(_ canvas: PDFCanvasModel) {
        canvas.userTurnedPage = { [weak self, weak canvas] in if let canvas { self?.activate(canvas) } }
        if canvas.page != currentPage { canvas.show(page: currentPage) }
        activate(canvas)
    }

    func detach(_ canvas: PDFCanvasModel) {
        if types(in: canvas) { finishEditing() }
        canvases.removeAll { $0.model == nil || $0.model === canvas }
    }

    /// 用户正在用这个视图：之后新加的内容、撤销和外面来的翻页都落在它这里。
    func activate(_ canvas: PDFCanvasModel) {
        if self.canvas !== canvas {
            canvases.removeAll { $0.model == nil || $0.model === canvas }
            canvases.append(WeakCanvas(model: canvas))
        }
        if page != canvas.page { page = canvas.page }
    }

    func types(in canvas: PDFCanvasModel) -> Bool { editing != nil && typingCanvas == ObjectIdentifier(canvas) }

    // MARK: - 每个方法是一步撤销

    /// 加一个文字框并开始输入。
    public func addText() {
        guard !isLocked else { return }
        finishEditing()
        let page = currentPage
        let size = pageSizes[page]
        let text = PDFMarkupText(string: String(localized: "Text"))
        let width = min(220, max(PDFMarkupGeometry.minimumTextWidth, size.width * 0.6))
        add(PDFMarkup(page: page, frame: CGRect(x: 0, y: 0, width: width, height: 0), content: .text(text)),
            title: String(localized: "Add Text"))
        beginEditing()
    }

    public func addImage(_ data: Data) throws {
        guard data.count <= Self.imageByteLimit else { throw PDFEditError.imageTooLarge }
        guard let pixels = PDFMarkupImage(data)?.size, pixels.width > 0, pixels.height > 0 else { throw PDFEditError.unreadableImage }
        guard !isLocked else { return }
        finishEditing()
        let page = currentPage
        let size = PDFMarkupGeometry.imageSize(pixels: pixels, page: pageSizes[page])
        add(PDFMarkup(page: page, frame: CGRect(origin: .zero, size: size), content: .image(data)),
            title: String(localized: "Add Image"))
    }

    /// 按 id 换掉一项。文字框的高度在这里重算，位置收回到页面里。
    public func update(_ markup: PDFMarkup) {
        update(markup, title: String(localized: "Edit"))
    }

    public func move(_ id: UUID, by translation: CGSize) {
        guard let markup = markups.first(where: { $0.id == id }) else { return }
        update(PDFMarkupGeometry.moved(markup, by: translation, in: pageSizes[markup.page]), title: String(localized: "Move"))
    }

    public func resize(_ id: UUID, by translation: CGSize) {
        guard let markup = markups.first(where: { $0.id == id }) else { return }
        update(PDFMarkupGeometry.resized(markup, by: translation, in: pageSizes[markup.page]), title: String(localized: "Resize"))
    }

    public func setFontSize(_ size: CGFloat) {
        guard var markup = selectedMarkup, case .text(var text) = markup.content else { return }
        text.fontSize = min(PDFMarkupText.fontSizes.upperBound, max(PDFMarkupText.fontSizes.lowerBound, size))
        markup.content = .text(text)
        update(markup, title: String(localized: "Change Font Size"))
    }

    /// 取色面板拖动时会连着报很多次。同一项一秒之内接着变的并成一步，撤销一次就回到拖动之前。
    public func setColor(_ color: PDFMarkupColor) {
        guard var markup = selectedMarkup, case .text(var text) = markup.content, text.color != color else { return }
        text.color = color
        markup.content = .text(text)
        let continues = lastColorChange.map { $0.id == markup.id && $0.date.duration(to: .now) < .seconds(1) } ?? false
        update(markup, title: String(localized: "Change Color"), joiningLastStep: continues)
        lastColorChange = (markup.id, .now)
    }

    /// 删掉选中的那一项。正在打字时不动：删除键这时是删字，不能把整个文字框删掉。
    /// 选中以后翻到别处、已经看不见它时也不删，先把它露出来：用户看不到会删掉什么。再按一次才删。
    public func deleteSelection() {
        guard !isLocked, !isEditingText, let selection, let markup = selectedMarkup else { return }
        if let canvas, !canvas.shows(markup.frame, on: markup.page) {
            canvas.adopt(page: markup.page)
            page = markup.page
            canvas.reveal(markup.frame, on: markup.page)
            return
        }
        change(markups.filter { $0.id != selection }, title: String(localized: "Delete"))
        self.selection = nil
    }

    // MARK: - 输入文字

    /// 开始改一个文字框里的字，不给就是选中的那个。
    public func beginEditing(_ id: UUID? = nil) {
        guard !isLocked, let id = id ?? selection else { return }
        if editing?.id == id {
            // 在另一个窗口里接着打同一个框：输入框搬过来，字留着。
            if let canvas, !types(in: canvas) { takeOverTyping(canvas) }
            return
        }
        guard let markup = markups.first(where: { $0.id == id }), case .text(let text) = markup.content else { return }
        finishEditing()
        selection = id
        // 不跳到页首，由画布把文字框露出来。
        canvas?.adopt(page: markup.page)
        page = markup.page
        editing = TextEditing(id: id, string: text.string)
        if let canvas { takeOverTyping(canvas) }
        editingChanged?(true)
    }

    private func takeOverTyping(_ canvas: PDFCanvasModel) {
        canvases.forEach { $0.model?.follow(nil) }
        typingCanvas = ObjectIdentifier(canvas)
        followEditing()
    }

    /// 键盘、输入框会占掉半个屏幕，正在改的那个框要一直看得见。
    private func followEditing() {
        let target = editing.flatMap { editing in markups.first { $0.id == editing.id } }
        let typing = canvases.first { $0.model.map(ObjectIdentifier.init) == typingCanvas }?.model
        typing?.follow(target.map { ($0.page, displayed($0).frame) })
    }

    public func setEditingText(_ string: String) {
        guard editing != nil, editing?.string != string else { return }
        editing?.string = string
        followEditing()
        saveTypingSoon()
    }

    /// 从这一下起最多两秒，把打到一半的字也交给宿主存草稿。一直打也是隔两秒一次，不是等停下来。
    private func saveTypingSoon() {
        guard typingDraft == nil else { return }
        typingDraft = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            typingDraft = nil
            guard editing != nil else { return }
            draftHasTyping = true
            didChange?(draftMarkups)
        }
    }

    /// 把正在输入的字落进 markups，算一步撤销，照常调 didChange。没在输入时什么都不做。
    /// 字全删光了就把这个文字框一起删掉，不留一个看不见的空框。
    public func finishEditing() {
        guard let editing, !isLocked else { return }
        self.editing = nil
        followEditing()
        typingCanvas = nil
        typingDraft?.cancel()
        typingDraft = nil
        let before = markups, drafted = draftHasTyping
        draftHasTyping = false
        // 字先落进 markups，宿主再做等着的事。
        defer {
            if drafted, markups == before { didChange?(draftMarkups) }
            editingChanged?(false)
        }
        guard let index = markups.firstIndex(where: { $0.id == editing.id }),
              case .text(var text) = markups[index].content else { return }
        if editing.isBlank {
            change(markups.filter { $0.id != editing.id }, title: String(localized: "Delete"))
            if selection == editing.id { selection = nil }
            return
        }
        var markup = markups[index]
        text.string = editing.string
        markup.content = .text(text)
        update(markup, title: String(localized: "Edit Text"))
    }

    // MARK: - 撤销

    public func undo() {
        guard !isLocked else { return }
        finishEditing()
        guard let undoManager, undoManager.canUndo else { return }
        undoManager.undo()
    }

    public func redo() {
        guard !isLocked else { return }
        finishEditing()
        guard let undoManager, undoManager.canRedo else { return }
        undoManager.redo()
    }

    private var currentPage: Int { min(max(0, page), pageSizes.count - 1) }

    private func add(_ markup: PDFMarkup, title: String) {
        var placed = PDFMarkupGeometry.fitted(markup)
        let size = pageSizes[markup.page]
        // 放在眼前：放大以后，当前页的正中可能在屏幕外面。
        let visible = canvas?.visibleArea(of: markup.page) ?? CGRect(origin: .zero, size: size)
        placed.frame.origin = CGPoint(x: visible.midX - placed.frame.width / 2, y: visible.midY - placed.frame.height / 2)
        // 连着加几项时错开一点，不会正好叠在一起看着像只有一项。
        while markups.contains(where: { $0.page == placed.page && abs($0.frame.minX - placed.frame.minX) < 1
            && abs($0.frame.minY - placed.frame.minY) < 1 }) {
            let shifted = PDFMarkupGeometry.moved(placed, by: CGSize(width: 14, height: 14), in: size)
            guard shifted.frame.origin != placed.frame.origin else { break }
            placed = shifted
        }
        placed = PDFMarkupGeometry.clamped(placed, in: size)
        change(markups + [placed], title: title)
        selection = placed.id
    }

    private func update(_ markup: PDFMarkup, title: String, joiningLastStep: Bool = false) {
        guard !isLocked, let index = markups.firstIndex(where: { $0.id == markup.id }),
              pageSizes.indices.contains(markup.page) else { return }
        var next = markups
        next[index] = PDFMarkupGeometry.clamped(PDFMarkupGeometry.fitted(markup), in: pageSizes[markup.page])
        change(next, title: title, joiningLastStep: joiningLastStep)
    }

    private func change(_ next: [PDFMarkup], title: String, joiningLastStep: Bool = false) {
        guard next != markups else { return }
        if !joiningLastStep {
            register(markups, title: title)
            lastColorChange = nil
        }
        markups = next
        preview = nil
        if editing != nil { followEditing() }
        refreshUndoState()
        didChange?(draftMarkups)
    }

    private func restore(_ previous: [PDFMarkup], title: String) {
        register(markups, title: title)
        lastColorChange = nil
        // 撤销的那一项可能在别的页上，跳过去，不然看着像什么都没发生。
        let changed = previous.first { !markups.contains($0) } ?? markups.first { !previous.contains($0) }
        markups = previous
        preview = nil
        let stopsEditing = editing.map { editing in !previous.contains { $0.id == editing.id } } ?? false
        if stopsEditing {
            editing = nil
            followEditing()
            typingCanvas = nil
        }
        if let selection, !previous.contains(where: { $0.id == selection }) { self.selection = nil }
        if let changed { page = changed.page }
        didChange?(draftMarkups)
        if stopsEditing { editingChanged?(false) }
    }

    /// 自己开一组、做完就关：按事件自动分组的话，同一个事件里的两步会并成一步，⌘Z 一按全退光
    /// （道理和 Mac 的 AIUndoGrouping 一样）。撤销、重做进行中 UndoManager 自己管分组，不能再动它的设置。
    private func register(_ previous: [PDFMarkup], title: String) {
        guard let undoManager else { return }
        let step = {
            undoManager.registerUndo(withTarget: self) { session in
                MainActor.assumeIsolated { session.restore(previous, title: title) }
            }
            undoManager.setActionName(title)
        }
        guard undoManager.groupingLevel == 0, !undoManager.isUndoing, !undoManager.isRedoing else { return step() }
        let byEvent = undoManager.groupsByEvent
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        step()
        undoManager.endUndoGrouping()
        undoManager.groupsByEvent = byEvent
    }

    private func refreshUndoState() {
        let undo = undoManager?.canUndo ?? false, redo = undoManager?.canRedo ?? false
        if canUndo != undo { canUndo = undo }
        if canRedo != redo { canRedo = redo }
    }

    private func observeUndo() {
        guard let undoManager else { return }
        refreshUndoState()
        // 菜单里的 ⌘Z、iPad 键盘和三指手势直接找 UndoManager，不经过这里的 undo()，所以听它的通知。
        let names: [Notification.Name] = [.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange, .NSUndoManagerDidCloseUndoGroup]
        undoEvents = Publishers.MergeMany(names.map { NotificationCenter.default.publisher(for: $0, object: undoManager) })
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refreshUndoState() } }
    }
}
