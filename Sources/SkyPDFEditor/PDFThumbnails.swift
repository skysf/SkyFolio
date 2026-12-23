import SkyFolioTheme
import SwiftUI

/// 页面缩略图。宽窗口在侧边排一列；手机上弹出来排成格子，点一页就跳过去。
struct PDFThumbnails: View {
    let session: PDFEditSession
    let canvas: PDFCanvasModel
    /// 手机的格子排法。
    var grid = false
    var chosen: () -> Void = {}

    var body: some View {
        let marked = Set(session.markups.map(\.page))
        ScrollViewReader { scroll in
            ScrollView {
                if grid {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 14)], spacing: 16) { pages(marked) }.padding(16)
                } else {
                    LazyVStack(spacing: 12) { pages(marked) }.padding(12)
                }
            }
            .onAppear { scroll.scrollTo(canvas.page, anchor: .center) }
            .onChange(of: canvas.page) { _, page in scroll.scrollTo(page) }
        }
        .background(FolioTheme.paper.color)
        .accessibilityIdentifier("pdf-thumbnails")
    }

    private func pages(_ marked: Set<Int>) -> some View {
        ForEach(session.pageSizes.indices, id: \.self) { page in
            Button {
                session.activate(canvas)
                session.finishEditing()
                // 已经是当前页也滚回页首。
                canvas.show(page: page)
                session.page = page
                chosen()
            } label: {
                PDFThumbnail(session: session, page: page, current: page == canvas.page, marked: marked.contains(page))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Page \(page + 1)"))
            .accessibilityAddTraits(page == canvas.page ? .isSelected : [])
            .accessibilityIdentifier("pdf-thumbnail-\(page + 1)")
            .id(page)
        }
    }
}

private struct PDFThumbnail: View {
    let session: PDFEditSession
    let page: Int
    let current: Bool
    let marked: Bool
    @State private var image: CGImage?

    var body: some View {
        let size = session.pageSizes[page]
        VStack(spacing: 5) {
            ZStack {
                Color.white
                if let image = session.renderer.cachedPage(page) ?? image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                }
            }
            // 横幅、长卷这类极端比例也只占一格。
            .aspectRatio(min(max(size.width / max(size.height, 1), 0.5), 2), contentMode: .fit)
            .overlay {
                Rectangle().strokeBorder(current ? FolioTheme.accent.color : FolioTheme.rule.color, lineWidth: current ? 2 : 0.5)
            }
            HStack(spacing: 4) {
                Text("\(page + 1)").font(.caption.monospacedDigit().weight(current ? .semibold : .regular))
                    .foregroundStyle(current ? FolioTheme.ink.color : FolioTheme.secondaryInk.color)
                if marked { Circle().fill(FolioTheme.accent.color).frame(width: 5, height: 5) }
            }
        }
        .contentShape(Rectangle())
        .task { if session.renderer.cachedPage(page) == nil { image = await session.renderer.page(page) } }
    }
}
