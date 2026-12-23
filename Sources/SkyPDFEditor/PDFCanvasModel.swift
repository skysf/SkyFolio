import CoreGraphics
import Foundation
import Observation

/// 所有页面在画布上排在哪里。页面大小事先都知道，所以每一页的位置是算出来的，不靠滚动容器估算：
/// 几百页里跳到任何一页都准，屏幕上也只建看得见的那几页。
public struct PDFCanvasLayout: Equatable, Sendable {
    /// 页面四周和页与页之间留的空，不随缩放变。
    static let spacing: CGFloat = 16

    let pageSizes: [CGSize]
    public let zoom: CGFloat
    private let tops: [CGFloat]
    public let contentSize: CGSize

    public init(pageSizes: [CGSize], zoom: CGFloat, viewport: CGSize) {
        self.pageSizes = pageSizes
        self.zoom = zoom
        var tops: [CGFloat] = [], y = Self.spacing
        for size in pageSizes {
            tops.append(y)
            y += (size.height * zoom).rounded() + Self.spacing
        }
        self.tops = tops
        let widest = pageSizes.reduce(0) { max($0, $1.width) } * zoom
        contentSize = CGSize(width: max(viewport.width, widest.rounded() + Self.spacing * 2), height: max(viewport.height, y))
    }

    /// 画布上的位置。取整到点：页面不落在半个像素上，字才不糊。
    public func frame(of page: Int) -> CGRect {
        let size = CGSize(width: (pageSizes[page].width * zoom).rounded(), height: (pageSizes[page].height * zoom).rounded())
        return CGRect(origin: CGPoint(x: ((contentSize.width - size.width) / 2).rounded(), y: tops[page]), size: size)
    }

    /// 和这一段高度有交集的页。
    public func pages(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        func firstStart(after y: CGFloat) -> Int {
            var low = 0, high = tops.count
            while low < high {
                let middle = (low + high) / 2
                if tops[middle] > y { high = middle } else { low = middle + 1 }
            }
            return low
        }
        // 开头不晚于 top 的最后一页可能还露着尾巴。
        var first = max(0, firstStart(after: top) - 1)
        if first < tops.count - 1, frame(of: first).maxY <= top { first += 1 }
        return first..<max(first, firstStart(after: bottom))
    }

    /// 用户正在看的那一页：露出来的比例最大的，一样大就取前面那页。
    public func currentPage(in visible: CGRect) -> Int {
        let pages = pages(from: visible.minY, to: visible.maxY)
        var best = min(pages.lowerBound, max(0, pageSizes.count - 1)), bestShare: CGFloat = 0
        for page in pages {
            let frame = frame(of: page)
            let share = (min(frame.maxY, visible.maxY) - max(frame.minY, visible.minY)) / max(1, frame.height)
            if share > bestShare + 0.001 { (best, bestShare) = (page, share) }
        }
        return best
    }
}

/// 一个编辑器视图怎么看这份 PDF：滚动位置、缩放、看得见的页、当前页。每个 PDFEditorView 自己一份：
/// iPad 上同一份 PDF 可以开在两个大小不同的窗口里，共用一份的话两边会抢着改缩放，停不下来。
@MainActor
@Observable
public final class PDFCanvasModel {
    public static let zooms: ClosedRange<CGFloat> = 0.1...8

