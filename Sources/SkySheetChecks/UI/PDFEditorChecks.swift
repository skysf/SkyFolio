import AppKit
import PDFKit
import SkyFolioTheme
import SkyPDF
@testable import SkyPDFEditor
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

    group("pdf: button text stands out in both appearances") {
        func brightness(_ color: NSColor) -> CGFloat {
            guard let color = color.usingColorSpace(.sRGB) else { return 0 }
            func linear(_ value: CGFloat) -> CGFloat { value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
        }
        for dark in [false, true] {
            let text = brightness(PDFProminentButton.labelColor(dark: dark))
            let fill = brightness(dark ? FolioTheme.accent.dark : FolioTheme.accent.light)
            let contrast = (max(text, fill) + 0.05) / (min(text, fill) + 0.05)
            check(contrast >= 4.5, "contrast is \(contrast) in \(dark ? "dark" : "light")")
        }
    }

    group("pdf: positions from an older version of the file") {
        let far = PDFMarkupGeometry.fitted(PDFMarkup(page: 8, frame: CGRect(x: 380, y: 700, width: 120, height: 0),
                                                     content: .text(PDFMarkupText(string: "chapter nine"))))
        let near = PDFMarkup(page: 0, frame: CGRect(x: 20, y: 30, width: 60, height: 40), content: .image(try PDFSamples.image(width: 60, height: 40)))
        let small = try PDFSamples.plain(pages: 2, size: CGSize(width: 300, height: 400))
        let session = try PDFEditSession(bytes: small, markups: [far, near], undoManager: UndoManager())
        var drafted: [PDFMarkup] = []
        session.didChange = { drafted = $0 }
        checkEqual(session.markups[0].page, 1, "shown on the last page")
        checkEqual(session.draftMarkups, [far, near], "the draft keeps the original page and position")
        session.addText()
        session.finishEditing()
        checkEqual(Array(drafted.prefix(2)), [far, near], "an ordinary edit does not rewrite them")
        session.undo()
        checkEqual(drafted, [far, near], "nor does undo")
        let back = try PDFEditSession(bytes: try PDFSamples.plain(pages: 10), markups: drafted, undoManager: nil)
        checkEqual(back.markups, [far, near], "with the original file back, everything is where it was")
        session.move(far.id, by: CGSize(width: -30, height: -50))
        checkEqual(session.draftMarkups[0], session.markups[0], "a markup the user moved stays where the user put it")
        session.undo()
        checkEqual(session.draftMarkups[0], far, "undoing that move brings the original back")
        session.confirmPositions()
        checkEqual(session.draftMarkups, session.markups, "after the user confirms, the shown positions are the real ones")
    }

    await pdfJumpChecks()
    await pdfTypingDraftChecks()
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
        let canvas: PDFCanvasModel = stage.canvas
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
        check(await stage.wait { stage.rests(at: 599) }, "the jump arrives at the last page")
        stage.userScrolls(to: 120)
        check(await stage.wait { session.page == 120 }, "the current page follows scrolling (\(stage.scrollState))")
        // 刚跳到，用户马上就滚走：之后不能再被拉回去。
        // 第一组和上面是同一个目的地：拖滚动条走开以后，再跳回同一页也要到。
        for (jump, away) in [(599, 40), (300, 500), (10, 200)] {
            session.page = jump
            check(await stage.wait { stage.rests(at: jump) }, "the jump arrives at page \(jump + 1)")
            stage.userScrolls(to: away)
            await stage.settle(600)
            check(stage.rests(at: away), "scrolling right after a jump to page \(jump + 1) stays put (\(stage.scrollState))")
            checkEqual(session.page, away, "and the current page is where the user went")
        }
        // 慢机器：滚动容器已经到了，也已经被用户滚走，可主线程忙着，这两次的位置都还没报给画布；
        // 这段时间里到点的定时任务会先跑。跳转有什么后续步骤，都会在这时把用户的画面抢回去。
        for (jump, away) in [(300, 500), (10, 200), (599, 40)] {
            session.page = jump
            check(await stage.wait { stage.rests(at: jump) }, "the jump arrives at page \(jump + 1)")
            stage.userScrolls(to: away)
            stage.blockMainThread(for: 0.4)
            await stage.settle(600)
            check(stage.rests(at: away), "a busy main thread does not bring page \(jump + 1) back (\(stage.scrollState))")
            checkEqual(session.page, away, "and the current page is where the user went")
        }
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
            guard let area = stage.canvas.visibleArea(of: 0) else { return fail("\(note): the page is out of view") }
            let frame = session.displayed(session.markups[0]).frame
            check(area.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(note): the text stays in view, \(frame) in \(area)")
            if let scroll = stage.canvasScrollView {
                check(abs(scroll.documentVisibleRect.minY - stage.canvas.visible.minY) < 1.5,
                      "\(note): the scroll view is where the model says, \(scroll.documentVisibleRect) \(stage.canvas.visible)")
            }
        }
        await stage.settle()
        check(abs(stage.canvas.visible.width - 320) < 16, "nothing pushes the canvas wider than the window (\(stage.canvas.visible.width))")
        session.selection = low.id
        await stage.settle()
        check(abs(stage.canvas.visible.width - 320) < 16, "nor does the selection bar (\(stage.canvas.visible.width))")
        session.beginEditing()
        await stage.settle()
        check(abs(stage.canvas.visible.width - 320) < 16, "nor the typing panel (\(stage.canvas.visible.width))")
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
        // 手机横过来打字：键盘上面只剩一百来点高，还是要看得到正在改的那一行，也不能把外面撑高。
        stage.window.setContentSize(NSSize(width: 667, height: 118))
        await stage.settle()
        session.beginEditing(low.id)
        await stage.settle(600)
        let tall = session.displayed(session.markups[0]).frame, strip = stage.canvas.visibleArea(of: 0) ?? .zero
        check(tall.height > strip.height && abs(strip.maxY - tall.maxY) < 14, "text taller than the view shows its end (\(tall) in \(strip))")
        session.setEditingText("One line")
        await stage.settle()
        check(stage.window.contentView.map { $0.bounds.height == 118 } == true, "typing does not push the editor out of its place")
        check(stage.canvas.visible.height > 50, "some of the page is left to see (\(stage.canvas.visible.height))")
        shown("typing in landscape")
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

    await pdfRotationChecks()
    await pdfMouseChecks()
    await pdfTwoViewChecks()
}

