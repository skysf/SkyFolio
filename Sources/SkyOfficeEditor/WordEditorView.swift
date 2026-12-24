import SkyFolioTheme
import SkyWord
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#endif

/// 三端共用的 Word 编辑界面：工具栏加页面。Mac、iPad 工具栏在上面，iPhone 在底部，挨着键盘。
/// 选图片用各端自己的面板，标题、保存和错误提示也由宿主放。
public struct WordEditorView: View {
    let editor: WordEditor
    let chooseImage: () -> Void
    @State private var width: CGFloat = 0

    public init(editor: WordEditor, chooseImage: @escaping () -> Void) {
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
            WordPageView(editor: editor).accessibilityIdentifier("word-page")
            if barAtBottom {
                FolioTheme.rule.color.frame(height: 0.5)
                bar
            }
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }

    private var bar: some View { WordEditorBar(editor: editor, chooseImage: chooseImage) }

    /// 改不了的原因、刚才没做成的事、修订开着的提醒。
    @ViewBuilder private var notice: some View {
        let session = editor.session
        if let text = session.file.lock?.message ?? session.problem
            ?? (session.file.tracksChanges ? String(localized: "This document tracks changes in Word. Edits made here are saved without being marked as changes.") : nil) {
            Label(text, systemImage: session.file.lock == nil ? "info.circle" : "lock")
                .font(.callout)
                .foregroundStyle(FolioTheme.secondaryInk.color)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(FolioTheme.paper.color)
                .accessibilityIdentifier("word-notice")
        }
    }
}

#if os(macOS)
private struct WordPageView: NSViewRepresentable {
    let editor: WordEditor

    func makeNSView(context: Context) -> EditorWebView {
        let view = editor.page.view
        let session = editor.session
        view.extraMenuItems = { [weak session] in
            guard let session, session.canEdit, session.format.isInTable else { return [] }
            return WordTableMenu.items.map { entry in
                guard let entry else { return .separator() }
                return ActionItem(entry.title) { WordTableMenu.apply(entry.change, title: entry.title, to: session) }
            }
        }
        return view
    }

    func updateNSView(_ view: EditorWebView, context: Context) {}

    private final class ActionItem: NSMenuItem {
        private let run: () -> Void
        init(_ title: String, _ run: @escaping () -> Void) {
            self.run = run
            super.init(title: title, action: #selector(choose), keyEquivalent: "")
            target = self
        }
        required init(coder: NSCoder) { fatalError("not used") }
        @objc private func choose() { run() }
    }
}
#else
private struct WordPageView: UIViewRepresentable {
    let editor: WordEditor
    func makeUIView(context: Context) -> EditorWebView { editor.page.view }
    func updateUIView(_ view: EditorWebView, context: Context) {}
}
#endif
