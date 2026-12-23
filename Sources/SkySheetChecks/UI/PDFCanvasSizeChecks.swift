import AppKit
import SkyPDF
@testable import SkyPDFEditor

/// 画布变大变小：滚动条占不占地方、转屏、键盘弹出。
@MainActor
func pdfCanvasSizeChecks() async {
    await pdfScrollBarChecks()
    await pdfRotationChecks()
}

/// 一直显示的滚动条占地方，可滚动容器报来的大小连它们也算在里面。插没插鼠标的机器都要能测，所以直接喂数字。
@MainActor
private func pdfScrollBarChecks() async {
    Checks.currentGroup = "pdf: scroll bars that are always visible take up room"
    let full = CGSize(width: 800, height: 700)
    /// 像滚动容器那样，画布每变一次就按它要的位置再报一次，直到不变。
    func settle(_ canvas: PDFCanvasModel) async {
        for _ in 0..<12 {
            canvas.scrolled(to: CGRect(origin: canvas.request?.point ?? canvas.visible.origin, size: full), content: canvas.layout.contentSize)
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    let letter = Array(repeating: CGSize(width: 595, height: 842), count: 10)

    let canvas = PDFCanvasModel(pageSizes: letter)
    await settle(canvas)
    checkEqual(canvas.visible.size, full, "scroll bars that float over the page take up nothing")
    canvas.barWidth = 17
    await settle(canvas)
    checkEqual(canvas.visible.size, CGSize(width: 783, height: 700), "plugging in a mouse makes room for the vertical bar")
    checkEqual(canvas.layout.contentSize.width, 783, "and the page fits beside it, with nothing to scroll sideways")
    canvas.setZoom(4, at: .zero)
    await settle(canvas)
    checkEqual(canvas.visible.size, CGSize(width: 783, height: 683), "zoomed in, both bars take up room")
    canvas.show(page: 9)
    canvas.show(page: 0)
    canvas.reveal(CGRect(x: 100, y: 800, width: 40, height: 20), on: 0)
    check(canvas.visible.maxY >= canvas.layout.frame(of: 0).minY + 820 * 4, "a box is revealed above the horizontal bar, not under it")
    canvas.barWidth = 0
    canvas.zoomToFit()
    await settle(canvas)
    checkEqual(canvas.visible.size, full, "unplugging it gives the room back")

    let ticket = PDFCanvasModel(pageSizes: [CGSize(width: 200, height: 100)])
    ticket.barWidth = 17
    await settle(ticket)
    checkEqual(ticket.visible.size, full, "a page that fits has no bars")
    check(ticket.isAtRest, "and the canvas comes to rest")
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
        /// 画布以为看得见多大，要和真的一样大。滚动条一直显示的机器上，它们占的地方不能算进来。
        func checkSeesWhatShows(_ name: String) {
            let shown = stage.canvasScrollView?.documentVisibleRect.size ?? .zero, seen = stage.canvas.visible.size
            check(abs(shown.width - seen.width) < 1 && abs(shown.height - seen.height) < 1,
                  "the canvas knows how much shows in \(name): it thinks \(seen), \(shown) shows, scroll bars \(stage.canvas.barWidth) wide")
        }
        session.page = 1
        await stage.settle()
        for (size, name) in [(landscape, "landscape"), (portrait, "portrait"), (landscape, "landscape again")] {
            stage.window.setContentSize(size)
            await stage.settle()
            checkSeesWhatShows(name)
            check(abs(top(1)) < 20, "page 2 still starts at the top in \(name) (\(top(1)), \(stage.scrollState))")
            checkEqual(stage.canvas.page, 1, "and is the current page in \(name)")
        }
        // 横屏打字：工具栏收起、输入框弹出，键盘再占掉一大半。
        session.addText()
        await stage.settle()
        stage.window.setContentSize(NSSize(width: 750, height: 125))
        await stage.settle()
        checkSeesWhatShows("landscape with the keyboard")
        let box = session.displayed(session.markups[0])
        let strip = stage.canvasScrollView?.documentVisibleRect ?? .zero, page = stage.canvas.layout.frame(of: box.page), zoom = stage.canvas.zoom
        let shown = CGRect(x: page.minX + box.frame.minX * zoom, y: page.minY + box.frame.minY * zoom, width: box.frame.width * zoom, height: box.frame.height * zoom)
        check(strip.insetBy(dx: -1, dy: -1).contains(shown), "the text box is in view while typing in landscape (\(shown) in \(strip), \(stage.scrollState))")
        checkEqual(stage.canvas.page, box.page, "and the page does not change")
        // 按了 Done：键盘交出去就不能再要回来，哪怕只有一下（手机上键盘会收起、弹出、再收起）。
        check(stage.window.firstResponder is NSTextView, "the text field has the keyboard while typing")
        session.finishEditing()
        var gaveUp = false, tookBack = false
        for _ in 0..<80 {
            stage.window.layoutIfNeeded()
            let types = stage.window.firstResponder is NSTextView
            if !types { gaveUp = true } else if gaveUp { tookBack = true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        check(gaveUp && !tookBack, "after Done the keyboard goes away and stays away (went \(gaveUp), came back \(tookBack))")
        stage.window.setContentSize(landscape)
        await stage.settle()
        checkEqual(stage.canvas.page, box.page)
    } catch { fail("unexpected error: \(error)") }
}