/// 转屏：窗口一下子从竖的变成横的，再变回来。正在看的地方不动；打字时文字框一直露着。
@MainActor
private func pdfRotationChecks() async {
    Checks.currentGroup = "pdf: turning the screen keeps the place"
    do {
        let portrait = NSSize(width: 402, height: 720), landscape = NSSize(width: 750, height: 330)
        let session = try PDFEditSession(bytes: try PDFSamples.turned(), undoManager: UndoManager())
        let stage = PDFStage(session, size: portrait)
        await stage.settle()
        /// 这一页的开头离画布上沿多远（屏幕上的点）。
        func top(_ page: Int) -> CGFloat {
            stage.canvas.layout.frame(of: page).minY - (stage.canvasScrollView?.documentVisibleRect.minY ?? 0)
        }
        session.page = 1
        await stage.settle()
        for (size, name) in [(landscape, "landscape"), (portrait, "portrait"), (landscape, "landscape again")] {
            stage.window.setContentSize(size)
            await stage.settle()
            check(abs(top(1)) < 20, "page 2 still starts at the top in \(name) (\(top(1)), \(stage.scrollState))")
            checkEqual(stage.canvas.page, 1, "and is the current page in \(name)")
        }
        // 横屏打字：工具栏收起、输入框弹出，键盘再占掉一大半。
        session.addText()
        await stage.settle()
        stage.window.setContentSize(NSSize(width: 750, height: 125))
        await stage.settle()
        let box = session.displayed(session.markups[0])
        let strip = stage.canvasScrollView?.documentVisibleRect ?? .zero, page = stage.canvas.layout.frame(of: box.page), zoom = stage.canvas.zoom
        let shown = CGRect(x: page.minX + box.frame.minX * zoom, y: page.minY + box.frame.minY * zoom, width: box.frame.width * zoom, height: box.frame.height * zoom)
        check(strip.insetBy(dx: -1, dy: -1).contains(shown), "the text box is in view while typing in landscape (\(shown) in \(strip), \(stage.scrollState))")
        checkEqual(stage.canvas.page, box.page, "and the page does not change")
        session.finishEditing()
        stage.window.setContentSize(landscape)
        await stage.settle()
        checkEqual(stage.canvas.page, box.page)
    } catch { fail("unexpected error: \(error)") }
}