    @ObservationIgnored let pageSizes: [CGSize]
    public private(set) var layout: PDFCanvasLayout
    /// 看得见的页，上下各多备半屏。只在这个范围变化时才通知界面，滚动时不会每一帧都重算。
    public private(set) var visiblePages: Range<Int>
    /// 看得见的瓦片（见 PDFTile）。
    private(set) var tiles: [PDFTile] = []
    /// 要滚动容器滚到哪里，只在路上有：到了，或者用户自己滚走了，就是 nil，视图随即松手。
    /// 不一直留着：再去同一个地方时目标没变，滚动容器当作什么都没发生。
    /// 不把 ScrollPosition 直接放在这里：滚动容器每一轮都会往回写它，经过 @Observable 又触发下一轮，
    /// 到不了的位置（比如半个像素）会让它没完没了（2026-12-24 离屏自检抓到，占满一个核）。
    struct ScrollRequest: Equatable {
        let id: Int
        let point: CGPoint
        /// 这一路上要求过的别的位置。前一次的要求可能晚到，报来时不能当成用户滚的。
        var earlier: [CGPoint] = []
    }
    private(set) var request: ScrollRequest?
    @ObservationIgnored private var requests = 0
    /// 滚动容器最近一次报来的位置。`visible` 会先按要去的地方算，这个是它真到了哪里。
    @ObservationIgnored private var reported = CGRect.zero
    @ObservationIgnored private var reportedContent = CGSize.zero
    @ObservationIgnored private var resizing = false
    /// 滚动容器报来的原样，滚动条还没去掉。
    @ObservationIgnored private var container = CGRect.zero
    /// 一直显示的滚动条有多宽；浮在内容上面的不占地方，是 0。插上鼠标时会从 0 变过来。
    @ObservationIgnored var barWidth: CGFloat = 0 {
        didSet { if barWidth != oldValue, container != .zero { scrolled(to: container, content: reportedContent) } }
    }
    /// 「适合宽度」是按多宽算的。
    @ObservationIgnored private var fittedWidth: CGFloat = 0
    /// nil 是「适合宽度」：窗口变宽变窄，页面跟着变。
    public private(set) var manualZoom: CGFloat?
    /// 屏幕上看得见的那块画布。
    @ObservationIgnored public private(set) var visible = CGRect.zero
    @ObservationIgnored var displayScale: CGFloat = 2 { didSet { if displayScale != oldValue { refreshVisible() } } }
    /// 这个视图正在看的那一页。
    public private(set) var page = 0
    /// 用户把这个视图滚到了别的页。
    @ObservationIgnored var userTurnedPage: (() -> Void)?
    /// 跳到某页以后先不认当前页：最后一页滚不到顶，不这样会马上被改回前一页。用户再滚就恢复。
    @ObservationIgnored private var settledOffset: CGPoint?
    /// 页面按这个缩放画清晰的图。缩放过程中不变（旧图先拉伸着用），停下来再重画。
    @ObservationIgnored private var sharpZoom: CGFloat = 0
    @ObservationIgnored private var sharpening: Task<Void, Never>?
    /// 正在改的文字框。画布一变大小（键盘弹出、换输入法、转屏）就重新露出来。
    @ObservationIgnored private var focus: (page: Int, rect: CGRect)?

    init(pageSizes: [CGSize]) {
        self.pageSizes = pageSizes
        layout = PDFCanvasLayout(pageSizes: pageSizes, zoom: 1, viewport: .zero)
        visiblePages = 0..<min(1, pageSizes.count)
    }

    public var zoom: CGFloat { layout.zoom }

    /// 这一页露在屏幕上的部分，换成页面自己的坐标。没排过版或不在屏幕上就是 nil。
    public func visibleArea(of page: Int) -> CGRect? { area(of: page, in: visible) }

    private func area(of page: Int, in rect: CGRect) -> CGRect? {
        let frame = layout.frame(of: page)
        let shown = frame.intersection(rect)
        guard !shown.isNull, shown.width > 1, shown.height > 1 else { return nil }
        return CGRect(x: (shown.minX - frame.minX) / zoom, y: (shown.minY - frame.minY) / zoom,
                      width: shown.width / zoom, height: shown.height / zoom)
    }

    /// 滚动容器报来新的位置、大小，或者内容的大小。
    func scrolled(to frame: CGRect, content: CGSize) {
        container = frame
        let rect = uncovered(frame, content: content)
        guard rect.width > 1, rect.height > 1 else { return }
        let before = reported.origin, contentChanged = content != reportedContent
        reported = rect
        reportedContent = content
        guard rect.size == visible.size else {
            guard visible != .zero else { return resize(to: rect) }
            // 这时正在排版中间，马上改页面大小会让系统再排一遍；来回几次 AppKit 就直接抛异常退出（2026-12-24 自检抓到）。
            // 第一次以外都等这一遍排完再换。
            guard !resizing else { return }
            resizing = true
            Task {
                self.resizing = false
                if self.reported.size != self.visible.size { self.resize(to: self.reported) }
            }
            return
        }
        if let request {
            if Self.near(rect.origin, request.point) {
                self.request = nil
            } else if contentChanged {
                // 页面刚变大小，滚动容器自己摆了一下，提过的那次可能是按旧的内容算的，也可能丢了
                // （iOS 18 转屏时就停在别处，2026-12-24 录屏）。新的内容已经在了，再提一次。
                scroll(to: request.point)
                return
            } else if Self.near(before, rect.origin) || request.earlier.contains(where: { Self.near($0, rect.origin) }) {
                // 报来的是出发前、前一次要去的位置：还在半路上，别当成用户滚的，当前页也先不认。
                return
            } else {
                // 都不是，那就是用户滚走了：没到的那次作废，不能再把画面拉回去。
                // 只看报来的位置，不看过了多久，也不补滚第二次：机器忙的时候，位置报得比补滚还晚。
                self.request = nil
                settledOffset = nil
            }
        }
        visible = rect
        refreshVisible()
        if let settledOffset {
            guard !Self.near(settledOffset, rect.origin) else { return }
            self.settledOffset = nil
        }
        let current = layout.currentPage(in: visible)
        guard current != page else { return }
        page = current
        userTurnedPage?()
    }

