import AppKit
import PDFKit
import SkyPDF
import SkyPDFEditor
import SwiftUI

/// 三端共用的 PDF 编辑器：每个动作和撤销、几何规则、几百页的画布，以及离屏窗口里真的点、拖、打字。
@MainActor
func pdfEditorChecks() async {
    // 卡住时也看得到跑到哪里。
    setvbuf(stdout, nil, _IOLBF, 0)
    group("pdf: every action is one undo step") {
        let undo = UndoManager()
        let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 2), undoManager: undo)
        var changes = 0
        session.didChange = { _ in changes += 1 }
        check(!session.canUndo && !session.canRedo, "a fresh session has nothing to undo")

        session.addText()
        guard let text = session.markups.first, session.markups.count == 1 else { fail("addText adds one markup"); return }
        checkEqual(session.selection, text.id, "the new text is selected")
        check(session.isEditingText, "a new text box is ready for typing")
        let page = CGRect(origin: .zero, size: session.pageSizes[0])
        check(page.contains(text.frame), "the new text is on the page")
        checkEqual(changes, 1)
        session.setEditingText("Harbor notes\nsecond line")
        checkEqual(changes, 1, "typing alone is not a change yet")
        checkEqual(session.markups[0], text, "typed text stays out of the markups until it is finished")
        guard case .text(let typed) = session.displayed(text).content else { fail("text markup changed kind"); return }
        checkEqual(typed.string, "Harbor notes\nsecond line", "the canvas shows the text while it is typed")
        session.deleteSelection()
        checkEqual(session.markups.count, 1, "delete does nothing while typing")
        session.finishEditing()
        checkEqual(changes, 2, "finishing text is one change")
        checkEqual(session.markups[0].frame.height, PDFTextLayout.height(of: typed, width: text.frame.width), "height follows the text")
        session.finishEditing()
        checkEqual(changes, 2, "finishEditing without typing does nothing")

        let id = text.id
        let typedMarkup = session.markups[0]
        session.move(id, by: CGSize(width: 30, height: 40))
        checkEqual(session.markups[0].frame.minX, typedMarkup.frame.minX + 30)
        session.setFontSize(30)
        session.setColor(PDFMarkupColor(red: 1, green: 0, blue: 0))
        session.resize(id, by: CGSize(width: -40, height: 0))
        checkEqual(session.markups[0].frame.width, typedMarkup.frame.width - 40, "the handle changes the text width")
        session.deleteSelection()
        check(session.markups.isEmpty && session.selection == nil, "delete removes the selection")
        checkEqual(changes, 7)

        let actions = 7
        for step in 1...actions {
            check(session.canUndo, "undo \(step) is available")
            session.undo()
        }
        check(session.markups.isEmpty && !session.canUndo && session.canRedo, "seven undos take back seven actions")
        for _ in 1...2 { session.redo() }
        checkEqual(session.markups, [typedMarkup], "redo brings back the text exactly")
        for _ in 3...actions { session.redo() }
        check(session.markups.isEmpty && !session.canRedo, "redo reaches the last action")
        undo.undo()
        checkEqual(session.markups.count, 1, "the Edit menu's undo works too")
        check(session.canRedo, "button states follow an undo made from the menu")
        checkEqual(changes, 7 + actions * 2 + 1, "undo and redo also report changes")

        // 取色面板拖动会连着报：并成一步。
        session.selection = id
        let before = session.markups
        for step in 1...20 { session.setColor(PDFMarkupColor(red: 0, green: Double(step) / 20, blue: 1)) }
        session.undo()
        checkEqual(session.markups, before, "dragging in the color panel is one step")
    }

    group("pdf: empty text, limits and locks") {
        let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 1), undoManager: UndoManager())
        session.addText()
        session.setEditingText("  \n ")
        session.selection = nil
        check(session.markups.isEmpty, "clearing the text removes the empty box")
        session.undo()
        checkEqual(session.markups.count, 1, "undo brings the box back")
        let id = session.markups[0].id
        session.selection = id
        session.setFontSize(500)
        guard case .text(let big) = session.markups[0].content else { fail("text markup changed kind"); return }
        checkEqual(big.fontSize, PDFMarkupText.fontSizes.upperBound)
        session.isLocked = true
        let locked = session.markups
        session.move(id, by: CGSize(width: 9, height: 9))
        session.addText()
        session.deleteSelection()
        session.undo()
        checkEqual(session.markups, locked, "a locked session cannot change")
    }

    group("pdf: images and geometry") {
        let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 1), undoManager: UndoManager())
        do {
            try session.addImage(Data("not an image".utf8))
            fail("a broken image must be refused")
        } catch { checkEqual(error as? PDFEditError, .unreadableImage) }
        check(session.markups.isEmpty && !session.canUndo, "a refused image leaves nothing behind")
        try session.addImage(try PDFSamples.image(width: 600, height: 300))
        let image = session.markups[0]
        checkEqual(image.frame.size, CGSize(width: 280, height: 140), "a large image is scaled to fit")
        let page = session.pageSizes[0]
        let moved = PDFMarkupGeometry.moved(image, by: CGSize(width: 9_000, height: -9_000), in: page)
        checkEqual(moved.frame.origin, CGPoint(x: page.width - 280, y: 0), "an image cannot leave the page")
        let grown = PDFMarkupGeometry.resized(image, by: CGSize(width: 5_000, height: 5_000), in: page)
        check(abs(grown.frame.width / grown.frame.height - 2) < 0.001, "images keep their proportions")
        check(grown.frame.maxX <= page.width + 0.01 && grown.frame.maxY <= page.height + 0.01, "a grown image stays on the page")
        let tiny = PDFMarkupGeometry.resized(image, by: CGSize(width: -5_000, height: -5_000), in: page)
        check(tiny.frame.height >= PDFMarkupGeometry.minimumImageSide, "an image cannot shrink out of reach")
        var huge = image
        huge.frame.size = CGSize(width: page.width * 2, height: page.height * 2)
        let dragged = PDFMarkupGeometry.moved(huge, by: CGSize(width: 9_000, height: 9_000), in: page)
        checkEqual(dragged.frame.origin, .zero, "a markup larger than the page still covers it")
        try session.addImage(try PDFSamples.image(width: 600, height: 300))
        check(session.markups[1].frame.origin != session.markups[0].frame.origin, "a second image does not hide the first")
    }

    group("pdf: markups for pages that no longer exist") {
        let lost = PDFMarkup(page: 40, frame: CGRect(x: 5_000, y: 5_000, width: 100, height: 20),
                             content: .text(PDFMarkupText(string: "keep me")))
        let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 3), markups: [lost], undoManager: nil)
        checkEqual(session.markups.first?.page, 2, "markups move to the last page instead of disappearing")
        check(CGRect(origin: .zero, size: session.pageSizes[2]).contains(session.markups[0].frame), "and onto the visible page")
        session.selection = lost.id
        session.deleteSelection()
        check(session.markups.isEmpty && !session.canUndo, "a session without an undo manager still edits")
    }

    await pdfCanvasChecks()
    await pdfPixelChecks()
    await pdfPictures()
}