/// 跳转和用户滚动碰在一起，按画布收到的先后一步步来。慢机器上位置报得晚，这里把「晚」直接造出来：
/// 滚动容器早就动了，画布过了很久才听说。
@MainActor
private func pdfJumpChecks() async {
    Checks.currentGroup = "pdf: a jump ends when it arrives or the user scrolls"
    let view = CGSize(width: 800, height: 700)
    func report(_ canvas: PDFCanvasModel, page: Int?) {
        let y = page.map { canvas.layout.frame(of: $0).minY - 8 } ?? 0
        canvas.scrolled(to: CGRect(origin: CGPoint(x: 0, y: y), size: view), content: canvas.layout.contentSize)
    }
    func start() -> PDFCanvasModel {
        let canvas = PDFCanvasModel(pageSizes: Array(repeating: CGSize(width: 595, height: 842), count: 600))
        for _ in 0..<2 { report(canvas, page: nil) }
        return canvas
    }

    var canvas = start()
    checkEqual(canvas.request, nil, "nothing is asked of the scroll view at first")
    canvas.show(page: 300)
    let asked = canvas.request
    check(asked != nil && canvas.page == 300, "a jump asks once")
    report(canvas, page: nil)
    checkEqual(canvas.page, 300, "a position from before the jump does not count")
    // 用户已经滚到 500，可是画布什么都还没听说。这时不管过多久，都不能再去要一次。
    try? await Task.sleep(for: .milliseconds(500))
    checkEqual(canvas.request, asked, "a jump is asked for once, however late the reports are")
    report(canvas, page: 500)
    checkEqual(canvas.page, 500, "the first report already shows where the user went")
    checkEqual(canvas.request, nil, "and the target is let go")

    canvas = start()
    canvas.show(page: 300)
    report(canvas, page: 300)
    checkEqual(canvas.request, nil, "the target is let go on arrival, so nothing can pull the page back")
    report(canvas, page: 500)
    checkEqual(canvas.page, 500, "scrolling after the jump arrived counts at once")
    canvas.show(page: 300)
    check(canvas.request != nil, "going to the same place again asks again")

    canvas = start()
    canvas.show(page: 300)
    canvas.show(page: 10)
    report(canvas, page: 300)
    checkEqual(canvas.page, 10, "a late report of an earlier jump is not the user")
    report(canvas, page: 10)
    checkEqual(canvas.page, 10)
    checkEqual(canvas.request, nil)

    canvas = start()
    canvas.show(page: 300)
    canvas.userScrolls()
    checkEqual(canvas.request, nil, "a scroll gesture ends the jump")
    report(canvas, page: 40)
    checkEqual(canvas.page, 40)
    // 放大：内容变大，滚动容器先停在旧的位置上，再到要去的位置。
    canvas.zoomIn()
    let zoomed = canvas.request
    canvas.scrolled(to: CGRect(origin: CGPoint(x: 0, y: 47_000), size: view), content: canvas.layout.contentSize)
    check(canvas.request?.point == zoomed?.point && canvas.request?.id != zoomed?.id, "a stop on the way while the content changes size asks again")
    canvas.scrolled(to: CGRect(origin: zoomed?.point ?? .zero, size: view), content: canvas.layout.contentSize)
    check(canvas.request == nil && canvas.page == 40, "the zoom arrives on the same page (\(canvas.page))")
}