    /// 去掉一直显示的滚动条占的地方。SwiftUI 报来的大小连它们也算在里面（2026-12-24 在 macOS 15 和 26 上量过）：
    /// 不去掉的话，页面按宽了的地方排，平白多出一条横的滚动条，正在改的字也会压在它底下。
    private func uncovered(_ frame: CGRect, content: CGSize) -> CGRect {
        guard barWidth > 0 else { return frame }
        var right = content.height > frame.height + 0.5
        let below = content.width > frame.width - (right ? barWidth : 0) + 0.5
        // 横的那条占掉一截高度，原来刚好放得下的就放不下了。
        if below, content.height > frame.height - barWidth + 0.5 { right = true }
        return CGRect(x: frame.minX, y: frame.minY, width: frame.width - (right ? barWidth : 0), height: frame.height - (below ? barWidth : 0))
    }

    /// 用户开始用手指、触控板或滚轮滚了：没到位的那次作废，不能再把画面拉回去。
    func userScrolls() {
        guard request != nil else { return }
        request = nil
        settledOffset = nil
        visible.origin = reported.origin
        refreshVisible()
    }

    /// 滚动和改大小都停下来了。截图和自检等它，不靠猜要等多久。
    public var isAtRest: Bool { visible != .zero && request == nil && !resizing && reported.size == visible.size && sharpZoom == layout.zoom }

    private static func near(_ one: CGPoint, _ other: CGPoint) -> Bool { abs(one.x - other.x) < 1.5 && abs(one.y - other.y) < 1.5 }

    /// 用户点了某一页上的东西：那一页就是当前页，画布不动。
    func adopt(page: Int) { if page != self.page { self.page = page } }

    /// 窗口变大变小、转屏、键盘弹出。适合宽度时缩放也跟着变，正在看的地方留在原位。
    private func resize(to rect: CGRect) {
        let top = CGPoint(x: 0.5, y: 0)
        guard visible != .zero else {
            visible = rect
            apply(zoom: manualZoom ?? fitZoom, keeping: nil, at: top)
            sharpZoom = layout.zoom
            if page != 0 { show(page: page) }
            revealFocus()
            return refreshVisible()
        }
        let anchor = anchor(at: top), pending = request
        visible = rect
        apply(zoom: manualZoom ?? fitZoom, keeping: anchor, at: top)
        // 画布变大小时，还没到的那次滚动会被滚动容器丢掉。页面大小没变、没有新的一次顶替它，就再提一次。
        if let pending, request == pending {
            scroll(to: pending.point)
            refreshVisible()
        }
        revealFocus()
    }

    private var fitZoom: CGFloat {
        // 一直显示滚动条的 Mac 上，页面刚好占满高度时会绕圈：放大，冒出滚动条，变窄，缩小，滚动条没了，又放大。
        // 只宽出一条滚动条的距离就不放大。
        if manualZoom == nil, fittedWidth > 0, visible.width > fittedWidth, visible.width - fittedWidth <= 20 { return zoom }
        fittedWidth = visible.width
        let widest = pageSizes.reduce(1) { max($0, $1.width) }
        // 宽屏上不把一张小票放大到满屏。
        return min(max((visible.width - PDFCanvasLayout.spacing * 2) / widest, Self.zooms.lowerBound), 1.5)
    }

    // MARK: - 缩放

    private static let center = CGPoint(x: 0.5, y: 0.5)

    public func zoomToFit() { setZoom(nil, at: Self.center) }
    public func zoomIn() { setZoom(zoom * 1.25, at: Self.center) }
    public func zoomOut() { setZoom(zoom / 1.25, at: Self.center) }
    public func actualSize() { setZoom(1, at: Self.center) }

    /// 屏幕上 `unit`（0 到 1）那一点对着的内容不动，别的往两边放大缩小。
    func setZoom(_ next: CGFloat?, at unit: CGPoint) {
        manualZoom = next.map { min(max($0, Self.zooms.lowerBound), Self.zooms.upperBound) }
        fittedWidth = 0
        guard visible != .zero else { return }
        apply(zoom: manualZoom ?? fitZoom, keeping: anchor(at: unit), at: unit)
    }

    private struct Anchor {
        let page: Int
        /// 页面里的位置，按页面大小的比例。
        let point: CGPoint
    }

    private func anchor(at unit: CGPoint) -> Anchor {
        let point = CGPoint(x: visible.minX + visible.width * unit.x, y: visible.minY + visible.height * unit.y)
        let page = min(layout.pages(from: point.y, to: point.y + 1).lowerBound, pageSizes.count - 1)
        let frame = layout.frame(of: page)
        return Anchor(page: page, point: CGPoint(x: (point.x - frame.minX) / max(1, frame.width),
                                                y: (point.y - frame.minY) / max(1, frame.height)))
    }

