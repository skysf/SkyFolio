import AppKit
import SkyDocs
import SkyDocumentPreview
import SkyMarkdown
import SkyText

@MainActor
final class MarkdownEditorController: NSViewController, NSTextViewDelegate {
    enum Mode: Int, CaseIterable {
        case preview, source, split

        var title: String {
            switch self {
            case .preview: String(localized: "Preview")
            case .source: String(localized: "Source")
            case .split: String(localized: "Split")
            }
        }
    }

    private(set) var mode: Mode = .preview
    private weak var document: MarkdownDocument?
    let textView: MarkdownTextView
    let preview: MarkdownPreview
    private let scroll = NSScrollView()
    private let split = NSSplitView()
    private let modes = NSSegmentedControl(labels: Mode.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let edit = NSButton(title: String(localized: "Edit"), target: nil, action: nil)
    private let saveIssue = NSButton(title: String(localized: "Resolve Save Issue…"), target: nil, action: nil)
    private let status = NSTextField(labelWithString: "")
    private let aiStatus = NSTextField(labelWithString: "")
    private let undoAI = NSButton(title: String(localized: "Undo This Round"), target: nil, action: nil)
    private let aiBanner = NSStackView()
    private let textStack = NSTextStorage()
    private var content: MarkdownDocumentContent?
    private var lines = MarkdownLineIndex("")
    private var synchronizingScroll = false
    private var assigning = false
    private var hasSourceMarks = false
    private var proposed: [(NSRange, String)]?
    private(set) var editError: String?

    init(document: MarkdownDocument) {
        self.document = document
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textStack.addLayoutManager(layout)
        layout.addTextContainer(container)
        container.widthTracksTextView = true
        textView = MarkdownTextView(frame: .zero, textContainer: container)
        preview = MarkdownPreview { url in
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                if let error { NSApp.presentError(error) }
            }
        }
        super.init(nibName: nil, bundle: nil)
        textView.configure()
        textView.delegate = self
        textView.lineEnding = { [weak document] in document?.source?.returnKey ?? "\n" }
        textView.didUnmark = { [weak self] in
            self?.commitText()
            self?.document?.scheduleReload()
        }
        textView.documentUndo = { [weak document] in document?.undoManager }
        textView.resignCommit = { [weak self] in self?.commitText() }
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(sourceScrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        preview.onVisibleBlock = { [weak self] block in
            guard let self, mode == .split else { return }
            scrollToBlock(block, select: false)
        }
        split.isVertical = true
        split.dividerStyle = .thin
        modes.target = self
        modes.action = #selector(changeMode(_:))
        edit.target = self
        edit.action = #selector(editSource(_:))
        saveIssue.target = self
        saveIssue.action = #selector(resolveSave(_:))
        saveIssue.isHidden = true
        status.isHidden = true
        undoAI.target = self
        undoAI.action = #selector(undoRound(_:))
        aiBanner.orientation = .horizontal
        aiBanner.spacing = 10
        aiBanner.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        aiBanner.addArrangedSubview(aiStatus)
        aiBanner.addArrangedSubview(undoAI)
        aiBanner.isHidden = true
        status.lineBreakMode = .byTruncatingTail
        status.textColor = .secondaryLabelColor

        let toolbar = NSStackView(views: [modes, edit, status, saveIssue])
        toolbar.orientation = .horizontal
        toolbar.spacing = 10
        toolbar.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 12)
        let divider = NSBox()
        divider.boxType = .separator
        let root = NSStackView(views: [toolbar, divider, aiBanner, split])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 0
        toolbar.setContentHuggingPriority(.required, for: .vertical)
        for child in [toolbar as NSView, divider, aiBanner, split] {
            child.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        view = root
        setMode(.preview)
    }

    @objc private func changeMode(_ sender: NSSegmentedControl) {
        if let mode = Mode(rawValue: sender.selectedSegment) { setMode(mode) }
    }

    @objc private func editSource(_ sender: Any?) { setMode(.source) }
    @objc private func resolveSave(_ sender: Any?) { document?.save(sender) }

    func setMode(_ next: Mode) {
        _ = view
        if next == .preview, mode != .preview { commitText() }
        let anchor = mode == .preview ? preview.visibleBlock : visibleSourceBlock()
        mode = next
        modes.selectedSegment = next.rawValue
        edit.isHidden = next != .preview
        for child in split.arrangedSubviews {
            split.removeArrangedSubview(child)
            child.removeFromSuperview()
        }
        if next != .preview { split.addArrangedSubview(scroll) }
        if next != .source { split.addArrangedSubview(preview.view) }
        if next == .split {
            split.adjustSubviews()
            split.setPosition(split.bounds.width / 2, ofDividerAt: 0)
        }
        if next != .preview {
            if let anchor { scrollToBlock(anchor, select: false) }
            view.window?.makeFirstResponder(textView)
        }
        if next != .source, let anchor { preview.scroll(to: anchor) }
    }

    func loadPreview(_ content: MarkdownDocumentContent?, from url: URL) {
        let anchor = mode == .split ? visibleSourceBlock() : preview.visibleBlock
        self.content = content
        lines = MarkdownLineIndex(document?.source?.text ?? "")
        if let content { preview.load(content, from: url, preservingBlock: anchor) }
        else { preview.showUnavailable(from: url) }
        preview.markRead(document?.readBlocks ?? [])
        markAI(document?.aiMarks ?? [])
    }

    func showSaveIssue(_ error: (any Error)?) {
        status.stringValue = error?.localizedDescription ?? ""
        status.isHidden = error == nil
        saveIssue.isHidden = error == nil
    }

    @objc private func undoRound(_ sender: Any?) { document?.undoAIFromBanner() }

    func showAIBanner(_ message: String?, canUndo: Bool = true) {
        aiStatus.stringValue = message ?? ""
        aiBanner.isHidden = message == nil
        undoAI.isEnabled = canUndo
    }

    @discardableResult
    func markAI(_ ranges: [NSRange]) -> Set<String> {
        let layout = textView.layoutManager
        let whole = NSRange(location: 0, length: textStack.length)
        if hasSourceMarks, whole.length > 0 { layout?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: whole) }
        hasSourceMarks = !ranges.isEmpty
        for range in ranges where range.length > 0 && NSMaxRange(range) <= whole.length {
            layout?.addTemporaryAttribute(.backgroundColor, value: NSColor.systemPurple.withAlphaComponent(0.16),
                                          forCharacterRange: range)
        }
        let ids = Set(content?.model.blocks.compactMap { block -> String? in
            guard let lines = block.lines, let range = self.lines.range(of: lines, includingEnding: true),
                  ranges.contains(where: { NSIntersectionRange(range, $0).length > 0 }) else { return nil }
            return block.id
        } ?? [])
        preview.markChanged(ids)
        return ids
    }

