import SkyDocumentPreview
import SkyMarkdown
import SkySheetFiles
import SwiftUI
import UIKit
import WebKit

struct MobileMarkdownEditor: View {
    private enum Mode: Int, CaseIterable {
        case preview, source, split

        var title: String {
            switch self {
            case .preview: String(localized: "Preview")
            case .source: String(localized: "Source")
            case .split: String(localized: "Split")
            }
        }
    }

    let document: MobileMarkdown
    let open: (URL) -> Void
    let close: () -> Void
    @State private var mode: Mode = .preview
    @State private var showConflict = false
    @State private var showClose = false
    @State private var showRecovery = false
    @State private var showHistory = false
    @State private var scroll = MobileMarkdownScroll()
    @State private var versions: [WorkbookHistory.Version] = []
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker(String(localized: "Markdown View"), selection: $mode) {
                    ForEach(Mode.allCases, id: \.rawValue) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("markdown-mode")
                if mode == .preview {
                    Button(String(localized: "Edit")) { mode = .source }
                        .accessibilityIdentifier("edit-markdown")
                }
            }
            .padding(8)
            if let problem = document.problem {
                HStack {
                    Text(problem).font(.footnote)
                    Spacer()
                    if document.conflict != nil {
                        Button(String(localized: "Resolve…")) { showConflict = true }
                    } else if document.hasPendingEdits && !document.saving {
                        Button(String(localized: "Retry Save")) { Task { _ = await document.finish() } }
                    }
                }
                .padding(8)
            }
            if let copy = document.copyURL {
                ShareLink(item: copy) { Label(String(localized: "Share Saved Copy"), systemImage: "square.and.arrow.up") }
                    .padding(6)
            }
            if mode == .source {
                source
            } else if mode == .preview {
                preview
            } else if width == .regular {
                HStack(spacing: 0) { source; Divider(); preview }
            } else {
                VStack(spacing: 0) { source; Divider(); preview }
            }
        }
        .navigationTitle(document.access.url.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "Close")) { requestClose() }.accessibilityIdentifier("close-document")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if mode != .preview {
                    Button(String(localized: "Undo"), systemImage: "arrow.uturn.backward") { document.undo() }
                        .disabled(!document.canUndo || document.inputInProgress)
                    Button(String(localized: "Redo"), systemImage: "arrow.uturn.forward") { document.redo() }
                        .disabled(!document.canRedo || document.inputInProgress)
                }
                Button(String(localized: "Version History"), systemImage: "clock.arrow.circlepath") {
                    versions = document.versions()
                    showHistory = true
                }
                .disabled(document.inputInProgress)
            }
        }
        .onAppear {
            showRecovery = document.recovery != nil
            Task { await document.resumeMonitoring() }
        }
        .onChange(of: mode) { _, mode in scroll.sync = mode == .split }
        .onDisappear {
            scroll.finishInput()
            document.pauseMonitoring()
            document.saveInBackground()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                scroll.finishInput()
                document.pauseMonitoring()
                document.saveInBackground()
            }
            if phase == .active { Task { await document.resumeMonitoring() } }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { break }
                document.recoverIfNeeded()
            }
        }
        .confirmationDialog(String(localized: "Another app changed this file"), isPresented: $showConflict, titleVisibility: .visible) {
            Button(String(localized: "Save a Copy")) { saveCopy() }
            if document.conflict?.mayOverwrite == true {
                Button(String(localized: "Overwrite"), role: .destructive) { Task { await document.overwrite() } }
            }
            Button(String(localized: "Reload"), role: .destructive) { Task { await document.reload(discarding: true) } }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .confirmationDialog(String(localized: "This document has unsaved changes"), isPresented: $showClose, titleVisibility: .visible) {
            Button(String(localized: "Keep Recovery Copy and Close")) {
                do { try document.writeRecovery(); close() }
                catch { document.problem = error.localizedDescription }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .confirmationDialog(String(localized: "Restore Unsaved Markdown Changes?"), isPresented: $showRecovery, titleVisibility: .visible) {
            Button(String(localized: "Restore a Copy")) {
                Task {
                    do { if let copy = try await document.openRecoveryCopy() { open(copy) } }
                    catch { document.problem = error.localizedDescription }
                }
            }
            Button(String(localized: "Discard"), role: .destructive) { document.discardRecovery() }
            Button(String(localized: "Not Now"), role: .cancel) { document.deferRecovery() }
        }
        .sheet(isPresented: $showHistory) {
            NavigationStack {
                List {
                    if versions.isEmpty { Text(String(localized: "Versions appear here as you edit this document.")) }
                    ForEach(versions) { version in
                        Button {
                            document.restore(version)
                            showHistory = false
                        } label: {
                            VStack(alignment: .leading) {
                                Text(version.title)
                                Text(version.date.formatted(date: .abbreviated, time: .standard)).font(.footnote)
                            }
                        }
                    }
                }
                .navigationTitle(String(localized: "Version History"))
                .toolbar { Button(String(localized: "Done")) { showHistory = false } }
            }
        }
    }

    private var source: some View {
        MobileMarkdownSource(document: document, scroll: scroll)
            .accessibilityIdentifier("markdown-source")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var preview: some View {
        MobileMarkdownPreview(document: document, scroll: scroll, open: { url in
            Task {
                if await document.finish() { open(url) } else { showClose = true }
            }
        })
        .accessibilityIdentifier("markdown-preview")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func saveCopy() {
        Task {
            do { try await document.saveLocalCopy() }
            catch { document.problem = error.localizedDescription }
        }
    }

    private func requestClose() {
        scroll.finishInput()
        Task {
            if await document.finish() { close() } else { showClose = true }
        }
    }
}

private struct MobileMarkdownPreview: UIViewRepresentable {
    let document: MobileMarkdown
    let scroll: MobileMarkdownScroll
    let open: (URL) -> Void

    @MainActor
    final class Coordinator {
        let preview: MarkdownPreview
        var revision: Int?
        init(open: @escaping (URL) -> Void) { preview = MarkdownPreview(openDocument: open) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(open: open) }
    func makeUIView(context: Context) -> WKWebView {
        let preview = context.coordinator.preview
        scroll.preview = preview
        preview.onVisibleBlock = { [weak scroll] id in scroll?.previewMoved(to: id) }
        return preview.view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let state = context.coordinator
        guard state.revision != document.previewRevision else { return }
        state.revision = document.previewRevision
        scroll.update(document)
        if let content = document.preview {
            state.preview.load(content, from: document.access.url, preservingBlock: state.preview.visibleBlock)
        } else {
            state.preview.showUnavailable(from: document.access.url)
        }
    }
}

private struct MobileMarkdownSource: UIViewRepresentable {
    let document: MobileMarkdown
    let scroll: MobileMarkdownScroll

    func makeCoordinator() -> Coordinator { Coordinator(document: document, scroll: scroll) }

    func makeUIView(context: Context) -> UITextView {
        let view = MarkdownTextArea(usingTextLayoutManager: false)
        view.delegate = context.coordinator
        scroll.source = view
        view.isFindInteractionEnabled = true
        view.didUnmark = { [weak coordinator = context.coordinator, weak view] in
            if let view { coordinator?.textViewDidChange(view) }
        }
        view.font = .monospacedSystemFont(ofSize: 15, weight: .regular)
        view.backgroundColor = .systemBackground
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.autocapitalizationType = .none
        view.dataDetectorTypes = []
        view.allowsEditingTextAttributes = false
        view.lineEnding = { [weak document] in document?.source.returnKey ?? "\n" }
        view.didReplace = { [weak coordinator = context.coordinator, weak view] range, replacement in
            guard let coordinator, let view else { return }
            coordinator.document.edit(view.text, preferred: (range, replacement))
            coordinator.color(view, changed: NSRange(location: range.location, length: replacement.utf16.count))
        }
        view.accessibilityIdentifier = "markdown-source"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        guard view.markedTextRange == nil, !view.text.utf8.elementsEqual(document.source.text.utf8) else { return }
        let previous = view.selectedRange
        view.text = document.source.text
        let location = min(previous.location, view.text.utf16.count)
        view.selectedRange = NSRange(location: location, length: min(previous.length, view.text.utf16.count - location))
        context.coordinator.color(view, changed: NSRange(location: 0, length: view.text.utf16.count))
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        let document: MobileMarkdown
        private weak var scroll: MobileMarkdownScroll?
        private var proposal: (NSRange, String)?
        private static let pattern = try! NSRegularExpression(
            pattern: #"^[ \t]*(?:#{1,6}[ \t]|> |[`~]{3,}|[-+*] )|\*\*[^*\r\n]+\*\*|`[^`\r\n]+`|\[[^\]\r\n]+\]\([^\r\n)]+\)"#,
            options: [.anchorsMatchLines])

        init(document: MobileMarkdown, scroll: MobileMarkdownScroll) {
            self.document = document
            self.scroll = scroll
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) { scroll?.sourceMoved() }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if text == "\n", let view = textView as? MarkdownTextArea, view.markedTextRange == nil {
                view.replaceLiterally(range, with: view.lineEnding?() ?? "\n")
                return false
            }
            proposal = (range, text)
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            let marked = textView.markedTextRange != nil
            if !marked {
                let change = proposal
                proposal = nil
                document.edit(textView.text, preferred: change)
                let range = change.map { NSRange(location: $0.0.location, length: $0.1.utf16.count) }
                color(textView, changed: range ?? NSRange(location: 0, length: textView.text.utf16.count))
            }
            document.inputChanged(marked: marked)
        }

        func textViewDidEndEditing(_ textView: UITextView) { textViewDidChange(textView) }

        func color(_ view: UITextView, changed: NSRange) {
            let storage = view.textStorage
            let location = min(changed.location, storage.length)
            let range = storage.mutableString.lineRange(for: NSRange(location: location, length: min(changed.length, storage.length - location)))
            guard range.length > 0 else { return }
            let text = storage.mutableString.substring(with: range)
            // UIKit 的 TextKit 1 不提供 Mac 的临时颜色 API。颜色仅存在视图自己的属性串，源文件与撤销都取 OriginalText。
            storage.beginEditing()
            storage.addAttribute(.foregroundColor, value: UIColor.label, range: range)
            for result in Self.pattern.matches(in: text, range: NSRange(location: 0, length: range.length)) {
                storage.addAttribute(.foregroundColor, value: UIColor.systemIndigo,
                                     range: NSRange(location: range.location + result.range.location, length: result.range.length))
            }
            storage.endEditing()
        }
    }
}

private final class MarkdownTextArea: UITextView {
    var lineEnding: (() -> String)?
    var didUnmark: (() -> Void)?
    var didReplace: ((NSRange, String) -> Void)?
    override var undoManager: UndoManager? { nil }

    override func unmarkText() {
        super.unmarkText()
        didUnmark?()
    }

    override func paste(_ sender: Any?) {
        guard markedTextRange == nil, isEditable, let text = UIPasteboard.general.string else { return }
        replaceLiterally(selectedRange, with: text)
    }

    func replaceLiterally(_ range: NSRange, with text: String) {
        textStorage.replaceCharacters(in: range, with: text)
        selectedRange = NSRange(location: range.location + text.utf16.count, length: 0)
        didReplace?(range, text)
    }
}

@MainActor
private final class MobileMarkdownScroll {
    weak var source: UITextView?
    weak var preview: MarkdownPreview?
    var sync = false
    private var moving = false
    private var content: MarkdownDocumentContent?
    private var lines = MarkdownLineIndex("")

    func update(_ document: MobileMarkdown) {
        content = document.preview
        lines = MarkdownLineIndex(document.source.text)
    }

    func finishInput() {
        guard let source else { return }
        if source.markedTextRange != nil { source.unmarkText() }
        source.resignFirstResponder()
    }

    func sourceMoved() {
        guard sync, !moving, let source, let preview else { return }
        let atTop = CGPoint(x: 4, y: max(0, source.contentOffset.y - source.textContainerInset.top))
        let offset = source.layoutManager.characterIndex(for: atTop, in: source.textContainer,
                                                        fractionOfDistanceBetweenInsertionPoints: nil)
        let line = lines.line(at: offset)
        let block = content?.model.blocks.last { ($0.lines?.lowerBound ?? Int.max) <= line }
        if let id = block?.id, preview.visibleBlock != id { preview.scroll(to: id) }
    }

    func previewMoved(to id: String) {
        guard sync, let source, let content, let index = content.model.index(of: id),
              let block = content.model.blocks[index].lines, let range = lines.range(of: block),
              NSMaxRange(range) <= source.textStorage.length else { return }
        moving = true
        defer { moving = false }
        let layout = source.layoutManager
        layout.ensureLayout(forCharacterRange: range)
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let frame = layout.boundingRect(forGlyphRange: glyphs, in: source.textContainer)
        let maxY = max(0, source.contentSize.height - source.bounds.height)
        source.setContentOffset(CGPoint(x: 0, y: min(frame.minY, maxY)), animated: false)
    }
}
