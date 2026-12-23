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
    @State private var width: CGFloat = 0
    /// nil 表示用户没动过，按宽窄决定。
    @State private var sidebar: Bool?
    @State private var showingPages = false

    public init(session: PDFEditSession, chooseImage: @escaping () -> Void, export: @escaping () -> Void) {
        self.session = session
        self.chooseImage = chooseImage
        self.export = export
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

    public var body: some View {
        VStack(spacing: 0) {
            if !barAtBottom {
                bar
                FolioTheme.rule.color.frame(height: 0.5)
            }
            HStack(spacing: 0) {
                if showsSidebar, !barAtBottom {
                    PDFThumbnails(session: session).frame(width: 132)
                    FolioTheme.rule.color.frame(width: 0.5)
                }
                PDFCanvasView(session: session).overlay(alignment: .topTrailing) { if isNarrow { pageNumber } }
            }
            if session.isEditingText { PDFTextPanel(session: session) }
            if barAtBottom {
                FolioTheme.rule.color.frame(height: 0.5)
                bar
            }
        }
        .background(FolioTheme.paper.color)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        .disabled(session.isLocked)
        .sheet(isPresented: $showingPages) {
            PDFThumbnails(session: session, grid: true) { showingPages = false }
                .presentationDetents([.medium, .large])
        }
    }

    /// 窄的工具栏放不下页码，浮在画布角上。
    private var pageNumber: some View {
        Text(String(localized: "\(session.page + 1) of \(session.pageSizes.count)"))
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
        PDFEditorBar(session: session, isNarrow: isNarrow, togglePages: {
            if barAtBottom { showingPages = true } else { sidebar = !showsSidebar }
        }, chooseImage: {
            session.finishEditing()
            chooseImage()
        }, export: {
            session.finishEditing()
            export()
        })
    }
}
