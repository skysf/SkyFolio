import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 画布上的一项标注：点一下选中，双击改字，拖动搬走。
struct PDFMarkupView: View {
    let session: PDFEditSession
    let canvas: PDFCanvasModel
    /// 现在该显示的样子（拖到一半、正在输入都算上）。
    let markup: PDFMarkup
    let zoom: CGFloat
    @GestureState private var dragging = false

    private var selected: Bool { session.selection == markup.id }
    private var size: CGSize { CGSize(width: markup.frame.width * zoom, height: markup.frame.height * zoom) }

    var body: some View {
        content
            .frame(width: size.width, height: size.height)
            .overlay {
                if selected { Rectangle().stroke(FolioTheme.accent.color, lineWidth: 1.5).padding(-1) }
            }
            .contentShape(PDFTouchArea())
            // 单击不等双击超时：点下去马上选中，再点一下才进入输入。拖动也不等双击：写成先后关系的话，
            // 点选以后紧接着拖，机器一忙就整个拖不动（2026-12-24 在慢核上每次都能复现）。
            .gesture(drag, isEnabled: canDrag)
            .simultaneousGesture(TapGesture(count: 2).onEnded { session.beginEditing(markup.id) })
            .simultaneousGesture(TapGesture().onEnded { select() })
            .onChange(of: dragging) { _, now in if !now { session.preview = nil } }
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { select() }
            .accessibilityIdentifier(isText ? "pdf-markup-text" : "pdf-markup-image")
            .offset(x: markup.frame.minX * zoom, y: markup.frame.minY * zoom)
    }

    private var isText: Bool { if case .text = markup.content { true } else { false } }

    private var label: String {
        if case .text(let text) = markup.content { text.string } else { String(localized: "Image") }
    }

    @ViewBuilder private var content: some View {
        switch markup.content {
        case .text(let text): PDFMarkupTextImage(text: text, width: markup.frame.width, zoom: zoom)
        case .image(let data): PDFMarkupPicture(images: session.images, id: markup.id, data: data)
        }
    }

    /// 触屏上没选中的先不能拖：手指划过标注时用户多半是想滚动页面，不能顺手把它搬走。
    private var canDrag: Bool {
        guard !session.isLocked else { return false }
        #if os(iOS)
        return selected
        #else
        return true
        #endif
    }

    private func select() {
        canvas.adopt(page: markup.page)
        session.activate(canvas)
        session.selection = markup.id
    }

    private var drag: some Gesture {
        // 坐标取画布的：标注自己在跟着手指走，用它自己的坐标会抖。
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { value in
                if !selected || session.canvas !== canvas { select() }
                guard let start = session.markups.first(where: { $0.id == markup.id }) else { return }
                session.preview = PDFMarkupGeometry.moved(start, by: value.translation.divided(by: zoom), in: session.pageSizes[start.page])
            }
            .onEnded { value in session.move(markup.id, by: value.translation.divided(by: zoom)) }
    }
}

/// 选中以后右下角（图片）或右边（文字）的手柄。单独画在所有标注上面，不会被别的标注挡住点不到。
struct PDFResizeHandle: View {
    let session: PDFEditSession
    let canvas: PDFCanvasModel
    let markup: PDFMarkup
    let zoom: CGFloat
    @GestureState private var dragging = false

    #if os(iOS)
    private static let reach: CGFloat = 44, dot: CGFloat = 16
    #else
    private static let reach: CGFloat = 22, dot: CGFloat = 11
    #endif

    private var isText: Bool { if case .text = markup.content { true } else { false } }

    var body: some View {
        let frame = session.displayed(markup).frame
        // 触点往外让一点：标注很小时，手柄不会把整个标注盖住，还能按住它搬动。
        let shift = (Self.reach - Self.dot) / 3
        let center = CGPoint(x: frame.maxX * zoom, y: (isText ? frame.midY : frame.maxY) * zoom)
        ZStack {
            Color.clear
            Group {
                if isText { Capsule().fill(FolioTheme.accent.color).frame(width: Self.dot * 0.75, height: Self.dot * 1.6) }
                else { Circle().fill(FolioTheme.accent.color).frame(width: Self.dot, height: Self.dot) }
            }
            .overlay { Group { if isText { Capsule().stroke(.white, lineWidth: 1.5) } else { Circle().stroke(.white, lineWidth: 1.5) } } }
            .offset(x: -shift, y: isText ? 0 : -shift)
        }
        .frame(width: Self.reach, height: Self.reach)
        .contentShape(Rectangle())
        .gesture(drag, isEnabled: !session.isLocked)
        .onChange(of: dragging) { _, now in if !now { session.preview = nil } }
        .accessibilityElement()
        .accessibilityLabel(String(localized: "Resize"))
        .accessibilityIdentifier("pdf-resize")
        .offset(x: center.x - Self.reach / 2 + shift, y: center.y - Self.reach / 2 + (isText ? 0 : shift))
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { value in
                canvas.adopt(page: markup.page)
                session.activate(canvas)
                session.preview = PDFMarkupGeometry.resized(markup, by: value.translation.divided(by: zoom), in: session.pageSizes[markup.page])
            }
            .onEnded { value in session.resize(markup.id, by: value.translation.divided(by: zoom)) }
    }
}

/// 太小的标注在触屏上也要点得中：不足 44 点的方向往外扩。
private struct PDFTouchArea: Shape {
    func path(in rect: CGRect) -> Path {
        #if os(iOS)
        let least: CGFloat = 44
        #else
        let least: CGFloat = 12
        #endif
        return Path(rect.insetBy(dx: min(0, (rect.width - least) / 2), dy: min(0, (rect.height - least) / 2)))
    }
}

/// 文字用导出的同一份排版画，屏幕上在哪里换行，导出就在哪里换行。
private struct PDFMarkupTextImage: View {
    let text: PDFMarkupText
    let width: CGFloat
    let zoom: CGFloat
    /// 有些字形会伸出文字框一点（斜的、带大尾巴的），画布比框大一圈，不把它们切掉。导出时也不切。
    private static let margin: CGFloat = 12

    var body: some View {
        Canvas { context, _ in
            context.withCGContext { cg in
                cg.scaleBy(x: zoom, y: zoom)
                PDFTextLayout.draw(text, in: CGRect(x: Self.margin, y: Self.margin, width: width, height: 0), context: cg)
            }
        }
        .padding(-Self.margin * zoom)
    }
}

private struct PDFMarkupPicture: View {
    let images: PDFImageCache
    let id: UUID
    let data: Data
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image = images.cached(id) ?? image {
                Image(decorative: image, scale: 1).resizable().interpolation(.high)
            } else {
                FolioTheme.rule.color.opacity(0.3)
            }
        }
        .task(id: id) { if images.cached(id) == nil { image = await images.image(id, data: data) } }
    }
}

private extension CGSize {
    func divided(by zoom: CGFloat) -> CGSize { CGSize(width: width / zoom, height: height / zoom) }
}
