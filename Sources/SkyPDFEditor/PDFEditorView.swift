import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 三端共用的编辑界面：缩略图、页面画布、加文字、加图片、字号颜色、删除、撤销重做、导出。
/// 宽窗口缩略图在侧边，窄屏（iPhone）收起来，按钮放在底部拇指够得到的地方。
/// 选图片和导出要用各端自己的面板，交给宿主；标题、关闭和错误提示也由宿主放。
public struct PDFEditorView: View {
    let session: PDFEditSession
    let chooseImage: () -> Void
    let export: () -> Void

    public init(session: PDFEditSession, chooseImage: @escaping () -> Void, export: @escaping () -> Void) {
        self.session = session
        self.chooseImage = chooseImage
        self.export = export
    }

    public var body: some View {
        // 换了会话（原文件被外面改过）就整个重建：页数、纸张都可能变了，旧的滚动位置和图片都不能留。
        PDFEditorContent(session: session, chooseImage: chooseImage, export: export).id(ObjectIdentifier(session))
    }
}

private struct PDFEditorContent: View {
    let session: PDFEditSession
    let chooseImage: () -> Void
    let export: () -> Void
    @State private var canvas: PDFCanvasModel
    @State private var width: CGFloat = 0
    @State private var height: CGFloat = 0
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    /// nil 表示用户没动过，按宽窄决定。
    @State private var sidebar: Bool?
    @State private var showingPages = false

    init(session: PDFEditSession, chooseImage: @escaping () -> Void, export: @escaping () -> Void) {
        self.session = session
        self.chooseImage = chooseImage
        self.export = export
        _canvas = State(initialValue: PDFCanvasModel(pageSizes: session.pageSizes))
    }

    private var isNarrow: Bool { width < 600 }
    private var showsSidebar: Bool { sidebar ?? (width >= 700) }

    /// 手机上工具栏在底部；Mac 的窄分屏里还在上面，和别的标签一致。
    private var barAtBottom: Bool {
        #if os(iOS)
        isNarrow
        #else
        false
        #endif
    }

    private var isTyping: Bool { session.types(in: canvas) }

    /// 手机横过来打字：键盘占掉大半，剩下一百来点高。这时收起工具栏、输入框减到一行，留地方看正在改的字。
    private var isCramped: Bool {
        guard isTyping else { return false }
        #if os(iOS)
        if verticalSizeClass == .compact { return true }
        #endif
        return height > 0 && height < 240
    }

    var body: some View {
        VStack(spacing: 0) {
            if !barAtBottom, !isCramped {
                bar
                FolioTheme.rule.color.frame(height: 0.5)
            }
            HStack(spacing: 0) {
                if showsSidebar, !barAtBottom {
                    // 压在画布上面：页面排得比画布宽时，画布的内容会伸到侧边栏底下。手指点得中，可 VoiceOver 和 XCTest
                    // 按上下顺序找，会先碰到画布那一层（iPad 上报「点不到」，2026-12-24 CI）。
                    PDFThumbnails(session: session, canvas: canvas).frame(width: 132).zIndex(1)
                    FolioTheme.rule.color.frame(width: 0.5).zIndex(1)
                }
                PDFCanvasView(session: session, canvas: canvas).overlay(alignment: .topTrailing) { if isNarrow, !isTyping { pageNumber } }
            }
            if isTyping { PDFTextPanel(session: session, isShort: isCramped) }
            if barAtBottom, !isCramped {
                FolioTheme.rule.color.frame(height: 0.5)
                bar
            }
        }
        // 再放不下也只在自己的地方里裁掉，不伸出去盖住宿主的标题和关闭按钮。
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .bottom)
        .background(FolioTheme.paper.color)
        .clipped()
        .onGeometryChange(for: CGSize.self, of: \.size) { size in
            width = size.width
            height = size.height
        }
        .disabled(session.isLocked)
        .onAppear { session.attach(canvas) }
        .onDisappear { session.detach(canvas) }
        .sheet(isPresented: $showingPages) {
            PDFThumbnails(session: session, canvas: canvas, grid: true) { showingPages = false }
                .presentationDetents([.medium, .large])
        }
    }

    /// 窄的工具栏放不下页码，浮在画布角上。
    private var pageNumber: some View {
        Text(String(localized: "\(canvas.page + 1) of \(session.pageSizes.count)"))
            .font(.caption.monospacedDigit())
            .foregroundStyle(FolioTheme.ink.color)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(FolioTheme.paper.color.opacity(0.92), in: Capsule())
            .overlay { Capsule().strokeBorder(FolioTheme.rule.color, lineWidth: 0.5) }
            .padding(8)
            .allowsHitTesting(false)
            .accessibilityIdentifier("pdf-page-number")
    }

    private var bar: some View {
        PDFEditorBar(session: session, canvas: canvas, isNarrow: isNarrow, togglePages: {
            if barAtBottom { showingPages = true } else { sidebar = !showsSidebar }
        }, chooseImage: {
            session.activate(canvas)
            session.finishEditing()
            chooseImage()
        }, export: {
            session.finishEditing()
            export()
        })
    }
}
