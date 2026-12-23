import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 多页滚动画布。只建看得见的页，位置由 PDFCanvasLayout 算好。
struct PDFCanvasView: View {
    let session: PDFEditSession
    let canvas: PDFCanvasModel
    @Environment(\.displayScale) private var displayScale
    @State private var pinchStart: CGFloat?
    @State private var position = ScrollPosition(edge: .top)

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                Color.clear
                    .frame(width: canvas.layout.contentSize.width, height: canvas.layout.contentSize.height)
                    .contentShape(Rectangle())
                    .onTapGesture { session.selection = nil }
                ForEach(canvas.visiblePages, id: \.self) { page in
                    let frame = canvas.layout.frame(of: page)
                    PDFPageView(session: session, canvas: canvas, page: page, zoom: canvas.zoom)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
        .scrollPosition($position)
        .onChange(of: canvas.request, initial: true) { _, request in
            // 到了就松手，不留着目标（见 PDFCanvasModel.request）。
            if let request {
                // 和上次一模一样的目标，滚动容器当作没变，不会再滚：差开百分之一个点，看不出来，但算新的一次。
                var point = request.point
                if position.point == point { point.y += point.y >= 0.01 ? -0.01 : 0.01 }
                position.scrollTo(point: point)
            } else { position = ScrollPosition() }
        }
        .onScrollGeometryChange(for: Report.self) { Report($0) } action: { _, report in
            canvas.scrolled(to: report.visible, content: report.content)
        }
        .onScrollPhaseChange { _, phase in
            if phase == .tracking || phase == .interacting || phase == .decelerating { canvas.userScrolls() }
        }
        .simultaneousGesture(magnify)
        .background(FolioTheme.header.color)
        .accessibilityIdentifier("pdf-canvas")
        .onAppear { canvas.displayScale = displayScale }
        #if os(macOS)
        .onAppear { canvas.barWidth = Self.barWidth }
        .onReceive(NotificationCenter.default.publisher(for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in
            canvas.barWidth = Self.barWidth
        }
        #endif
        .onChange(of: displayScale) { canvas.displayScale = displayScale }
    }

    #if os(macOS)
    private static var barWidth: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }
    #endif

    private struct Report: Equatable {
        let visible: CGRect, content: CGSize

        init(_ geometry: ScrollGeometry) {
            // visibleRect 连伸进安全区（底部横条）的那一截也算在里面，那里看不见。
            let rect = geometry.visibleRect, insets = geometry.contentInsets
            visible = CGRect(x: rect.minX + insets.leading, y: rect.minY + insets.top,
                             width: rect.width - insets.leading - insets.trailing, height: rect.height - insets.top - insets.bottom)
            content = geometry.contentSize
        }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if pinchStart == nil { session.activate(canvas) }
                let start = pinchStart ?? canvas.zoom
                pinchStart = start
                canvas.setZoom(start * value.magnification, at: CGPoint(x: value.startAnchor.x, y: value.startAnchor.y))
            }
            .onEnded { _ in pinchStart = nil }
    }
}

/// 一页：白底、整页小图、清晰的瓦片，上面是标注。
private struct PDFPageView: View {
    let session: PDFEditSession
    let canvas: PDFCanvasModel
    let page: Int
    let zoom: CGFloat
    @State private var small: CGImage?

    var body: some View {
        ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                Color.white
                if let image = session.renderer.cachedPage(page) ?? small {
                    Image(decorative: image, scale: 1).resizable()
                }
                ForEach(canvas.tiles.filter { $0.page == page }, id: \.self) { tile in
                    PDFTileView(renderer: session.renderer, tile: tile, zoom: zoom)
                }
            }
            .clipped()
            .overlay { Rectangle().strokeBorder(FolioTheme.rule.color, lineWidth: 0.5) }
            .contentShape(Rectangle())
            .onTapGesture { tapped() }
            .accessibilityElement()
            .accessibilityLabel(String(localized: "Page \(page + 1)"))
            .accessibilityIdentifier("pdf-page-\(page + 1)")

            ForEach(session.markups.filter { $0.page == page }) { markup in
                PDFMarkupView(session: session, canvas: canvas, markup: session.displayed(markup), zoom: zoom)
            }
            if let selected = session.selectedMarkup, selected.page == page {
                PDFResizeHandle(session: session, canvas: canvas, markup: selected, zoom: zoom)
            }
        }
        .task {
            if session.renderer.cachedPage(page) == nil { small = await session.renderer.page(page) }
        }
    }

    private func tapped() {
        canvas.adopt(page: page)
        session.activate(canvas)
        session.selection = nil
    }
}

private struct PDFTileView: View {
    let renderer: PDFPageRenderer
    let tile: PDFTile
    let zoom: CGFloat
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image = renderer.cached(tile) ?? image {
                Image(decorative: image, scale: 1).resizable()
            }
        }
        .frame(width: tile.frame.width * zoom, height: tile.frame.height * zoom)
        .offset(x: tile.frame.minX * zoom, y: tile.frame.minY * zoom)
        .allowsHitTesting(false)
        .task { if renderer.cached(tile) == nil { image = await renderer.image(tile) } }
    }
}
