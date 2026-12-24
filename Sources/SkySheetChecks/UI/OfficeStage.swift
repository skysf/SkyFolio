import AppKit
import SkyDocs
import SkyOfficeEditor
import SkyRichText
import SkySheetFiles
import SkySlides
import SkyWord
import WebKit

/// 自检要知道一份文件从头到尾有哪些段落，和它们画在网页的哪里。
protocol CheckedFile: OfficeFile {
    var checkedParagraphs: [Int] { get }
    static var shownSelector: String { get }
}

extension WordFile: CheckedFile {
    var checkedParagraphs: [Int] { bodyParagraphs }
    static var shownSelector: String { "main p[data-k]" }
}

extension SlideFile: CheckedFile {
    var checkedParagraphs: [Int] { slides.flatMap { slide in placements(on: slide.id).flatMap { wholeParagraphs(in: $0.shape).map(\.start.paragraph) } } }
    static var shownSelector: String { ".shapes p[data-k]" }
}

typealias WordStage = OfficeStage<WordFile>
typealias SlideStage = OfficeStage<SlideFile>

extension OfficeDocument {
    var word: OfficeContent<WordFile>? { content as? OfficeContent<WordFile> }
    var slides: OfficeContent<SlideFile>? { content as? OfficeContent<SlideFile> }
}

/// 打开一份 Word 或 PPT，在离屏窗口里真的编辑：字由网页视图自己写进去，和用户打字走同一条路。
@MainActor
final class OfficeStage<File: CheckedFile> {
    let document: OfficeDocument
    let content: OfficeContent<File>
    let editor: OfficeEditor<File>
    let url: URL
    private let window: NSWindow

    init(_ data: Data) async throws {
        url = try makeTemporaryDirectory().appendingPathComponent("Stage." + File.kind.extensions[0])
        try data.write(to: url)
        let type = File.kind.contentTypes[0]
        document = File.kind == .slides ? try SlideDocument(contentsOf: url, ofType: type) : try WordDocument(contentsOf: url, ofType: type)
        guard let tab = document.makeTab(), let content = tab.content as? OfficeContent<File> else { throw CocoaError(.fileReadUnknown) }
        self.content = content
        document.startSaving(at: url)
        tab.mode = .edit
        editor = content.editor
        let controller = OfficeViewController(tab: tab)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 900, height: 700))
        controller.view.layoutSubtreeIfNeeded()
        try await wait("the page is ready") { self.editor.page.isReady }
        try await wait("the page is drawn") { await self.script("return document.querySelectorAll('p[data-k]').length", as: Int.self) ?? 0 > 0 }
    }

    var session: EditSession<File> { editor.session }
    var view: EditorWebView { editor.page.view }
    var paragraphs: [Int] { session.file.checkedParagraphs }
    var texts: [String] { paragraphs.map { session.file.text(of: $0) ?? "?" } }
    /// 第几段的字；没有这一段是「-」，对不上时接着往下查，不崩。
    func text(_ index: Int) -> String { texts.indices.contains(index) ? texts[index] : "-" }
    func texts(_ range: ClosedRange<Int>) -> [String] { range.map(text) }

    func wait(_ what: String, _ done: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        fail("timed out waiting until \(what)")
        throw CancellationError()
    }

    @discardableResult
    func script<T>(_ body: String, _ arguments: [String: Any] = [:], as type: T.Type = T.self) async -> T? {
        do { return try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .defaultClient) as? T }
        catch { fail("script: \(error)"); return nil }
    }

    /// 网页上每一段的字，和文档里的比。
    func shownTexts() async -> [String] {
        await script("""
            return [...document.querySelectorAll(selector)].map(p => {
              let out = "";
              (function visit(node) { for (const child of node.childNodes) {
                if (child.nodeType === 3) out += child.data.replace(/\\uFEFF/g, "");
                else if (child.hasAttribute("data-a")) out += "\\uFFFC";
                else if (child.tagName !== "BR") visit(child);
              } })(p);
              return out;
            });
            """, ["selector": File.shownSelector]) ?? []
    }

    /// 光标放到第几段第几个字（选到 `end`）。
    func select(_ paragraph: Int, _ offset: Int, to end: (Int, Int)? = nil) async throws {
        let ids = paragraphs
        let last = end ?? (paragraph, offset)
        guard ids.indices.contains(paragraph), ids.indices.contains(last.0) else { fail("no paragraph \(paragraph): \(texts)"); throw CancellationError() }
        editor.page.view.window?.makeFirstResponder(editor.page.view)
        await script("if (document.getElementById('page').isContentEditable) document.getElementById('page').focus(); skyfolio.apply({ start: [a, b], end: [c, d] })", ["a": ids[paragraph], "b": offset, "c": ids[last.0], "d": last.1], as: String.self)
        let wanted = RichSelection(start: RichPoint(paragraph: ids[paragraph], offset: offset), end: RichPoint(paragraph: ids[last.0], offset: last.1))
        try await wait("the selection arrives") { self.session.selection == wanted }
    }

    /// 等网页交过来、文档改好、网页换好。
    func settle() async throws {
        _ = await editor.page.flush()
        try await Task.sleep(for: .milliseconds(40))
        _ = await editor.page.flush()
    }

    func type(_ text: String) async throws {
        for character in text {
            (view as Any as! NSTextInputClient).insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        try await settle()
    }

    func press(_ command: Selector) async throws {
        (view as Any as! NSTextInputClient).doCommand(by: command)
        try await settle()
    }

    func pressTab(back: Bool = false) async throws {
        await script("""
            (document.activeElement ?? document.getElementById("page")).dispatchEvent(new KeyboardEvent("keydown", { key: "Tab", shiftKey: back, bubbles: true, cancelable: true }));
            return 1;
            """, ["back": back], as: Int.self)
        try await settle()
    }

    func close() {
        document.close()
        window.contentViewController = nil
    }
}