/// `SKYSHEET_PDF_PICTURES=文件夹 scripts/check-ui.sh pdf`：把编辑器的几种样子存成图，给人看。平常不写。
@MainActor
private func pdfPictures() async {
    guard let folder = ProcessInfo.processInfo.environment["SKYSHEET_PDF_PICTURES"].map({ URL(fileURLWithPath: $0, isDirectory: true) }) else { return }
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = PDFMarkup(page: 0, frame: CGRect(x: 70, y: 420, width: 210, height: 0),
                             content: .text(PDFMarkupText(string: "Berth 12 is closed. 改停 Berth 9，记得先核对潮汐表。", fontSize: 20,
                                                          color: PDFMarkupColor(red: 0.1, green: 0.2, blue: 0.75))))
        let image = PDFMarkup(page: 0, frame: CGRect(x: 330, y: 430, width: 160, height: 80), content: .image(try PDFSamples.image(width: 400, height: 200)))
        func shoot(_ name: String, _ stage: PDFStage) async throws {
            await stage.settle()
            await stage.session.waitUntilDrawn()
            await stage.settle()
            guard let png = OffscreenWindow.render(stage.window)?.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: folder.appendingPathComponent(name + ".png"))
        }
        for (name, size) in [("wide", NSSize(width: 1100, height: 760)), ("medium", NSSize(width: 640, height: 700)), ("narrow", NSSize(width: 375, height: 667))] {
            for dark in [false, true] where !dark || name == "wide" {
                let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 12), markups: [PDFMarkupGeometry.fitted(text), image], undoManager: UndoManager())
                let stage = PDFStage(session, size: size)
                stage.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let suffix = dark ? "-dark" : ""
                try await shoot("\(name)-plain\(suffix)", stage)
                session.selection = text.id
                try await shoot("\(name)-text\(suffix)", stage)
                session.selection = image.id
                try await shoot("\(name)-image\(suffix)", stage)
                session.beginEditing(text.id)
                try await shoot("\(name)-typing\(suffix)", stage)
                session.finishEditing()
            }
        }
        let options = NSHostingController(rootView: PDFExportOptionsView(pageCount: 12, losses: [.signature], cancel: {}, export: { _ in }))
        let window = OffscreenWindow.make(options, size: options.view.fittingSize)
        try await Task.sleep(for: .milliseconds(300))
        try OffscreenWindow.render(window)?.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("export.png"))
        print("pdf pictures written to \(folder.path)")
    } catch { fail("pictures: \(error)") }
}

