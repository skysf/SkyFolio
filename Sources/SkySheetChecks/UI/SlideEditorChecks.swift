import AppKit
import SkyDocs
import SkyOfficeEditor
import SkyRichText
import SkySheetFiles
import SkySlides
import WebKit

extension OfficeStage where File == SlideFile {
    /// 在页面上按下、拖动、松开，和鼠标、手指走同一条路。`delta` 是想拖多少磅，`handle` 是八个点里的哪一个；返回真正拖了多少磅。
    ///
    /// 位置一律给整像素，和真的鼠标一样：macOS 15 的 WebKit 会把事件坐标截成整数，新系统留着小数，给小数的话同一次拖动
    /// 在两边差零点几磅（2026-12-24 的 CI 就挂在这里）。一个像素合多少磅跟窗口走，有没有滚动条都不一样，所以由这里报出来。
    @discardableResult
    func drag(_ shape: Int, handle: String? = nil, by delta: (Double, Double), shift: Bool = false, type: String = "mouse") async throws -> (x: Double, y: Double) {
        let moved: [Double]? = await script("""
            const page = document.getElementById("page"), scale = Number(page.style.getPropertyValue("--s"));
            const node = document.querySelector(`.shapes > .shape[data-x="${shape}"]`);
            const target = handle ? document.querySelector(`.grip b[data-at="${handle}"]`) : type === "grip" ? document.querySelector(".grip i.n") : node;
            const box = target.getBoundingClientRect(), x = Math.round(box.left + box.width / 2), y = Math.round(box.top + box.height / 2);
            const across = Math.round(dx * scale / 0.75), down = Math.round(dy * scale / 0.75);
            const fire = (name, x, y) => target.dispatchEvent(new PointerEvent(name, { bubbles: true, cancelable: true, isPrimary: true, pointerId: 1, pointerType: "mouse", button: name === "pointermove" ? -1 : 0, buttons: 1, clientX: x, clientY: y, shiftKey: shift }));
            fire("pointerdown", x, y);
            if (across || down) { fire("pointermove", x + 5, y + 5); fire("pointermove", x + across, y + down); }
            fire("pointerup", x + across, y + down);
            return [across / scale * 0.75, down / scale * 0.75];
            """, ["shape": shape, "handle": handle as Any? ?? NSNull(), "dx": delta.0, "dy": delta.1, "shift": shift, "type": type])
        try await settle()
        try await Task.sleep(for: .milliseconds(40))
        guard let moved, moved.count == 2 else { throw EditError.missingParagraph }
        return (moved[0], moved[1])
    }

    func key(_ key: String, shift: Bool = false) async throws {
        await script("(document.activeElement ?? document.body).dispatchEvent(new KeyboardEvent('keydown', { key, shiftKey: shift, bubbles: true, cancelable: true })); return 1;", ["key": key, "shift": shift], as: Int.self)
        try await settle()
        try await Task.sleep(for: .milliseconds(40))
    }

    func shape(of paragraph: Int) -> Int { session.file.topShape(of: paragraph) ?? 0 }
    func frame(_ shape: Int) -> [Double] { session.file.frame(of: shape).map { [$0.x, $0.y, $0.width, $0.height].map { ($0 * 10).rounded() / 10 } } ?? [] }
    /// 网页上这个形状画在哪。
    func shownFrame(_ shape: Int) async -> [Double] {
        await script("const s = document.querySelector(`.shapes > .shape[data-x=\"${shape}\"]`)?.style; return s ? [s.left, s.top, s.width, s.height].map(v => Math.round(parseFloat(v) * 10) / 10) : [];", ["shape": shape]) ?? []
    }
}

/// 位置和大小对不对得上：两边都只留一位小数，所以容 0.1 磅。
@MainActor
private func checkFrame(_ actual: [Double], _ expected: [Double], _ message: String, file: StaticString = #fileID, line: UInt = #line) {
    check(actual.count == expected.count && zip(actual, expected).allSatisfy { abs($0 - $1) < 0.1 },
          "\(message) got \(actual), expected \(expected)", file: file, line: line)
}

