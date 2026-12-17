import AppKit
import SkySheetCore
import SkySheetDisplay

/// 表格区域（设计 8.2 节）：行号列标、冻结窗格、可以滚动的格子。
///
/// ```
/// ┌──────┬──────────────────────────┐
/// │ 角   │ 列标（冻结的不动，其余跟着滚）  │
/// ├──────┼────────┬─────────────────┤
/// │      │ corner │ frozenRows（左右滚）│
/// │ 行号 ├────────┼─────────────────┤
/// │      │ frozen │ main             │
/// │      │ Columns│（NSScrollView）    │
/// └──────┴────────┴─────────────────┘
/// ```
/// 四块窗格都由 RegionRenderer 画，只是各自对应 sheet 的不同部分。
@MainActor
final class SpreadsheetView: NSView {
    let session: SheetSession
    private(set) var canvas: SheetCanvas?

    let scrollView: NSScrollView
    let mainPane = MainPaneView(role: .main)
    private let cornerPane = PaneView(role: .corner)
    private let frozenRowsPane = PaneView(role: .frozenRows)
    private let frozenColumnsPane = PaneView(role: .frozenColumns)
    let columnHeader = HeaderView(axis: .columns)
    let rowHeader = HeaderView(axis: .rows)
    private let cornerBox = CornerBox()
    /// 格内编辑框（CellEditor.swift）。不编辑时藏着。
    let editor = CellEditor()
    weak var formulaField: NSTextField?
    private var outlinedReference: CellRange?
    /// 拖边线时跟着鼠标的那个小牌子：「Width: 12.50 (92 px)」，和 Excel 一样。
    let sizeLabel = SizeLabel()
    /// 字体缓存，每次重建画布都接着用（拖边线时每动一下都要重建）。
    let fonts = FontBook()
    /// 正在处理的按键：开始打字时要把这一下转给编辑框（SpreadsheetView+Input）。
    var pendingKeyEvent: NSEvent?

    static let columnHeaderHeight: CGFloat = 22
    /// 第一次排好之后要不要滚到活动格（选区在视图建好之前就定了的时候，比如换 sheet、截图模式的 --select）。
    private var needsInitialScroll = true
    /// 上次建画布时看的 sheet 和缩放：只有换了它们才滚到活动格。别的改动（改格子、拖列宽、AI 写东西）不挪用户看的地方。
    private var canvasKey: (sheet: Int, zoom: Double)?
    /// 上一次画上去的选区：选区再变时，只重画它和新选区经过的那几行（invalidateSelection）。
    private var drawnSelection: Selection?

