import AppKit
import SkyDocs
import SkyOfficeEditor
import SkySheetFiles
import SkyWord
import SkyZip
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
        guard ids.indices.contains(paragraph), ids.indices.contains(last.0) else { fail("no paragraph \(paragraph): \(texts)"); throw CancellationError() }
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

    func pressTab(back: Bool = false) async throws {
        await script("""
            document.getElementById("page").dispatchEvent(new KeyboardEvent("keydown", { key: "Tab", shiftKey: back, bubbles: true, cancelable: true }));
            return 1;
            """, ["back": back], as: Int.self)
        try await settle()
    }

    func close() {
        document.close()
        window.contentViewController = nil
    }
}

/// 自检里一组出错不挡后面的组。
@MainActor
private func stage(_ name: String, _ data: Data, _ body: (WordStage) async throws -> Void) async {
    Checks.currentGroup = "word editor: " + name
    do {
        let stage = try await WordStage(data)
        defer { stage.close() }
        try await body(stage)
        checkEqual(await stage.shownTexts(), stage.texts, "the page shows the document")
    } catch { fail("stopped: \(error)") }
}

@MainActor
func wordEditorChecks() async {
    let sample = try! BlankWordDocument.data(markdown: "# Title\n\nHello **bold** world\n\n- one\n- two\n\nend [link](https://example.com)\n\n| a | b |\n|---|---|\n| 1 | 2 |")

    await stage("typing goes straight into the page", sample) { stage in
        checkEqual(stage.texts, ["Title", "Hello bold world", "one", "two", "end link", "a", "b", "1", "2", ""])
        try await stage.select(1, 5)
        // 打字不换网页上的元素：输入法和自动更正认的是同一个节点。
        await stage.script("window.kept = document.querySelectorAll('main p')[1]; return 1", as: Int.self)
        try await stage.type("XY 中")
        checkEqual(stage.text(1), "HelloXY 中 bold world")
        checkEqual(await stage.script("return window.kept === document.querySelectorAll('main p')[1]", as: Bool.self), true, "the paragraph was not redrawn")
        try await stage.press(#selector(NSResponder.deleteBackward(_:)))
        try await stage.press(#selector(NSResponder.deleteForward(_:)))
        checkEqual(stage.text(1), "HelloXY bold world", "deleting on both sides of the caret")
        checkEqual(stage.session.undoTitle, "Typing")
        stage.view.undoManager?.undo()
        try await stage.settle()
        checkEqual(stage.text(1), "Hello bold world", "undo goes back over the whole burst")
        checkEqual(await stage.shownTexts(), stage.texts, "on the page too")
        stage.view.undoManager?.redo()
        try await stage.settle()
        checkEqual(stage.text(1), "HelloXY bold world", "redo")
        // 粗体的末尾接着打还是粗体；链接的末尾接着打不是链接。
        try await stage.select(1, 12)
        try await stage.type("er")
        check(stage.session.format.bold, "the caret is in bold text")
        try await stage.select(4, 8)
        try await stage.type("!")
        checkEqual(try stage.session.model().blocks[4].markdown, "end [link](<https://example.com>)!", "typing after a link")
        checkEqual(await stage.script("return [...document.querySelectorAll('main p')[4].querySelectorAll('.link')].map(x => x.textContent).join()", as: String.self), "link", "and the page agrees")
    }

    await stage("Return, Backspace and lists", sample) { stage in
        try await stage.select(1, 5)
        try await stage.press(#selector(NSResponder.insertNewline(_:)))
        checkEqual(stage.texts(1...2), ["Hello", " bold world"])
        try await stage.type("Z")
        checkEqual(stage.text(2), "Z bold world", "typing goes on in the new paragraph")
        try await stage.select(2, 0)
        try await stage.press(#selector(NSResponder.deleteBackward(_:)))
        checkEqual(stage.text(1), "HelloZ bold world", "joined again")
        try await stage.select(3, 3)
        try await stage.press(#selector(NSResponder.insertNewline(_:)))
        try await stage.type("three")
        checkEqual(await stage.script("return [...document.querySelectorAll('main p[data-m]')].map(p => p.dataset.m + p.textContent).join('|')", as: String.self), "•one|•two|•three")
        try await stage.press(#selector(NSResponder.insertNewline(_:)))
        try await stage.press(#selector(NSResponder.insertNewline(_:)))
        checkEqual(await stage.script("return document.querySelectorAll('main p[data-m]').length", as: Int.self), 3, "Return on an empty item leaves the list")
        try await stage.select(2, 0)
        try await stage.pressTab()
        checkEqual(stage.session.page.marker(of: stage.paragraphs[2]), "◦", "Tab moves a list item in")
        try await stage.pressTab(back: true)
        checkEqual(stage.session.page.marker(of: stage.paragraphs[2]), "•", "Shift-Tab moves it out")
        try await stage.select(0, 0)
        try await stage.press(#selector(NSResponder.deleteBackward(_:)))
        checkEqual(stage.text(0), "Title", "nothing to delete at the very start")
    }

    await stage("a selection over several paragraphs", sample) { stage in
        try await stage.select(1, 2, to: (3, 1))
        try await stage.press(#selector(NSResponder.deleteBackward(_:)))
        checkEqual(stage.texts.prefix(3), ["Title", "Hewo", "end link"])
        stage.session.undo()
        try await stage.settle()
        checkEqual(stage.texts.count, 10, "undone")
        try await stage.select(1, 2, to: (3, 1))
        try await stage.type("Q")
        checkEqual(stage.texts.prefix(3), ["Title", "HeQwo", "end link"], "typing replaces it")
        try await stage.select(0, 0, to: (2, 3))
        stage.session.toggle(.italic(true))
        try await stage.settle()
        check(stage.session.format.italic && stage.session.format.hasSelection, "formatting keeps the selection")
        checkEqual(await stage.script("return getSelection().toString().replace(/\\s+/g, ' ').trim()", as: String.self), "Title HeQwo end")
    }

    await stage("input methods", sample) { stage in
        let input = stage.view as Any as! NSTextInputClient
        let here = NSRange(location: NSNotFound, length: 0)
        try await stage.select(1, 5)
        for text in ["n", "ni", "ni h", "ni hao"] {
            input.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: here)
            try await Task.sleep(for: .milliseconds(15))
        }
        try await stage.wait("the page says it is composing") { stage.session.isComposing }
        checkEqual(stage.text(1), "Hello bold world", "half-typed pinyin is not part of the document")
        let revision = stage.session.revision
        stage.session.undo()
        checkEqual(stage.session.revision, revision, "nothing else changes the page meanwhile")
        input.insertText("你好", replacementRange: here)
        try await stage.settle()
        checkEqual(stage.text(1), "Hello你好 bold world")
        check(!stage.session.isComposing, "done composing")
        try await stage.select(1, 2, to: (3, 1))
        input.setMarkedText("shi", selectedRange: NSRange(location: 3, length: 0), replacementRange: here)
        try await Task.sleep(for: .milliseconds(30))
        input.insertText("是", replacementRange: here)
        try await stage.settle()
        checkEqual(stage.texts.prefix(3), ["Title", "He是wo", "end link"], "composing over several paragraphs")
        checkEqual(await stage.shownTexts(), stage.texts, "the page is put right afterwards")
        // 拼到一半关窗：先把字定下来。
        try await stage.select(0, 5)
        input.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0), replacementRange: here)
        try await stage.wait("composing again") { stage.session.isComposing }
        stage.document.commitInput()
        checkEqual(stage.text(0), "Titlema", "committed before the window closes")
    }

    await stage("format before typing", sample) { stage in
        try await stage.select(1, 5)
        stage.session.toggle(.bold(true))
        try await stage.settle()
        check(stage.session.format.bold, "the button lights up")
        try await stage.type("AB")
        checkEqual(try stage.session.model().blocks[1].markdown, "Hello**AB** **bold** world")
        try await stage.select(1, 5)
        check(!stage.session.format.bold, "moving away forgets it")
        stage.session.edit("Style") { file, selection in try file.setStyle(selection, file.headingStyle(3)); return selection }
        try await stage.settle()
        checkEqual(stage.session.format.heading, 3)
        checkEqual(await stage.script("return document.querySelectorAll('main p')[1].getAttribute('aria-level')", as: String.self), "3")
        // 系统登记给网页的撤销一概不收：标题里只有我们自己的几步。
        while stage.session.undoTitle != nil { stage.session.undo() }
        try await stage.settle()
        checkEqual(stage.text(1), "Hello bold world", "all the way back")
        try await stage.wait("saved") { !stage.document.isDocumentEdited }
        checkEqual(try Data(contentsOf: stage.url), sample, "the same bytes as before")
    }

    await stage("paste", sample) { stage in
        func paste(_ text: String, _ html: String? = nil) async throws {
            await stage.script("""
                const data = new DataTransfer();
                data.setData("text/plain", text);
                if (html) data.setData("text/html", html);
                document.getElementById("page").dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }));
                return 1;
                """, ["text": text, "html": html as Any? ?? NSNull()], as: Int.self)
            try await stage.settle()
        }
        try await stage.select(1, 5)
        try await paste("1\n2")
        checkEqual(stage.texts(1...2), ["Hello1", "2 bold world"], "plain lines")
        try await stage.select(0, 5)
        try await paste("x", "<meta charset='utf-8'><style>p{color:red}</style><h2>Head</h2><p>One <b>two</b><script>alert(1)</script></p><ul><li>a<ul><li>b</li></ul></li></ul><table><tr><td>c</td><td><i>d</i></td></tr></table>")
        checkEqual(stage.texts(1...6), ["Head", "One two", "a", "b", "c", "d"], "a web page becomes headings, lists and tables")
        checkEqual(try stage.session.model().blocks[2].markdown, "One **two**")
        checkEqual(try stage.session.model().blocks[1].level, 2)
        try await stage.select(0, 0)
        try await paste("ignored", "<span style='font-family:Arial'>just text</span>")
        check(stage.text(0).hasPrefix("ignoredTitle"), "one plain run is pasted as text: \(stage.text(0))")
        try await stage.select(0, 0, to: (2, 3))
        let copied = await stage.script("""
            const data = new DataTransfer();
            document.getElementById("page").dispatchEvent(new ClipboardEvent("copy", { clipboardData: data, bubbles: true, cancelable: true }));
            return [data.getData("text/plain"), String(data.getData("text/html").includes("data-k"))];
            """, as: [String].self)
        checkEqual(copied?.first, stage.text(0) + "\n" + stage.text(1) + "\n" + stage.text(2).prefix(3), "copy gives one line per paragraph")
        checkEqual(copied?.last, "false", "without the editor's own marks")
    }

    await stage("tables", sample) { stage in
        try await stage.select(5, 1)
        check(stage.session.format.isInTable, "the table menu appears")
        try await stage.type("A")
        checkEqual(stage.text(5), "aA")
        try await stage.press(#selector(NSResponder.insertTab(_:)))
        try await stage.type("B")
        checkEqual(stage.text(6), "B", "Tab selects the next cell")
        try await stage.select(8, 1)
        try await stage.press(#selector(NSResponder.insertTab(_:)))
        try await stage.type("new")
        checkEqual(stage.texts(5...10), ["aA", "B", "1", "2", "new", ""], "Tab in the last cell adds a row")
        stage.session.edit("Delete Column") { try $0.changeTable(at: $1.start.paragraph, .deleteColumn).map(WordSelection.init(at:)) }
        try await stage.settle()
        checkEqual(stage.texts(5...7), ["B", "2", ""])
    }

    await stage("saving", sample) { stage in
        try await stage.select(1, 0)
        try await stage.type("Saved ")
        check(stage.document.isDocumentEdited, "typing waits a moment before it is saved")
        try await stage.wait("typing is saved by itself") { !stage.document.isDocumentEdited }
        checkEqual(try DocxReader.read(Data(contentsOf: stage.url)).blocks[1].text, "Saved Hello bold world")
        let versions = try stage.document.saving?.history.versions() ?? []
        checkEqual(versions.map(\.title), ["Typing", "Opened Version"], "one version for the whole burst")
        // 别的程序改了文件：不盖掉，也不丢用户的字。
        let other = try BlankWordDocument.data(markdown: "Someone else")
        try other.write(to: stage.url)
        try await stage.type("more ")
        stage.document.saving?.flush()
        check(stage.document.isDocumentEdited && stage.document.saving?.conflict != nil, "a conflict")
        checkEqual(try Data(contentsOf: stage.url), other, "the other version is untouched")
        let recovery = RecoveryStore(root: stage.url.deletingLastPathComponent().appendingPathComponent("Recovery"))
        NSDocumentController.shared.addDocument(stage.document)
        let coordinator = RecoveryCoordinator(store: recovery)
        coordinator.writeCopies()
        coordinator.drain()
        guard let entry = recovery.entries().first else { return fail("no recovery copy") }
        checkEqual(entry.package, "docx")
        let restored = WordDocument()
        try restored.adoptRecovery(Data(contentsOf: recovery.dataURL(entry)), entry: entry)
        checkEqual(try restored.snapshot?.word?.model().blocks[1].text, "Saved more Hello bold world", "what was typed can be recovered")
        check(restored.fileURL == nil && restored.isDocumentEdited, "as an untitled document")
        await stage.document.saving?.overwrite()
        check(!stage.document.isDocumentEdited, "overwriting settles it")
        checkEqual(try DocxReader.read(Data(contentsOf: stage.url)).blocks[1].text, "Saved more Hello bold world")
        checkEqual(BackupStore().backups(of: stage.url).compactMap { try? Data(contentsOf: $0) }.contains(other), true, "after backing up the other version")
        // 没有没存的改动时，外面改了就换成新的。
        try other.write(to: stage.url)
        try await stage.document.reload(from: stage.url)
        try await stage.settle()
        checkEqual(stage.texts, ["Someone else"])
        checkEqual(stage.session.undoTitle, nil, "undo does not lead back into the old file")
        try await stage.select(0, 0)
        try await stage.type("Not ")
        stage.document.saving?.flush()
        checkEqual(try DocxReader.read(Data(contentsOf: stage.url)).blocks[0].text, "Not Someone else", "and editing goes on from there")
    }

    Checks.currentGroup = "word editor: a protected document"
    do {
        let stage = try await WordStage(protectedSample(sample))
        defer { stage.close() }
        check(!stage.session.canEdit, "locked")
        checkEqual(await stage.script("return document.getElementById('page').contentEditable", as: String.self), "false")
        let before = stage.texts
        try await stage.type("x")
        checkEqual(stage.texts, before, "typing does nothing")
        checkEqual(try Data(contentsOf: stage.url), try protectedSample(sample), "the file is not touched")
        // 在 Word 里解除了限制：接着就能改，改了也真的存。
        try sample.write(to: stage.url)
        try await stage.document.reload(from: stage.url)
        try await stage.settle()
        checkEqual(await stage.script("return document.getElementById('page').contentEditable", as: String.self), "true", "unlocked elsewhere")
        try await stage.select(1, 0)
        try await stage.type("Now ")
        check(stage.document.isDocumentEdited, "an edit waits to be saved")
        stage.document.saving?.flush()
        checkEqual(try DocxReader.read(Data(contentsOf: stage.url)).blocks[1].text, "Now Hello bold world", "and is saved")
        try protectedSample(sample).write(to: stage.url)
        try await stage.document.reload(from: stage.url)
        try await stage.settle()
        check(!stage.session.canEdit && !stage.document.isDocumentEdited, "locked again")
        checkEqual(await stage.script("return document.getElementById('page').contentEditable", as: String.self), "false")
    } catch { fail("unexpected \(error)") }

    await stage("closing right after typing", sample) { stage in
        // 敲得飞快，网页还没来得及交过来就关：一个字也不能少。
        let input = stage.view as Any as! NSTextInputClient
        let here = NSRange(location: NSNotFound, length: 0)
        try await stage.select(1, 5)
        for text in ["A", "B"] { input.insertText(text, replacementRange: here) }
        input.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        for text in ["C", "D"] { input.insertText(text, replacementRange: here) }
        input.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        input.insertText("E", replacementRange: here)
        checkEqual(stage.document.commitInput(), true)
        checkEqual(stage.texts(1...3), ["HelloAB", "CD", "E bold world"])
        stage.document.saving?.flush()
        check(!stage.document.isDocumentEdited, "all of it is saved")
        checkEqual(try DocxReader.read(Data(contentsOf: stage.url)).blocks[1...3].map(\.text), ["HelloAB", "CD", "E bold world"])
        // 恢复旧版本再撤销，画面跟着回来。
        try stage.document.restore(sample, title: "Restore")
        try await stage.settle()
        checkEqual(stage.text(1), "Hello bold world")
        stage.session.undo()
        try await stage.settle()
        checkEqual(stage.texts(1...3), ["HelloAB", "CD", "E bold world"])
        checkEqual(await stage.shownTexts(), stage.texts, "the page follows")
    }

    await stage("random typing in the real page", sample) { stage in
        var state: UInt64 = 20261224
        func random(_ limit: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(max(1, limit)))
        }
        for step in 0..<140 {
            let texts = stage.texts
            /// 落在两个字中间的位置：用户点不到一个字的里面。
            func place(_ text: String) -> Int { text.prefix(random(text.count + 1)).utf16.count }
            let first = random(texts.count)
            var last = random(4) == 0 ? min(texts.count - 1, first + random(3)) : first
            // 选到下一段的最开头，等于没选到那一段。
            if last != first, texts[last].isEmpty { last = first }
            var from = place(texts[first]), to = last != first ? max(String(texts[last].prefix(1)).utf16.count, place(texts[last])) : random(4) == 0 ? place(texts[first]) : from
            if first == last, from > to { swap(&from, &to) }
            try await stage.select(first, from, to: (last, to))
            switch random(9) {
            case 0...3: try await stage.type(["a", "Bc", "中文", " ", "e\u{301}", "\u{1F600}"][random(6)])
            case 4: try await stage.press(#selector(NSResponder.insertNewline(_:)))
            case 5: try await stage.press(#selector(NSResponder.deleteBackward(_:)))
            case 6: try await stage.press(#selector(NSResponder.deleteForward(_:)))
            case 7: stage.session.toggle([.bold(true), .italic(true), .size(20), .plain, .color("C00000")][random(5)]); try await stage.settle()
            default: if stage.session.undoTitle != nil { stage.session.undo(); try await stage.settle() }
            }
            let shown = await stage.shownTexts()
            guard shown == stage.texts else { return fail("step \(step): page \(shown) document \(stage.texts)") }
        }
        // 网页上攒了那么多次改动，和从头画一遍的一模一样。
        // （系统写过字的段落，停下来一会儿以后才换成标准画法。）
        try await stage.select(0, 0)
        try await Task.sleep(for: .milliseconds(1_300))
        let live = await stage.script("return document.querySelector('main').innerHTML", as: String.self)
        stage.editor.page.reload()
        try await Task.sleep(for: .milliseconds(60))
        checkEqual(live, await stage.script("return document.querySelector('main').innerHTML", as: String.self), "same as drawing it afresh")
        stage.document.saving?.flush()
        checkEqual(stage.document.saving?.problem, nil, "and it saves")
        checkEqual(try WordFile(Data(contentsOf: stage.url)).bodyParagraphs.count, stage.texts.count)
    }
}

/// 在 Word 里设了「限制编辑」的样子。
@MainActor
func protectedSample(_ data: Data) throws -> Data {
    try rewriting(data, "word/settings.xml", "<w:zoom ", with: "<w:documentProtection w:edit=\"readOnly\" w:enforcement=\"1\"/><w:zoom ")
}

/// 把包里一个部件的某几个字换掉。
@MainActor
func rewriting(_ data: Data, _ part: String, _ old: String, with new: String) throws -> Data {
    let zip = try ZipArchive(data: data)
    var writer = ZipWriter()
    for entry in zip.entries {
        var bytes = try zip.contents(of: entry)
        if entry.name == part {
            let text = String(decoding: bytes, as: UTF8.self)
            check(text.contains(old), "\(part) has \(old)")
            bytes = Data(text.replacingOccurrences(of: old, with: new).utf8)
        }
        try writer.addFile(entry.name, contents: bytes)
    }
    return writer.finished()
}
