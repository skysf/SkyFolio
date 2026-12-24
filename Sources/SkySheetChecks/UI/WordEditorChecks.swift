import AppKit
import SkyDocs
import SkyOfficeEditor
import SkySheetFiles
import SkyWord
import WebKit

/// 打开一份 Word 文档，在离屏窗口里真的编辑：字由网页视图自己写进去，和用户打字走同一条路。
@MainActor
final class WordStage {
    let document: WordDocument
    let editor: WordEditor
    let url: URL
    private let window: NSWindow

    init(_ data: Data, name: String = "Stage.docx") async throws {
        url = try makeTemporaryDirectory().appendingPathComponent(name)
        try data.write(to: url)
        document = try WordDocument(contentsOf: url, ofType: DocumentKind.word.contentTypes[0])
        guard let tab = document.makeTab() else { throw CocoaError(.fileReadUnknown) }
        document.startSaving(at: url)
        tab.mode = .edit
        editor = tab.editor
        let controller = WordViewController(tab: tab)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 900, height: 700))
        controller.view.layoutSubtreeIfNeeded()
        try await wait("the page is ready") { self.editor.page.isReady }
        try await wait("the page is drawn") { await self.script("return document.querySelectorAll('p[data-k]').length", as: Int.self) ?? 0 > 0 }
    }

    var session: WordEditSession { editor.session }
    var view: EditorWebView { editor.page.view }
    var paragraphs: [Int] { session.file.bodyParagraphs }
    var texts: [String] { paragraphs.map { session.file.text(of: $0) ?? "?" } }

    func wait(_ what: String, _ done: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        fail("timed out waiting until \(what)")
        throw CancellationError()
    }

    func script<T>(_ body: String, _ arguments: [String: Any] = [:], as type: T.Type = T.self) async -> T? {
        do { return try await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .defaultClient) as? T }
        catch { fail("script: \(error)"); return nil }
    }

    /// 网页上每一段的字，和文档里的比。
    func shownTexts() async -> [String] {
        await script("""
            return [...document.querySelectorAll("main p[data-k]")].map(p => {
              let out = "";
              (function visit(node) { for (const child of node.childNodes) {
                if (child.nodeType === 3) out += child.data.replace(/\\uFEFF/g, "");
                else if (child.hasAttribute("data-a")) out += "\\uFFFC";
                else if (child.tagName !== "BR") visit(child);
              } })(p);
              return out;
            });
            """) ?? []
    }

    /// 光标放到第几段第几个字（选到 `end`）。
    func select(_ paragraph: Int, _ offset: Int, to end: (Int, Int)? = nil) async throws {
        let ids = paragraphs
        let last = end ?? (paragraph, offset)
        editor.page.view.window?.makeFirstResponder(editor.page.view)
        await script("document.getElementById('page').focus(); skyfolio.apply({ start: [a, b], end: [c, d] })", ["a": ids[paragraph], "b": offset, "c": ids[last.0], "d": last.1], as: String.self)
        let wanted = WordSelection(start: WordPoint(paragraph: ids[paragraph], offset: offset), end: WordPoint(paragraph: ids[last.0], offset: last.1))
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

    func close() {
        document.close()
        window.contentViewController = nil
    }
}

@MainActor
func wordEditorChecks() async {
    Checks.currentGroup = "word editor: probe"
    do {
        let stage = try await WordStage(BlankWordDocument.data(markdown: "# Title\n\nHello **bold** world\n\n- one\n- two"))
        defer { stage.close() }
        checkEqual(await stage.shownTexts(), stage.texts, "drawn as it is")
        try await stage.select(1, 5)
        try await stage.type("XY")
        print("after type", stage.texts, await stage.shownTexts())
        try await stage.press(#selector(NSResponder.insertNewline(_:)))
        print("after return", stage.texts, await stage.shownTexts())
        try await stage.press(#selector(NSResponder.deleteBackward(_:)))
        print("after backspace", stage.texts, await stage.shownTexts())
    } catch { fail("unexpected \(error)") }
}