    init(session: SheetSession, scrollView: NSScrollView = NSScrollView()) {
        self.session = session
        self.scrollView = scrollView
        super.init(frame: .zero)
        clipsToBounds = true
        cornerBox.clipsToBounds = true
        for pane in [cornerPane, frozenRowsPane, frozenColumnsPane, mainPane] { pane.spreadsheet = self }
        columnHeader.spreadsheet = self
        rowHeader.spreadsheet = self
        cornerBox.spreadsheet = self

        scrollView.documentView = mainPane
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = GridChrome.cellBackground
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(contentScrolled),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        editor.spreadsheet = self
        for view in [scrollView, cornerPane, frozenRowsPane, frozenColumnsPane, columnHeader, rowHeader, cornerBox,
                     editor, sizeLabel] as [NSView] {
            addSubview(view)
        }
        rebuildCanvas()
        observeChanges(self, read: { view in
            _ = view.session.sheetIndex
            _ = view.session.zoom
            _ = view.session.workbook
            _ = view.session.aiTouched
            _ = view.session.resizePreview
        }, onChange: { view in
            view.rebuildCanvas()
        })
        observeChanges(self, read: { view in
            _ = view.session.editing
        }, onChange: { view in
            view.editingChanged()
        })
        observeChanges(self, read: { view in
            _ = view.session.selection
        }, onChange: { view in
            view.selectionChanged()
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// 统一工作区窗口不把单个 NSDocument 挂到 NSWindowController 上；
    /// 直接返回工作簿会话绑定的文档撤销管理器，确保 ⌘Z / ⇧⌘Z 与编辑菜单验证始终作用于本工作簿。
    override var undoManager: UndoManager? {
        session.undoManager ?? super.undoManager
    }

    /// 每块窗格对应 sheet 的哪些行、哪些列。
    func cellRanges(for role: PaneView.Role) -> (rows: Range<Int>, columns: Range<Int>) {
        guard let canvas else { return (0..<0, 0..<0) }
        let rowCount = canvas.geometry.rowCount
        let columnCount = canvas.geometry.columnCount
        let frozenRows = canvas.frozenRows
        let frozenColumns = canvas.frozenColumns
        switch role {
        case .corner: return (0..<frozenRows, 0..<frozenColumns)
        case .frozenRows: return (0..<frozenRows, frozenColumns..<columnCount)
        case .frozenColumns: return (frozenRows..<rowCount, 0..<frozenColumns)
        case .main: return (frozenRows..<rowCount, frozenColumns..<columnCount)
        }
    }

    /// 行号那一栏多宽：按最大的行号有几位算。
    var rowHeaderWidth: CGFloat {
        let digits = String(canvas?.geometry.rowCount ?? 100).count
        return max(36, CGFloat(digits) * 8 + 14)
    }

    /// 主区滚到哪了。
    var scrollOffset: CGPoint { scrollView.contentView.bounds.origin }

    // MARK: - 排布

    /// 最近看过的几张表的画布（按 sheet 编号）：换回来时接着用它数好的用到范围、排好的行列、合并单元格查找表、记下的
    /// 显示文字（SheetCanvas 会拿内容比过才用）。十万行的表换回来不用再把所有格子数一遍（2026-11-14）。
    private var recentCanvases: [Int: SheetCanvas] = [:]

    /// 格子跟着外观变深变浅（CellPalette）：外观一变就用新配色重建画布，字的缓存也跟着换。
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard let canvas, canvas.palette != GridChrome.cells(for: effectiveAppearance) else { return }
        rebuildCanvas()
    }

    private func rebuildCanvas() {
        DrawStats.canvasBuilds += 1
        if let canvas { recentCanvases[canvas.sheet.id] = canvas }
        let sheetIDs = Set(session.workbook.sheets.map(\.id))
        recentCanvases = recentCanvases.filter { sheetIDs.contains($0.key) }
        if recentCanvases.count > 8, let oldest = recentCanvases.keys.first(where: { $0 != session.sheet.id }) {
            recentCanvases[oldest] = nil
        }
        canvas = SheetCanvas(session: session, fonts: fonts, palette: GridChrome.cells(for: effectiveAppearance),
                             previous: recentCanvases[session.sheet.id])
        updateReferenceOutline()
        needsLayout = true
        if canvasKey?.sheet != session.sheet.id || canvasKey?.zoom != session.zoom { needsInitialScroll = true }
        canvasKey = (session.sheet.id, session.zoom)
        for view in [cornerPane, frozenRowsPane, frozenColumnsPane, mainPane, columnHeader, rowHeader] as [NSView] {
            view.needsDisplay = true
        }
        window?.invalidateCursorRects(for: columnHeader)
        window?.invalidateCursorRects(for: rowHeader)
    }

    override func layout() {
        super.layout()
        guard let canvas else { return }
        let headerHeight = Self.columnHeaderHeight
        let headerWidth = rowHeaderWidth
        let frozenWidth = canvas.frozenWidth
        let frozenHeight = canvas.frozenHeight
        let gridX = headerWidth
        let gridY = headerHeight
        let restWidth = max(0, bounds.width - gridX - frozenWidth)
        let restHeight = max(0, bounds.height - gridY - frozenHeight)

        cornerBox.frame = CGRect(x: 0, y: 0, width: headerWidth, height: headerHeight)
        columnHeader.frame = CGRect(x: gridX, y: 0, width: bounds.width - gridX, height: headerHeight)
        rowHeader.frame = CGRect(x: 0, y: gridY, width: headerWidth, height: bounds.height - gridY)
        cornerPane.frame = CGRect(x: gridX, y: gridY, width: frozenWidth, height: frozenHeight)
        frozenRowsPane.frame = CGRect(x: gridX + frozenWidth, y: gridY, width: restWidth, height: frozenHeight)
        frozenColumnsPane.frame = CGRect(x: gridX, y: gridY + frozenHeight, width: frozenWidth, height: restHeight)
        scrollView.frame = CGRect(x: gridX + frozenWidth, y: gridY + frozenHeight, width: restWidth, height: restHeight)
        mainPane.frame = CGRect(x: 0, y: 0, width: max(restWidth, canvas.geometry.totalWidth - frozenWidth),
                                height: max(restHeight, canvas.geometry.totalHeight - frozenHeight))
        mainPane.origin = CGPoint(x: frozenWidth, y: frozenHeight)
        // 传统滚动条会在文档变大后占去可见区；先同步铺排，再按最终可见宽高定位活动格。
        scrollView.tile()
        syncToScroll()
        if needsInitialScroll, bounds.width > 0, bounds.height > 0 {
            needsInitialScroll = false
            scrollToCursor()
        }
    }

    @objc private func contentScrolled() {
        syncToScroll()
    }

    /// 主区滚了：冻结行左右跟、冻结列上下跟、行号列标跟着走。
    private func syncToScroll() {
        guard let canvas else { return }
        let offset = scrollOffset
        frozenRowsPane.origin = CGPoint(x: canvas.frozenWidth + offset.x, y: 0)
        frozenColumnsPane.origin = CGPoint(x: 0, y: canvas.frozenHeight + offset.y)
        columnHeader.scroll = offset.x
        rowHeader.scroll = offset.y
        if session.editing != nil { placeEditor() }
    }

    private func selectionChanged() {
        if canvas?.includeCursor(session.selection.cursor) == true {
            // 先把文档视图铺到新的活动格，再请求滚动；反过来会被旧的滚动边界挡住。
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
        invalidateSelection(from: drawnSelection, to: session.selection)
        drawnSelection = session.selection
        scrollToCursor()
    }

    /// 选区变了要重画哪里（2026-11-14，设计 8.2 节「性能」）。原来四块窗格、行号列标整块重画：按一下方向键就把一屏的字
    /// 全画一遍，小表一帧也要 30 毫秒。现在只标脏旧选区、新选区各自经过的那几行（再往外让出选区框和抗锯齿画出界的那一点），
    /// 每块窗格里横着整条；行号列标只重画选中过的那几条。局部重画和整块重画画出来的一模一样（RegionRenderer 的说明），
    /// 由测速模式的 verify 核对（BenchmarkVerify）。
    private func invalidateSelection(from old: Selection?, to new: Selection) {
        let panes = [cornerPane, frozenRowsPane, frozenColumnsPane, mainPane]
        guard let canvas, let old else {
            for view in panes + [columnHeader, rowHeader] as [NSView] { view.needsDisplay = true }
            return
        }
        for selection in [old, new] {
            columnHeader.setNeedsDisplay(lines: selection.lines(.columns))
            rowHeader.setNeedsDisplay(lines: selection.lines(.rows))
            let cursor = canvas.rect(of: canvas.merge(containing: selection.cursor) ?? CellRange(selection.cursor))
            let area = canvas.rect(of: selection.range).union(cursor)
            let spill = canvas.geometry.spill
            for pane in panes { pane.setNeedsDisplay(sheetTop: area.minY - spill, bottom: area.maxY + spill) }
        }
    }

    /// 让活动格露出来。冻结区里的格子本来就看得见，只在滚动的那个方向上挪。
    func scrollToCursor() {
        scrollToCell(session.selection.cursor)
    }

    func scrollToCell(_ cursor: CellAddress) {
        guard let canvas else { return }
        let rect = canvas.rect(of: canvas.merge(containing: cursor) ?? CellRange(cursor))
        let visible = scrollView.contentView.bounds
        var target = visible
        if cursor.column >= canvas.frozenColumns {
            target.origin.x = rect.minX - canvas.frozenWidth
            target.size.width = rect.width
        }
        if cursor.row >= canvas.frozenRows {
            target.origin.y = rect.minY - canvas.frozenHeight
            target.size.height = rect.height
        }
        mainPane.scrollToVisible(target)
    }

    /// 公式还在原格编辑，另画一圈标出鼠标正在取哪块，避免改动选区和文档。
    func updateReferenceOutline() {
        let pick = session.editing?.picked
        let next = pick?.sheetID == session.sheet.id ? pick?.selection.range : nil
        guard next != outlinedReference else { return }
        for range in [outlinedReference, next].compactMap({ $0 }) {
            guard let rect = canvas?.rect(of: range) else { continue }
            for pane in [cornerPane, frozenRowsPane, frozenColumnsPane, mainPane] {
                pane.setNeedsDisplay(sheetTop: rect.minY - 3, bottom: rect.maxY + 3)
            }
        }
        outlinedReference = next
    }

    func drawReferenceOutline(in context: CGContext) {
        guard let outlinedReference, let rect = canvas?.rect(of: outlinedReference) else { return }
        context.setStrokeColor(NSColor.systemBlue.cgColor)
        context.setLineWidth(2)
        context.setLineDash(phase: 0, lengths: [5, 3])
        context.stroke(rect.insetBy(dx: 1, dy: 1))
    }

    /// SpreadsheetView 坐标里的一点落在哪一格（冻结区不加滚动距离，其余加上）。
    func address(at point: CGPoint) -> CellAddress? {
        guard let canvas else { return nil }
        let x = point.x - rowHeaderWidth
        let y = point.y - Self.columnHeaderHeight
        let sheetX = x < canvas.frozenWidth ? x : x + scrollOffset.x
        let sheetY = y < canvas.frozenHeight ? y : y + scrollOffset.y
        return CellAddress(row: canvas.geometry.row(atY: max(sheetY, 0)),
                           column: canvas.geometry.column(atX: max(sheetX, 0)))
    }
}

/// 左上角那个小方块：点它全选。
@MainActor
final class CornerBox: NSView {
    weak var spreadsheet: SpreadsheetView?
    private var cachedChrome: GridChrome.Palette?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        cachedChrome = nil
        needsDisplay = true
    }

    /// 测速模式要知道哪里标了脏（DrawStats）。
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        DrawStats.invalidated(self, invalidRect)
    }

    override func draw(_ dirtyRect: NSRect) {
        let chrome = cachedChrome ?? GridChrome.palette(for: effectiveAppearance)
        cachedChrome = chrome
        chrome.cornerBackground.setFill()
        bounds.fill()
        chrome.separator.setFill()
        CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        CGRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    override func mouseDown(with event: NSEvent) {
        spreadsheet?.session.selectAll()
    }
}