/// 打字途中崩溃也不丢字：隔一会儿把打到一半的字交出去存，但不算改动、不多出撤销步骤。
@MainActor
private func pdfTypingDraftChecks() async {
    Checks.currentGroup = "pdf: text being typed reaches the draft"
    do {
        let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 1), undoManager: UndoManager())
        session.addText()
        var drafts: [[PDFMarkup]] = []
        session.didChange = { drafts.append($0) }
        func text(_ markups: [PDFMarkup]?) -> String? { if case .text(let text) = markups?.first?.content { text.string } else { nil } }
        func wait(_ ready: () -> Bool) async -> Bool {
            let end = ContinuousClock.now + .seconds(8)
            while !ready(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
            return ready()
        }
        // 一直不停地打，也要存得进去，不是等停下来才存。
        let began = ContinuousClock.now
        var typed = ""
        while drafts.isEmpty, began.duration(to: .now) < .seconds(8) {
            typed += "a"
            session.setEditingText(typed)
            try await Task.sleep(for: .milliseconds(100))
        }
        let first = began.duration(to: .now)
        check(first < .seconds(4), "typing without a pause is drafted within a few seconds (\(first))")
        check(text(drafts.last)?.hasPrefix("aaaaa") == true, "with the letters typed so far (\(text(drafts.last) ?? "nothing"))")
        checkEqual(text(session.markups), "Text", "the markups themselves have not changed")
        session.setEditingText("Text")
        session.finishEditing()
        checkEqual(text(drafts.last), "Text", "changing it back is drafted as well")
        session.undo()
        check(session.markups.isEmpty && !session.canUndo, "typing left no extra undo step")

        session.redo()
        session.beginEditing(session.markups[0].id)
        drafts = []
        session.setEditingText("")
        check(await wait { !drafts.isEmpty }, "clearing the text is drafted too")
        checkEqual(text(drafts.last), "Text", "but the box is not dropped before the user is done")
        session.setEditingText("Final words")
        session.finishEditing()
        let count = drafts.count
        checkEqual(text(drafts.last), "Final words")
        try await Task.sleep(for: .milliseconds(2300))
        checkEqual(drafts.count, count, "nothing is drafted after typing ended")
    } catch { fail("unexpected error: \(error)") }
}