    func sourcePosition() -> MarkdownPreview.Position? {
        guard mode == .source || (mode == .split && view.window?.firstResponder === textView) else { return nil }
        let range = textView.selectedRange()
        let selection = range.length > 0 && NSMaxRange(range) <= textStack.length ? textStack.mutableString.substring(with: range) : ""
        let selected = content?.model.blocks.filter { block in
            guard let line = block.lines, let blockRange = lines.range(of: line) else { return false }
            return NSIntersectionRange(range, blockRange).length > 0
        }.prefix(40).map(\.id) ?? []
        return MarkdownPreview.Position(block: visibleSourceBlock(), selectedBlocks: selected, selectedText: String(selection.prefix(200)))
    }

    func show(_ id: String) {
        if mode != .preview { scrollToBlock(id, select: true) }
        preview.show(id)
    }

    private func visibleSourceBlock() -> String? {
        let point = NSPoint(x: textView.textContainerOrigin.x + 1, y: scroll.contentView.bounds.minY + 1)
        let index = textView.characterIndexForInsertion(at: point)
        let line = lines.line(at: index)
        let blocks = content?.model.blocks ?? []
        return blocks.last(where: { ($0.lines?.lowerBound ?? Int.max) <= line })?.id ?? blocks.first?.id
    }

    @objc private func sourceScrolled() {
        guard mode == .split, !synchronizingScroll, let block = visibleSourceBlock(), block != preview.visibleBlock else { return }
        preview.scroll(to: block)
    }

