import CoreGraphics
import Foundation
import Observation
import SwiftUI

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

/// 画布的滚动位置、缩放和看得见的页。放在会话里而不是视图里：换标签、转屏重建视图时位置还在，菜单命令也够得着。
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
    var position = ScrollPosition(edge: .top)
    /// nil 是「适合宽度」：窗口变宽变窄，页面跟着变。
    public private(set) var manualZoom: CGFloat?
    /// 屏幕上看得见的那块画布。
    @ObservationIgnored public private(set) var visible = CGRect.zero
    @ObservationIgnored var displayScale: CGFloat = 2 { didSet { if displayScale != oldValue { refreshVisible() } } }
    /// 画布自己认出来的、或者已经跳到的那一页。会话的 page 和它一样，就不用再跳。
    @ObservationIgnored private(set) var trackedPage = 0
    @ObservationIgnored var pageDidChange: ((Int) -> Void)?
    /// 跳到某页以后先不认当前页：最后一页滚不到顶，不这样会马上被改回前一页。用户再滚就恢复。
    @ObservationIgnored private var settledOffset: CGPoint?
    /// 页面按这个缩放画清晰的图。缩放过程中不变（旧图先拉伸着用），停下来再重画。
    @ObservationIgnored private var sharpZoom: CGFloat = 0
    @ObservationIgnored private var sharpening: Task<Void, Never>?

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

    /// 滚动容器报来新的位置或大小。
    func scrolled(to rect: CGRect) {
        guard rect.width > 1, rect.height > 1 else { return }
        guard rect.size == visible.size else { return resize(to: rect) }
        visible = rect
        refreshVisible()
        if let settledOffset {
            guard abs(settledOffset.x - rect.minX) > 1 || abs(settledOffset.y - rect.minY) > 1 else { return }
            self.settledOffset = nil
        }
        let page = layout.currentPage(in: visible)
        guard page != trackedPage else { return }
        trackedPage = page
        pageDidChange?(page)
    }

    /// 用户点了某一页上的东西：那一页就是当前页，画布不动。
    func adopt(page: Int) { trackedPage = page }

    /// 窗口变大变小、转屏、键盘弹出。适合宽度时缩放也跟着变，正在看的地方留在原位。
    private func resize(to rect: CGRect) {
        let top = CGPoint(x: 0.5, y: 0)
        guard visible != .zero else {
            visible = rect
            apply(zoom: manualZoom ?? fitZoom, keeping: nil, at: top)
            sharpZoom = layout.zoom
            if trackedPage != 0 { show(page: trackedPage) }
            return refreshVisible()
        }
        let anchor = anchor(at: top)
        visible.size = rect.size
        apply(zoom: manualZoom ?? fitZoom, keeping: anchor, at: top)
    }

    private var fitZoom: CGFloat {
        let widest = pageSizes.reduce(1) { max($0, $1.width) }
        // 宽屏上不把一张小票放大到满屏。
        return min(max((visible.width - PDFCanvasLayout.spacing * 2) / widest, Self.zooms.lowerBound), 2)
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
                               y: frame.minY + anchor.point.y * frame.height - visible.height * unit.y))
        }
        refreshVisible()
        sharpen()
    }

    // MARK: - 跳转

    /// 把这一页的开头滚到最上面。不做动画：跳几百页时中间的页都不用画。
    func show(page: Int) {
        guard pageSizes.indices.contains(page) else { return }
        trackedPage = page
        guard visible != .zero else { return }
        scroll(to: CGPoint(x: visible.minX, y: layout.frame(of: page).minY - PDFCanvasLayout.spacing / 2))
        settledOffset = visible.origin
        refreshVisible()
    }

    /// 让页面上的这一块露出来，已经看得见就不动。键盘弹起来盖住正在改的文字框时用。
    func reveal(_ rect: CGRect, on page: Int) {
        guard visible != .zero, pageSizes.indices.contains(page) else { return }
        let frame = layout.frame(of: page)
        let target = CGRect(x: frame.minX + rect.minX * zoom, y: frame.minY + rect.minY * zoom,
                            width: rect.width * zoom, height: rect.height * zoom).insetBy(dx: -12, dy: -12)
        func offset(_ low: CGFloat, _ high: CGFloat, _ start: CGFloat, _ length: CGFloat) -> CGFloat {
            if low >= start, high <= start + length { return start }
            return high - low >= length || low < start ? low : high - length
        }
        let origin = CGPoint(x: offset(target.minX, target.maxX, visible.minX, visible.width),
                             y: offset(target.minY, target.maxY, visible.minY, visible.height))
        guard origin != visible.origin else { return }
        scroll(to: origin)
        settledOffset = visible.origin
        refreshVisible()
    }

    private func scroll(to point: CGPoint) {
        let most = CGPoint(x: max(0, layout.contentSize.width - visible.width), y: max(0, layout.contentSize.height - visible.height))
        visible.origin = CGPoint(x: min(max(0, point.x), most.x), y: min(max(0, point.y), most.y))
        position.scrollTo(point: visible.origin)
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