/// 同一份 PDF 开在两个窗口里（iPad 上会这样）：内容是同一份，怎么看各归各的，而且都能静下来。
@MainActor
private func pdfTwoViewChecks() async {
    Checks.currentGroup = "pdf: two windows share one session"
    do {
        let image = PDFMarkup(page: 0, frame: CGRect(x: 80, y: 420, width: 120, height: 60), content: .image(try PDFSamples.image(width: 400, height: 200)))
        let text = PDFMarkupGeometry.fitted(PDFMarkup(page: 0, frame: CGRect(x: 300, y: 420, width: 160, height: 0),
                                                      content: .text(PDFMarkupText(string: "Shared", fontSize: 20))))
        let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 30), markups: [image, text], undoManager: UndoManager())
        let large = PDFStage(session, size: NSSize(width: 1000, height: 900))
        await large.settle(600)
        let small = PDFStage(session, size: NSSize(width: 380, height: 620))
        await small.settle(600)
        check(large.canvas !== small.canvas, "each window has its own view state")
        check(large.canvas.zoom > small.canvas.zoom * 1.3, "each window fits its own width (\(large.canvas.zoom), \(small.canvas.zoom))")
        var load = await large.idleLoad()
        check(load < 0.5, "two windows come to rest (\(load))")

        // 一边滚动，另一边不动；之后从外面翻页，落在刚用过的那一边。
        guard let scroll = large.canvasScrollView else { fail("no scroll view behind the canvas"); return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: large.canvas.layout.frame(of: 12).minY - 4))
        scroll.reflectScrolledClipView(scroll.contentView)
        await large.settle()
        checkEqual([large.canvas.page, small.canvas.page, session.page], [12, 0, 12], "only the scrolled window moves")
        session.page = 20
        await large.settle()
        checkEqual([large.canvas.page, small.canvas.page], [20, 0], "a page set from outside turns the window used last")
        session.page = 0
        await large.settle()

        // 在小窗口里拖，大窗口马上跟着变。
        await small.drag(page: 0, from: CGPoint(x: image.frame.midX, y: image.frame.midY), by: CGSize(width: 60, height: 100))
        let moved = session.markups[0].frame
        check(abs(moved.minX - image.frame.minX - 60) < 2, "the drag in the small window moved the image: \(moved)")
        await large.settle()
        for stage in [large, small] {
            let corner = CGPoint(x: moved.minX + 8, y: moved.minY + 8)
            let color = stage.picture(ofPage: 0)?.color(at: corner) ?? []
            check(color.count == 3 && color[2] > 150 && color[0] < 120, "both windows show it in the new place (\(color))")
        }

        // 打字：输入框只在一个窗口里，字两边都看得到；在另一边接着打，输入框搬过去。
        await large.click(page: 0, at: CGPoint(x: text.frame.minX + 20, y: text.frame.midY), count: 2)
        await large.settle()
        check(large.window.firstResponder is NSTextView && !(small.window.firstResponder is NSTextView), "one typing field, in the window that was clicked")
        session.setEditingText("Shared by both")
        await small.click(page: 0, at: CGPoint(x: text.frame.minX + 20, y: text.frame.midY), count: 2)
        await small.settle()
        checkEqual(session.editing?.string, "Shared by both", "going on in the other window keeps the text")
        check(small.window.firstResponder is NSTextView && !(large.window.firstResponder is NSTextView), "the typing field moved over")
        load = await small.idleLoad()
        check(load < 0.5, "typing in one of two windows comes to rest (\(load))")

        // 正在打字的那个窗口关掉：字留下来。
        small.window.contentViewController = NSViewController()
        await large.settle()
        check(!session.isEditingText, "closing the window ends typing")
        guard case .text(let kept) = session.markups[1].content else { fail("text markup changed kind"); return }
        checkEqual(kept.string, "Shared by both")
        check(session.canvas === large.canvas, "the remaining window takes over")
        load = await large.idleLoad()
        check(load < 0.5, "the remaining window rests (\(load))")
    } catch { fail("unexpected error: \(error)") }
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

        // 侧边栏的缩略图：手指点得中，VoiceOver 也摸得到，不被旁边的画布挡住。放大以后画布的内容比窗口宽，最容易挡。
        for zoomed in [false, true] {
            if zoomed { for _ in 0..<4 { stage.canvas.zoomIn() } }
            await stage.settle()
            for (page, name) in [(1, "pdf-thumbnail-2"), (0, "pdf-thumbnail-1")] {
                check(stage.isReachable(name), "\(name) can be reached by VoiceOver\(zoomed ? " when zoomed in" : "")")
                await stage.click(on: name)
                checkEqual(session.page, page, "clicking \(name) turns the page")
            }
            for name in ["pdf-export", "pdf-add-text", "pdf-pages"] { check(stage.isReachable(name), "\(name) can be reached by VoiceOver") }
        }
        stage.canvas.zoomToFit()
        await stage.settle()

        // 选中以后翻走：看不见的不删，先露出来。
        session.selection = mark.id
        session.page = 1
        await stage.settle()
        session.deleteSelection()
        checkEqual(session.markups.count, 1, "a markup that is out of sight is not deleted")
        await stage.settle()
        check(session.page == 0 && stage.canvas.visibleArea(of: 0)?.intersects(session.markups[0].frame) == true, "it is brought into view instead")
        session.deleteSelection()
        check(session.markups.isEmpty, "and can then be deleted")
    } catch { fail("unexpected error: \(error)") }
}