    private func scrollToBlock(_ id: String, select: Bool) {
        guard let content, let index = content.model.index(of: id),
              let block = content.model.blocks[index].lines, let range = lines.range(of: block),
              NSMaxRange(range) <= textStack.length else { return }
        synchronizingScroll = true
        defer { synchronizingScroll = false }
        if select {
            textView.setSelectedRange(range)
            textView.scrollRangeToVisible(range)
        } else if let layout = textView.layoutManager, let container = textView.textContainer {
            layout.ensureLayout(forCharacterRange: range)
            let glyph = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let origin = layout.boundingRect(forGlyphRange: glyph, in: container).minY + textView.textContainerOrigin.y
            scroll.contentView.scroll(to: NSPoint(x: 0, y: origin))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func textView(_ textView: NSTextView, shouldChangeTextInRanges ranges: [NSValue],
                  replacementStrings strings: [String]?) -> Bool {
        if !assigning, !textView.hasMarkedText(), let strings, ranges.count == strings.count {
            proposed = Array(zip(ranges.map(\.rangeValue), strings))
        } else {
            proposed = nil
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard !assigning else { return }
        commitText(unmark: false)
    }

    func commitText(unmark: Bool = true) {
        guard !assigning, document?.isEditingLocked != true else { return }
        if unmark, textView.hasMarkedText() { textView.unmarkText() }
        guard !textView.hasMarkedText(), let document, let previous = document.source else { return }
        let edits = proposed
        proposed = nil
        guard let change = OriginalText.editorDifference(from: previous.text, to: textView.string) else { return }
        do {
            var source = previous
            // 原生查找替换可能一次改几段；保留这些原始区间，避免中间没碰到的 GB18030 字节被重编码。
            if let edits {
                for (range, replacement) in edits.sorted(by: { $0.0.location > $1.0.location }) {
                    if (try? source.replace(range, with: replacement)) == nil { break }
                }
            }
            let exact = edits != nil && source.text.utf8.elementsEqual(textView.string.utf8)
            if !exact {
                source = previous
                try source.replace(change.old, with: (textView.string as NSString).substring(with: change.new))
            }
            guard source.bytes.count <= MarkdownReader.byteLimit else { throw DocumentReadError.tooLarge }
            editError = nil
            status.isHidden = saveIssue.isHidden
            let ranges = exact ? edits?.map { MarkdownSourceChange(old: $0.0, newLength: $0.1.utf16.count) } : nil
            document.replaceSource(source, title: String(localized: "Edit Markdown"), fromEditor: true, ranges: ranges)
            MarkdownSyntax.highlight(textView, changed: change.new)
        } catch {
            if let text = document.source?.text { updateSource(text) }
            editError = error.localizedDescription
            status.stringValue = error.localizedDescription
            status.isHidden = false
        }
    }

    func updateSource(_ text: String) {
        guard let change = OriginalText.editorDifference(from: textView.string, to: text) else { return }
        assigning = true
        defer { assigning = false }
        textStack.replaceCharacters(in: change.old, with: (text as NSString).substring(with: change.new))
        textStack.setAttributes(MarkdownTextView.sourceAttributes, range: change.new)
        MarkdownSyntax.highlight(textView, changed: change.new)
    }


}

@MainActor
final class MarkdownTextView: NSTextView {
    /// 原文统一用等宽字、跟随外观的文字颜色（语法颜色另由 MarkdownSyntax 用临时属性叠上去）。
    /// 直接改 textStorage 写进去的字不会带上 typingAttributes：打开文件、AI 改稿、粘贴、回车都走这条路，
    /// 不补的话会落成默认的 Helvetica 黑字，深色外观下几乎看不见（2026-12-17 整窗截图发现）。
    static let sourceAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.textColor,
    ]

    var lineEnding: (() -> String)?
    var didUnmark: (() -> Void)?
    var documentUndo: (() -> UndoManager?)?
    var resignCommit: (() -> Void)?

    func configure() {
        isRichText = false
        importsGraphics = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        // 撤销登记原字节快照，避免 GB18030 中退回的字被重新编码成另一组字节。
        allowsUndo = false
        font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        textColor = .textColor
        typingAttributes = Self.sourceAttributes
        textContainerInset = NSSize(width: 16, height: 12)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    }

    override func insertNewline(_ sender: Any?) {
        insertLiteral(lineEnding?() ?? "\n")
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let text = pboard.string(forType: .string) else { return false }
        insertLiteral(text)
        return true
    }

    private func insertLiteral(_ text: String) {
        let range = selectedRange()
        guard isEditable, shouldChangeText(in: range, replacementString: text) else { return }
        // NSTextView.insertText 会把 CRLF 变成 LF，原文编辑用 TextKit 的字符替换保留实际字节。
        textStorage?.replaceCharacters(in: range, with: text)
        textStorage?.setAttributes(Self.sourceAttributes, range: NSRange(location: range.location, length: text.utf16.count))
        setSelectedRange(NSRange(location: range.location + text.utf16.count, length: 0))
        didChangeText()
    }

    override func unmarkText() {
        super.unmarkText()
        didUnmark?()
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        resignCommit?()
        return true
    }

    @objc func undo(_ sender: Any?) { documentUndo?()?.undo() }
    @objc func redo(_ sender: Any?) { documentUndo?()?.redo() }
}