@MainActor
private func stage(_ name: String, _ data: Data, _ body: (SlideStage) async throws -> Void) async {
    Checks.currentGroup = "slide editor: " + name
    do {
        let stage = try await SlideStage(data)
        defer { stage.close() }
        try await body(stage)
        checkEqual(await stage.shownTexts(), stage.texts, "the page shows the presentation")
    } catch { fail("stopped: \(error)") }
}

@MainActor
func slideEditorChecks() async {
    let sample = try! BlankPresentation.data(markdown: "# Plan\n\nfor **2027**\n\n## Goals\n- one\n- two\n\n## Costs\n| a | b |\n|---|---|\n| 1 | 2 |")

    await stage("typing on a slide", sample) { stage in
        checkEqual(stage.texts, ["Plan", "for 2027", "Goals", "one", "two", "Costs", "a", "b", "1", "2"])
        try await stage.select(0, 4)
        await stage.script("window.kept = document.querySelector('.shapes p'); return 1", as: Int.self)
        try await stage.type(" 中文")
        checkEqual(stage.text(0), "Plan 中文")
        checkEqual(await stage.script("return window.kept === document.querySelector('.shapes p')", as: Bool.self), true, "typing does not redraw the paragraph")
        checkEqual(stage.session.undoTitle, "Typing")
        try await stage.select(3, 3)
        try await stage.press(#selector(NSResponder.insertNewline(_:)))
        try await stage.type("new")
        checkEqual(stage.texts(3...5), ["one", "new", "two"])
        checkEqual(await stage.script("return [...document.querySelectorAll('.shapes p[data-m]')].map(p => p.dataset.m + p.textContent).join('|')", as: String.self), "•one|•new|•two", "each with its bullet")
        try await stage.pressTab()
        checkEqual(stage.session.format.list, .bullet)
        check(stage.session.file.format(at: stage.session.selection!, pending: [])?.size == 24, "Tab moves the line in: smaller text")
        try await stage.pressTab(back: true)
        try await stage.select(4, 0)
        try await stage.press(#selector(NSResponder.deleteBackward(_:)))
        checkEqual(await stage.script("return document.querySelectorAll('.shapes p[data-m]').length", as: Int.self), 2, "Backspace takes the bullet first")
        try await stage.press(#selector(NSResponder.deleteBackward(_:)))
        checkEqual(stage.texts(3...4), ["onenew", "two"], "then joins the line")
        try await stage.select(1, 4, to: (1, 8))
        check(stage.session.format.bold, "the toolbar follows the selection")
        stage.session.toggle(.bold(false))
        try await stage.settle()
        check(!stage.session.format.bold && stage.session.format.hasSelection, "and changes it")
        while stage.session.undoTitle != nil { stage.session.undo() }
        try await stage.settle()
        checkEqual(stage.texts.prefix(5), ["Plan", "for 2027", "Goals", "one", "two"], "all the way back")
        try await stage.wait("saved") { !stage.document.isDocumentEdited }
        checkEqual(try Data(contentsOf: stage.url), sample, "the same bytes as before")
    }

    await stage("input methods", sample) { stage in
        let input = stage.view as Any as! NSTextInputClient, here = NSRange(location: NSNotFound, length: 0)
        try await stage.select(2, 5)
        for text in ["m", "mu", "mu b"] {
            input.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: here)
            try await Task.sleep(for: .milliseconds(15))
        }
        try await stage.wait("the page says it is composing") { stage.session.isComposing }
        checkEqual(stage.text(2), "Goals", "half-typed pinyin is not part of the slide")
        input.insertText("目标", replacementRange: here)
        try await stage.settle()
        checkEqual(stage.text(2), "Goals目标")
        checkEqual(stage.document.commitInput(), true)
        stage.document.saving?.flush()
        checkEqual(try SlideFile(Data(contentsOf: stage.url)).model().blocks.first { $0.id == "s2" }?.text, "Slide 2: Goals目标", "saved")
    }

    await stage("empty placeholders", try! BlankPresentation.data()) { stage in
        checkEqual(stage.document.tab?.mode, .edit)
        func blank() async -> [String] { await stage.script("return [...document.querySelectorAll('.text.blank')].map(b => b.dataset.hint)") ?? [] }
        checkEqual(await blank(), ["Title", "Subtitle"], "say what they are for")
        try await stage.select(0, 0)
        try await stage.type("A")
        checkEqual(await blank(), ["Subtitle"], "and step aside")
        try await stage.press(#selector(NSResponder.deleteBackward(_:)))
        checkEqual(await blank(), ["Title", "Subtitle"], "until it is empty again")
        try await stage.type("Again")
        checkEqual(stage.text(0), "Again")
    }

    await stage("selecting, moving and resizing shapes", sample) { stage in
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
        stage.editor.insertPicture(png)
        try await stage.settle()
        guard let picture = stage.session.object else { return fail("a new picture is selected") }
        checkEqual(stage.session.file.slide(containing: picture)?.id, stage.session.file.slides[0].id, "on the slide in view")
        stage.session.act { try $0.setFrame(picture, SlideFrame(x: 100, y: 100, width: 200, height: 100)); return EditOutcome("Set", object: picture) }
        try await stage.settle()
        let move = try await stage.drag(picture, by: (50, 20))
        check(abs(move.x - 50) < 2 && abs(move.y - 20) < 2, "about as far as asked: \(move)")
        var x = 100 + move.x, y = 100 + move.y
        checkFrame(stage.frame(picture), [x, y, 200, 100], "dragged")
        checkFrame(await stage.shownFrame(picture), [x, y, 200, 100], "and drawn there")
        checkEqual(stage.session.undoTitle, "Move")
        let corner = try await stage.drag(picture, handle: "se", by: (100, 0))
        let wide = 200 + corner.x, tall = wide / 2
        checkFrame(stage.frame(picture), [x, y, wide, tall], "a picture keeps its proportions from a corner")
        let side = try await stage.drag(picture, handle: "w", by: (50, 0))
        x += side.x
        checkFrame(stage.frame(picture), [x, y, wide - side.x, tall], "but not from a side; the other side stays")
        checkEqual(stage.session.undoTitle, "Resize")
        try await stage.key("ArrowRight")
        try await stage.key("ArrowDown", shift: true)
        x += 1; y += 10
        checkFrame(stage.frame(picture), [x, y, wide - side.x, tall], "arrow keys nudge")
        checkEqual(stage.session.object, picture, "still selected")
        try await stage.key("Escape")
        checkEqual(stage.session.object, nil)
        try await stage.drag(picture, by: (0, 0))
        checkEqual(stage.session.object, picture, "a click selects")
        checkEqual(stage.session.undoTitle, "Move", "and changes nothing")
        try await stage.key("Backspace")
        check(stage.session.file.shape(picture) == nil, "deleted")
        stage.session.undo()
        try await stage.settle()
        checkFrame(await stage.shownFrame(picture), [x, y, wide - side.x, tall], "and back")
        // 正在打字的文本框拖边挪；选中整个框，工具栏改里面所有的字。
        try await stage.select(0, 1)
        let title = stage.shape(of: stage.paragraphs[0]), before = stage.frame(title)
        let edge = try await stage.drag(title, by: (10, 30), type: "grip")
        checkFrame(stage.frame(title), [before[0] + edge.x, before[1] + edge.y, before[2], before[3]], "a text box moves by its edge")
        checkEqual(stage.session.object, title)
        stage.session.toggle(.italic(true))
        try await stage.settle()
        check(stage.session.format.italic, "the whole box")
        try await stage.key("Enter")
        try await stage.type("Typed")
        checkEqual(stage.text(0), "Typed", "Enter goes into the text and selects it")
        // 转过的形状：沿着它自己的方向拉，对面的角不动。
        stage.session.act { file in
            try file.setFrame(picture, SlideFrame(x: 300, y: 200, width: 100, height: 100))
            return EditOutcome("Set", object: picture)
        }
        try await stage.settle()
        checkEqual(stage.frame(picture), [300, 200, 100, 100])
    }

    await stage("tables, notes and slides", sample) { stage in
        try await stage.select(6, 1)
        check(stage.session.format.isInTable, "the table menu appears")
        try await stage.type("A")
        try await stage.pressTab()
        try await stage.type("B")
        checkEqual(stage.texts(6...9), ["aA", "B", "1", "2"], "Tab selects the next cell")
        try await stage.select(9, 1)
        try await stage.pressTab()
        try await stage.type("new")
        checkEqual(stage.texts(6...11), ["aA", "B", "1", "2", "new", ""], "Tab in the last cell adds a row")
        // 选中的是整张表：加减行列不知道是哪一格，不做。
        try await stage.key("Escape")
        checkEqual(stage.session.object, stage.shape(of: stage.paragraphs[6]))
        check(!stage.session.format.isInTable, "no table menu without a cell")
        stage.session.changeTable(.deleteRow, title: "Delete Row")
        checkEqual(stage.texts(6...11), ["aA", "B", "1", "2", "new", ""])
        await stage.script("document.querySelectorAll('button.add')[1].click(); return 1", as: Int.self)
        try await stage.settle()
        try await stage.type("Say this")
        checkEqual(stage.session.file.notesText(of: stage.session.file.slides[1].id), "Say this", "notes are typed right under the slide")
        checkEqual(stage.session.section, stage.session.file.slides[1].id)
        let second = stage.session.file.slides[1].id
        stage.session.act { file in
            let new = try file.addSlide(after: .some(second))
            return EditOutcome("New Slide", selection: file.firstParagraph(on: new).map { RichSelection(at: RichPoint(paragraph: $0, offset: 0)) })
        }
        try await stage.settle()
        try await stage.type("Third")
        checkEqual(stage.session.file.slides.count, 4)
        checkEqual(await stage.script("return document.querySelectorAll('section.card')[2].querySelector('p').textContent", as: String.self), "Third", "typing goes on in the new slide")
        checkEqual(await stage.script("const box = document.querySelectorAll('section.card')[2].getBoundingClientRect(); return box.top < innerHeight && box.bottom > 0", as: Bool.self), true, "which is in view")
        let caret = stage.session.selection
        stage.session.act { _ = try $0.duplicateSlide(second); return EditOutcome("Duplicate Slide") }
        try await stage.settle()
        checkEqual(stage.session.selection, caret, "the caret stays where it was")
        stage.session.undo()
        try await stage.settle()
        stage.session.act { try $0.moveSlide(second, to: 0); return EditOutcome("Move Slide") }
        try await stage.settle()
        checkEqual(try stage.session.model().blocks.filter { $0.kind == .slide }.map(\.text), ["Slide 1: Goals", "Slide 2: Plan", "Slide 3: Third", "Slide 4: Costs"])
        stage.session.act { try $0.deleteSlide(second); return EditOutcome("Delete Slide") }
        try await stage.settle()
        checkEqual(await stage.script("return document.querySelectorAll('section.card').length", as: Int.self), 3)
        stage.session.undo()
        stage.session.undo()
        try await stage.settle()
        checkEqual(await stage.shownTexts(), stage.texts, "undone on the page too")
        stage.document.saving?.flush()
        check(stage.document.saving?.problem == nil, "saved: \(stage.document.saving?.problem ?? "")")
        checkEqual(try SlideFile(Data(contentsOf: stage.url)).slides.count, 4)
    }

    await stage("saving", sample) { stage in
        try await stage.select(1, 0)
        try await stage.type("Saved ")
        stage.document.saving?.flush()
        let other = try BlankPresentation.data(markdown: "# Someone else")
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
        checkEqual(entry.package, "pptx")
        let restored = SlideDocument()
        try restored.adoptRecovery(Data(contentsOf: recovery.dataURL(entry)), entry: entry)
        checkEqual(try restored.snapshot?.office?.model(names: nil).blocks[2].text, "Saved more for 2027", "what was typed can be recovered")
        await stage.document.saving?.overwrite()
        check(!stage.document.isDocumentEdited, "overwriting settles it")
        let versions = try stage.document.saving?.history.versions() ?? []
        check(versions.count >= 3, "versions are kept: \(versions.map(\.title))")
        try stage.content.restore(stage.document.saving!.history.loadPackage(versions.last!), title: "Restore")
        try await stage.settle()
        checkEqual(stage.text(1), "for 2027", "an old version comes back")
        checkEqual(await stage.shownTexts(), stage.texts)
        stage.document.saving?.flush()
        try other.write(to: stage.url)
        try await stage.document.reload(from: stage.url)
        try await stage.settle()
        checkEqual(stage.text(0), "Someone else", "changes from outside are shown")
    }

    await stage("random editing in the real page", sample) { stage in
        var state: UInt64 = 20261224
        func random(_ limit: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(max(1, limit)))
        }
        for step in 0..<110 {
            let texts = stage.texts, ids = stage.paragraphs
            func place(_ text: String) -> Int { text.prefix(random(text.count + 1)).utf16.count }
            let index = random(texts.count)
            var from = place(texts[index]), to = random(4) == 0 ? place(texts[index]) : from
            if from > to { swap(&from, &to) }
            try await stage.select(index, from, to: (index, to))
            let slides = stage.session.file.slides, slide = slides[random(slides.count)].id
            let action = random(13)
            switch action {
            case 0...3: try await stage.type(["a", "Bc", "中文", " ", "\u{1F600}"][random(5)])
            case 4: try await stage.press(#selector(NSResponder.insertNewline(_:)))
            case 5: try await stage.press(#selector(NSResponder.deleteBackward(_:)))
            case 6: try await stage.press(#selector(NSResponder.deleteForward(_:)))
            case 7: stage.session.toggle([.bold(true), .italic(true), .size(20), .plain, .color("C00000")][random(5)]); try await stage.settle()
            case 8: try await stage.drag(stage.shape(of: ids[index]), by: (Double(random(60)) - 30, Double(random(60)) - 30), type: "grip")
            case 9: if slides.count < 7 { stage.session.act { try $0.duplicateSlide(slide); return EditOutcome("Duplicate") }; try await stage.settle() }
            case 10: stage.session.act { try $0.moveSlide(slide, to: random(slides.count)); return EditOutcome("Move") }; try await stage.settle()
            case 11: try await stage.pressTab(back: random(2) == 0)
            default: if stage.session.undoTitle != nil { stage.session.undo(); try await stage.settle() }
            }
            let shown = await stage.shownTexts()
            guard shown == stage.texts else { return fail("step \(step) action \(action) at \(index):\(from)–\(to): was \(texts) page \(shown) presentation \(stage.texts)") }
        }
        // 网页上攒了那么多次改动，和从头画一遍的一模一样。
        await stage.script("document.activeElement?.blur(); getSelection().removeAllRanges(); return 1", as: Int.self)
        try await stage.key("Escape")
        try await Task.sleep(for: .milliseconds(1_300))
        let html = "document.querySelector('.grip')?.remove(); return document.querySelector('.deck').innerHTML"
        let live = await stage.script(html, as: String.self)
        stage.editor.page.reload()
        try await Task.sleep(for: .milliseconds(80))
        checkEqual(live, await stage.script(html, as: String.self), "same as drawing it afresh")
        stage.document.saving?.flush()
        checkEqual(stage.document.saving?.problem, nil, "and it saves")
    }
}