/// 真的把编辑器放进离屏窗口：滚动、跳页、点、拖、打字。事件只发给这个从不上屏的窗口，不碰系统的鼠标键盘。
@MainActor
private func pdfCanvasChecks() async {
    Checks.currentGroup = "pdf: 600 pages on the canvas"
    do {
        let bytes = try PDFSamples.plain(pages: 600)
        let started = ContinuousClock.now
        let document = try await PDFEditSession.open(bytes)
        let parsed = ContinuousClock.now
        let session = PDFEditSession(document: document, undoManager: UndoManager())
        let built = ContinuousClock.now
        print("pdf 600 pages: background open \(started.duration(to: parsed)), session on the main thread \(parsed.duration(to: built))")
        check(parsed.duration(to: built) < .milliseconds(200), "creating the session does not block the main thread")

        let stage = PDFStage(session)
        await stage.settle()
        let canvas = session.canvas
        check(canvas.visible.width > 300 && canvas.visible.height > 300, "the canvas reports its viewport (\(canvas.visible))")
        check(canvas.zoom > 0.3, "pages fit the window width (\(canvas.zoom))")
        check(canvas.visiblePages.count <= 6, "only pages near the window are built (\(canvas.visiblePages))")
        session.page = 299
        await stage.settle()
        let target = canvas.layout.frame(of: 299)
        check(canvas.visible.intersects(target) && abs(canvas.visible.minY - target.minY) < 20, "setting the page scrolls there: \(canvas.visible) for \(target)")
        checkEqual(session.page, 299, "the jump itself does not change the page again")
        check(canvas.visiblePages.count <= 6 && canvas.visiblePages.contains(299), "still only a few pages are built (\(canvas.visiblePages))")
        session.page = 599
        await stage.settle()
        checkEqual(session.page, 599, "the last page stays current even if it cannot reach the top")
        guard let scroll = stage.canvasScrollView else { fail("no scroll view behind the canvas"); return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: canvas.layout.frame(of: 120).minY - 4))
        scroll.reflectScrolledClipView(scroll.contentView)
        await stage.settle()
        checkEqual(session.page, 120, "the current page follows scrolling")

        // 滚动时主线程每一步花多少：几百页也只重算看得见的那几页。
        var worst = Duration.zero
        for step in 0..<120 {
            let from = ContinuousClock.now
            scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 180))
            scroll.reflectScrolledClipView(scroll.contentView)
            stage.window.layoutIfNeeded()
            worst = max(worst, from.duration(to: .now))
            await Task.yield()
        }
        print("pdf 600 pages: slowest scroll step \(worst)")

        let center = canvas.visible.midY / canvas.layout.contentSize.height
        canvas.zoomIn()
        await stage.settle()
        check(abs(canvas.visible.midY / canvas.layout.contentSize.height - center) < 0.01, "zooming keeps the same place in view")
        session.addText()
        let added = session.markups[0]
        let visible = canvas.visibleArea(of: added.page) ?? .zero
        check(visible.intersects(added.frame), "new text lands where the user is looking")
        session.finishEditing()
        await stage.settle()
        let load = await stage.idleLoad()
        check(load < 0.5, "an idle editor rests (\(load))")
    } catch { fail("unexpected error: \(error)") }

    Checks.currentGroup = "pdf: narrow windows and the typing panel"
    do {
        let low = PDFMarkup(page: 0, frame: CGRect(x: 60, y: 700, width: 200, height: 0), content: .text(PDFMarkupText(string: "Near the bottom", fontSize: 20)))
        let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 3), markups: [PDFMarkupGeometry.fitted(low)], undoManager: UndoManager())
        let stage = PDFStage(session, size: NSSize(width: 320, height: 480))
        func shown(_ note: String) {
            guard let area = session.canvas.visibleArea(of: 0) else { return fail("\(note): the page is out of view") }
            let frame = session.displayed(session.markups[0]).frame
            check(area.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(note): the text stays in view, \(frame) in \(area)")
            if let scroll = stage.canvasScrollView {
                check(abs(scroll.documentVisibleRect.minY - session.canvas.visible.minY) < 1.5,
                      "\(note): the scroll view is where the model says, \(scroll.documentVisibleRect) \(session.canvas.visible)")
            }
        }
        await stage.settle()
        check(abs(session.canvas.visible.width - 320) < 16, "nothing pushes the canvas wider than the window (\(session.canvas.visible.width))")
        session.selection = low.id
        await stage.settle()
        check(abs(session.canvas.visible.width - 320) < 16, "nor does the selection bar (\(session.canvas.visible.width))")
        session.beginEditing()
        await stage.settle()
        check(abs(session.canvas.visible.width - 320) < 16, "nor the typing panel (\(session.canvas.visible.width))")
        shown("typing starts")
        // 键盘弹出来：画布突然矮一大截。
        stage.window.setContentSize(NSSize(width: 320, height: 300))
        await stage.settle()
        shown("the window shrinks")
        session.setEditingText("Near the bottom\nand growing\nline by line")
        await stage.settle()
        shown("the text grows")
        let load = await stage.idleLoad()
        check(load < 0.5, "an idle editor rests (\(load))")
        session.finishEditing()
        // 文字框本来就在屏幕外：滚动和输入框弹出撞在一起。
        stage.window.setContentSize(NSSize(width: 700, height: 520))
        session.selection = nil
        session.page = 2
        await stage.settle()
        session.beginEditing(low.id)
        await stage.settle(700)
        shown("typing starts far away")
        session.finishEditing()
    } catch { fail("unexpected error: \(error)") }

    await pdfMouseChecks()
}

