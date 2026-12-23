import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 改字的输入框，停在画布下面；页面上同时用导出的排版显示结果，打字时看到的换行就是导出的换行。
/// 不在页面上直接放文本框：系统文本框的字距随字号变，放大以后换行会和导出对不上。
struct PDFTextPanel: View {
    let session: PDFEditSession
    /// 在改哪个文字框。由外面定下来，不从会话里现取：打完字的那一刻会话里已经没有了，面板还没拿走，
    /// 这时换编号会再造一个空的输入框，把刚收起来的键盘又叫出来（2026-12-24 iPhone 录屏抓到）。
    let id: UUID
    /// 只有一行高。
    var isShort = false

    var body: some View {
        HStack(alignment: isShort ? .center : .bottom, spacing: 10) {
            PDFTextInput(text: Binding(get: { session.editing?.string ?? "" }, set: { session.setEditingText($0) }),
                         isWanted: { session.editing?.id == id }, done: { session.finishEditing() })
                .frame(height: isShort ? 38 : 74)
                .background(FolioTheme.paper.color, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(FolioTheme.rule.color) }
            Button(String(localized: "Done")) { session.finishEditing() }
                .modifier(PDFProminentButton())
                #if os(iOS)
                .controlSize(isShort ? .regular : .large)
                #endif
                .accessibilityIdentifier("pdf-text-done")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, isShort ? 5 : 10)
        .background(FolioTheme.header.color)
        .overlay(alignment: .top) { FolioTheme.rule.color.frame(height: 0.5) }
    }
}

#if os(macOS)
import AppKit
import Combine

private struct PDFTextInput: NSViewRepresentable {
    @Binding var text: String
    /// 还要不要这个输入框。晚到的要键盘不能作数。
    let isWanted: () -> Bool
    let done: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PDFTypingView.scrollableTextView()
        scroll.drawsBackground = false
        guard let view = scroll.documentView as? PDFTypingView else { return scroll }
        view.isWanted = isWanted
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.drawsBackground = false
        view.font = .systemFont(ofSize: 14)
        view.textColor = .textColor
        view.textContainerInset = NSSize(width: 6, height: 7)
        view.delegate = context.coordinator
        view.string = text
        view.setAccessibilityIdentifier("pdf-text-editor")
        context.coordinator.watch(view)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView, view.string != text, !view.hasMarkedText() else { return }
        view.string = text
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PDFTextInput?
        /// 打字的撤销单独放：混进文档的撤销栈，输入框没了以后 ⌘Z 还会去撤那几个字。
        private let typing = UndoManager()
        private var undone: AnyCancellable?

        /// 撤销、重做改了字，NSTextView 不一定通知代理（2026-12-24 自检实测没有），页面上会还是旧的字。
        func watch(_ view: NSTextView) {
            let events = [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange]
            undone = Publishers.MergeMany(events.map { NotificationCenter.default.publisher(for: $0, object: typing) })
                .sink { [weak self, weak view] _ in MainActor.assumeIsolated { if let view { self?.parent?.text = view.string } } }
        }

        func undoManager(for view: NSTextView) -> UndoManager? { typing }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent?.text = view.string
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            parent?.done()
            return true
        }
    }
}

/// 一放进窗口就能打字，而且全选着：新文字框里的占位字直接被替换掉。
private final class PDFTypingView: NSTextView {
    var isWanted: () -> Bool = { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 这时窗口还在摆视图，等它摆完再要键盘。
        Task { @MainActor [weak self] in
            guard let self, isWanted(), let window, window.firstResponder !== self else { return }
            window.makeFirstResponder(self)
            selectAll(nil)
        }
    }
}
#else
import UIKit

private struct PDFTextInput: UIViewRepresentable {
    @Binding var text: String
    /// 还要不要这个输入框。晚到的要键盘不能作数。
    let isWanted: () -> Bool
    let done: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = PDFTypingView()
        view.isWanted = isWanted
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.delegate = context.coordinator
        view.text = text
        view.accessibilityIdentifier = "pdf-text-editor"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        guard view.text != text, view.markedTextRange == nil else { return }
        view.text = text
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PDFTextInput?

        func textViewDidChange(_ view: UITextView) { parent?.text = view.text }
    }
}

/// 一放进窗口就弹键盘，而且全选着：新文字框里的占位字直接被替换掉。
private final class PDFTypingView: UITextView {
    var isWanted: () -> Bool = { false }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // 这时窗口还在摆视图，等它摆完再要键盘。
        Task { @MainActor [weak self] in
            guard let self, isWanted(), window != nil, !isFirstResponder else { return }
            becomeFirstResponder()
            selectAll(nil)
        }
    }
}
#endif
