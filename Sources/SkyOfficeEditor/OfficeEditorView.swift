import SkyFolioTheme
import SkySlides
import SkyWord
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#endif

/// 三端共用的 Word、PPT 编辑界面：工具栏加页面。Mac、iPad 工具栏在上面，iPhone 在底部，挨着键盘。
/// 选图片用各端自己的面板，标题、保存和错误提示也由宿主放。
public struct OfficeEditorView<File: OfficeFile>: View {
    let editor: OfficeEditor<File>
    let chooseImage: () -> Void
    @State private var width: CGFloat = 0

    public init(editor: OfficeEditor<File>, chooseImage: @escaping () -> Void) {
        self.editor = editor
        self.chooseImage = chooseImage
    }

    private var barAtBottom: Bool {
        #if os(iOS)
        width < 600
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
            notice
            PageView(page: editor.page, session: editor.session).accessibilityIdentifier("\(File.tag)-page")
            if barAtBottom {
                FolioTheme.rule.color.frame(height: 0.5)
                bar
            }
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }

    private var bar: some View { OfficeEditorBar(editor: editor, chooseImage: chooseImage) }

    /// 改不了的原因、刚才没做成的事、修订开着的提醒。
    @ViewBuilder private var notice: some View {
        let session = editor.session
        if let text = session.file.lockMessage ?? session.problem ?? session.file.notice {
            Label(text, systemImage: session.file.lockMessage == nil ? "info.circle" : "lock")
                .font(.callout)
                .foregroundStyle(FolioTheme.secondaryInk.color)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(FolioTheme.paper.color)
                .accessibilityIdentifier("\(File.tag)-notice")
        }
    }
}

#if os(macOS)
private struct PageView<File: OfficeFile>: NSViewRepresentable {
    let page: EditorPage
    let session: EditSession<File>

    func makeNSView(context: Context) -> EditorWebView {
        let view = page.view
        let session = session
        view.extraMenuItems = { [weak session] in
            guard let session, session.canEdit, session.format.isInTable else { return [] }
            return TableMenu<File>.items.map { entry in
                guard let entry else { return .separator() }
                return EditorMenuItem(entry.title) { TableMenu<File>.apply(entry.change, title: entry.title, to: session) }
            }
        }
        return view
    }

    func updateNSView(_ view: EditorWebView, context: Context) {}
}

/// 右键菜单里的一项。
private final class EditorMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func choose() { run() }
}
#else
private struct PageView<File: OfficeFile>: UIViewRepresentable {
    let page: EditorPage
    let session: EditSession<File>
    func makeUIView(context: Context) -> EditorWebView { page.view }
    func updateUIView(_ view: EditorWebView, context: Context) {}
}
#endif