@MainActor
private func pdfMouseChecks() async {
    Checks.currentGroup = "pdf: mouse and keyboard in an offscreen window"
    do {
        let mark = PDFMarkup(page: 0, frame: CGRect(x: 100, y: 100, width: 160, height: 0), content: .text(PDFMarkupText(string: "Drag me", fontSize: 20)))
        let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 2), markups: [PDFMarkupGeometry.fitted(mark)], undoManager: UndoManager())
        let stage = PDFStage(session)
        await stage.settle()
        let start = session.markups[0].frame
        await stage.click(page: 0, at: CGPoint(x: start.midX, y: start.midY))
        checkEqual(session.selection, mark.id, "a click selects a markup")
        await stage.drag(page: 0, from: CGPoint(x: start.midX, y: start.midY), by: CGSize(width: 60, height: 90))
        let moved = session.markups[0].frame
        check(abs(moved.minX - start.minX - 60) < 1.5 && abs(moved.minY - start.minY - 90) < 1.5, "dragging moves it: \(start) -> \(moved)")
        await stage.drag(page: 0, from: CGPoint(x: moved.maxX + 1, y: moved.midY), by: CGSize(width: 50, height: 0))
        let wide = session.markups[0].frame
        check(abs(wide.width - moved.width - 50) < 1.5, "the handle widens the text: \(moved) -> \(wide)")
        session.undo()
        session.undo()
        checkEqual(session.markups[0].frame, start, "each drag was one undo step")
        await stage.settle()
        await stage.click(page: 0, at: CGPoint(x: start.midX, y: start.midY), count: 2)
        check(session.isEditingText, "a double click starts typing")
        await stage.settle()
        if let input = stage.window.firstResponder as? NSTextView {
            checkEqual(input.selectedRange().length, 7, "the whole text is selected")
            stage.type("New")
            checkEqual(session.editing?.string, "New")
            stage.press(.delete)
            checkEqual(session.editing?.string, "Ne", "the delete key edits the text")
            checkEqual(session.markups.count, 1, "and never removes the markup")
            stage.press(.escape)
            check(!session.isEditingText, "Esc finishes typing")
        } else {
            fail("the text field did not take the keyboard: \(String(describing: stage.window.firstResponder))")
        }
        await stage.click(page: 0, at: CGPoint(x: 400, y: 330))
        checkEqual(session.selection, nil, "clicking the page clears the selection")
    } catch { fail("unexpected error: \(error)") }
}
