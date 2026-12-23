import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 多页滚动画布。只建看得见的页，位置由 PDFCanvasLayout 算好。
struct PDFCanvasView: View {
    let session: PDFEditSession
    @Environment(\.displayScale) private var displayScale
    @State private var pinchStart: CGFloat?

    private var canvas: PDFCanvasModel { session.canvas }

    var body: some View {
        @Bindable var canvas = session.canvas
        ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                Color.clear
                    .frame(width: canvas.layout.contentSize.width, height: canvas.layout.contentSize.height)
                    .contentShape(Rectangle())
                    .onTapGesture { session.selection = nil }
                ForEach(canvas.visiblePages, id: \.self) { page in
                    let frame = canvas.layout.frame(of: page)
                    PDFPageView(session: session, page: page, zoom: canvas.zoom)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
        .scrollPosition($canvas.position)
        .onScrollGeometryChange(for: CGRect.self) { $0.visibleRect } action: { _, rect in canvas.scrolled(to: rect) }
        .simultaneousGesture(magnify)
        .background(FolioTheme.header.color)
        .accessibilityIdentifier("pdf-canvas")
        .onAppear {
            canvas.displayScale = displayScale
            if session.page != canvas.trackedPage { canvas.show(page: session.page) }
        }
        .onChange(of: displayScale) { canvas.displayScale = displayScale }
        .onChange(of: session.page) { _, page in
            if page != canvas.trackedPage { canvas.show(page: page) }
        }
        .onChange(of: session.editing?.id) { revealEditing() }
        // 键盘弹出来以后画布变矮，正在改的文字框要还看得见。
        .onGeometryChange(for: CGSize.self, of: \.size) { _ in revealEditing() }
    }

    private func revealEditing() {
        guard let editing = session.editing, let markup = session.markups.first(where: { $0.id == editing.id }) else { return }
        // 键盘带来的新高度要等这一轮排版以后才报给画布。
        Task { @MainActor in canvas.reveal(session.displayed(markup).frame, on: markup.page) }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in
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
                ForEach(session.canvas.tiles.filter { $0.page == page }, id: \.self) { tile in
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
                PDFMarkupView(session: session, markup: session.displayed(markup), zoom: zoom)
            }
            if let selected = session.selectedMarkup, selected.page == page {
                PDFResizeHandle(session: session, markup: selected, zoom: zoom)
            }
        }
        .task {
            if session.renderer.cachedPage(page) == nil { small = await session.renderer.page(page) }
        }
    }

    private func tapped() {
        session.selection = nil
        session.canvas.adopt(page: page)
        session.page = page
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
