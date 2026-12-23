import SkyFolioTheme
import SkyPDF
import SwiftUI

/// 改字的输入框，停在画布下面；页面上同时用导出的排版显示结果，打字时看到的换行就是导出的换行。
/// 不在页面上直接放文本框：系统文本框的字距随字号变，放大以后换行会和导出对不上。
struct PDFTextPanel: View {
    let session: PDFEditSession

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            PDFTextInput(text: Binding(get: { session.editing?.string ?? "" }, set: { session.setEditingText($0) }),
                         done: { session.finishEditing() })
                // 换一个文字框就换一个输入框，重新全选，也不会把上一个的撤销带过来。
                .id(session.editing?.id)
                .frame(height: 74)
                .background(FolioTheme.paper.color, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(FolioTheme.rule.color) }
            Button(String(localized: "Done")) { session.finishEditing() }
                .buttonStyle(.borderedProminent)
                .tint(FolioTheme.accent.color)
                #if os(iOS)
                .controlSize(.large)
                #endif
                .accessibilityIdentifier("pdf-text-done")
        }
        .padding(10)
        .background(FolioTheme.header.color)
        .overlay(alignment: .top) { FolioTheme.rule.color.frame(height: 0.5) }
    }
}

#if os(macOS)
import AppKit

private struct PDFTextInput: NSViewRepresentable {
    @Binding var text: String
    let done: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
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
        context.coordinator.focus(view)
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

        /// 出现就能打字，而且全选着：新文字框里的占位字直接被替换掉。
        func focus(_ view: NSTextView) {
            Task { @MainActor in
                guard let window = view.window else { return }
                window.makeFirstResponder(view)
                view.selectAll(nil)
            }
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
#else
import UIKit

private struct PDFTextInput: UIViewRepresentable {
    @Binding var text: String
    let done: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.delegate = context.coordinator
        view.text = text
        view.accessibilityIdentifier = "pdf-text-editor"
        context.coordinator.focus(view)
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

        /// 出现就弹键盘，而且全选着：新文字框里的占位字直接被替换掉。
        func focus(_ view: UITextView) {
            Task { @MainActor in
                guard view.window != nil else { return }
                view.becomeFirstResponder()
                view.selectAll(nil)
            }
        }

        func textViewDidChange(_ view: UITextView) { parent?.text = view.text }
    }
}
#endif
