import AppKit
import SkyPDF
@testable import SkyPDFEditor

/// 转屏：窗口一下子从竖的变成横的，再变回来。正在看的地方不动；打字时文字框一直露着。
@MainActor
func pdfRotationChecks() async {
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
        /// 画布以为看得见多大，要和真的一样大。CI 的机器一直显示滚动条，本机的浮着，两种都要对。
        func checkSeesWhatShows(_ name: String) {
            let shown = stage.canvasScrollView?.documentVisibleRect.size ?? .zero, seen = stage.canvas.visible.size
            check(abs(shown.width - seen.width) < 1 && abs(shown.height - seen.height) < 1,
                  "the canvas knows how much shows in \(name): it thinks \(seen), \(shown) shows")
        }
        // 正开着 PDF 插上鼠标：系统会把滚动条改成占地方的那种。
        stage.canvasScrollView?.scrollerStyle = .legacy
        checkEqual(stage.canvasScrollView?.scrollerStyle, .overlay, "scroll bars never take room from the page")
        session.page = 1
        await stage.settle()
        for (size, name) in [(landscape, "landscape"), (portrait, "portrait"), (landscape, "landscape again")] {
            stage.window.setContentSize(size)
            await stage.settle()
            checkSeesWhatShows(name)
            check(abs(top(1)) < 20, "page 2 still starts at the top in \(name) (\(top(1)), \(stage.scrollState))")
            checkEqual(stage.canvas.page, 1, "and is the current page in \(name)")
        }
        // 最后一页滚不到顶，屏幕上露得多的是前一页；转屏以后当前页还得是用户点的那一页。
        let last = session.pageSizes.count - 1
        session.page = last
        await stage.settle()
        for (size, name) in [(portrait, "portrait"), (landscape, "landscape")] {
            stage.window.setContentSize(size)
            await stage.settle()
            checkEqual(stage.canvas.page, last, "the last page is still the current one in \(name)")
        }
        session.page = 1
        await stage.settle()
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