    private func apply(zoom: CGFloat, keeping anchor: Anchor?, at unit: CGPoint) {
        let next = PDFCanvasLayout(pageSizes: pageSizes, zoom: zoom, viewport: visible.size)
        guard next != layout else { return refreshVisible() }
        layout = next
        if let anchor {
            let frame = next.frame(of: anchor.page)
            scroll(to: CGPoint(x: frame.minX + anchor.point.x * frame.width - visible.width * unit.x,
                               y: frame.minY + anchor.point.y * frame.height - visible.height * unit.y), resizing: true)
            // 当前页是用户点名去的，页面变大变小以后还是它，不按露出多少重新认。
            if settledOffset != nil { settledOffset = visible.origin }
        }
        refreshVisible()
        sharpen()
    }

    // MARK: - 跳转

    /// 把这一页的开头滚到最上面。不做动画：跳几百页时中间的页都不用画。
    func show(page: Int) {
        guard pageSizes.indices.contains(page) else { return }
        adopt(page: page)
        guard visible != .zero else { return }
        scroll(to: CGPoint(x: visible.minX, y: layout.frame(of: page).minY - PDFCanvasLayout.spacing / 2))
        settledOffset = visible.origin
        refreshVisible()
    }

    /// 开始改一个文字框、框随着字变高时调；nil 是改完了。只在这时和画布变大小时露出它，用户自己滚开就不拉回来。
    func follow(_ target: (page: Int, rect: CGRect)?) {
        focus = target
        revealFocus()
    }

    private func revealFocus() { if let focus { reveal(focus.rect, on: focus.page) } }

    /// 页面上的这一块有没有露在屏幕上。只露一条边不算。
    func shows(_ rect: CGRect, on page: Int) -> Bool {
        guard let area = visibleArea(of: page) else { return false }
        let shown = area.intersection(rect)
        return !shown.isNull && shown.width >= min(8, rect.width) && shown.height >= min(8, rect.height)
    }

    /// 让页面上的这一块露出来，已经看得见就不动。
    func reveal(_ rect: CGRect, on page: Int) {
        guard visible != .zero, pageSizes.indices.contains(page) else { return }
        let frame = layout.frame(of: page)
        let target = CGRect(x: frame.minX + rect.minX * zoom, y: frame.minY + rect.minY * zoom,
                            width: rect.width * zoom, height: rect.height * zoom).insetBy(dx: -12, dy: -12)
        func offset(_ low: CGFloat, _ high: CGFloat, _ start: CGFloat, _ length: CGFloat) -> CGFloat {
            if low >= start, high <= start + length { return start }
            // 比屏幕还高的露出末尾：字多半是接在后面打的。
            return high - low < length && low < start ? low : high - length
        }
        let origin = CGPoint(x: offset(target.minX, target.maxX, visible.minX, visible.width),
                             y: offset(target.minY, target.maxY, visible.minY, visible.height))
        guard origin != visible.origin else { return }
        scroll(to: origin)
        settledOffset = visible.origin
        refreshVisible()
    }

    /// `resizing`：页面大小也变了，就算位置碰巧没变也要提一次，内容变大变小时滚动容器会自己挪。
    private func scroll(to point: CGPoint, resizing: Bool = false) {
        let most = CGPoint(x: max(0, layout.contentSize.width - visible.width), y: max(0, layout.contentSize.height - visible.height))
        visible.origin = CGPoint(x: min(max(0, point.x.rounded()), most.x), y: min(max(0, point.y.rounded()), most.y))
        // 本来就在那里，滚动容器不会再报「到了」，不用提。
        guard resizing || request != nil || !Self.near(reported.origin, visible.origin) else { return }
        requests += 1
        request = ScrollRequest(id: requests, point: visible.origin, earlier: request.map { $0.earlier.suffix(8) + [$0.point] } ?? [])
    }

    // MARK: - 看得见什么

    private func refreshVisible() {
        guard visible != .zero else { return }
        let nearby = visible.insetBy(dx: -visible.width / 2, dy: -visible.height / 2)
        let pages = layout.pages(from: nearby.minY, to: nearby.maxY)
        if pages != visiblePages { visiblePages = pages }
        let scale = (sharpZoom > 0 ? sharpZoom : zoom) * displayScale
        let wanted = pages.flatMap { page in
            area(of: page, in: nearby).map { PDFTile.covering($0, of: page, size: pageSizes[page], scale: scale) } ?? []
        }
        if wanted != tiles { tiles = wanted }
    }

    private func sharpen() {
        sharpening?.cancel()
        guard sharpZoom != layout.zoom else { return }
        sharpening = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            sharpZoom = layout.zoom
            refreshVisible()
        }
    }
}
