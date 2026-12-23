import UIKit
import Vision
import XCTest

final class PDFUITests: XCTestCase {
    private static let sample = "HarborGuide"

    // MARK: - 用例

    /// 加文字、改字、加图片、撤销，关掉重开还在；导出两次，第二次换个名字、不盖第一次的；再打开导出的文件。
    @MainActor func testMarkUpReopenAndExport() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["SKYFOLIO_TEST_IMAGE"] = "Signal.png"
        app.launch()
        openPDF(Self.sample, in: app)
        removeMarkups(in: app)
        addText("Paid in full", in: app)
        let text = app.buttons["pdf-markup-text"]
        XCTAssertEqual(text.label, "Paid in full")
        app.buttons["pdf-edit-text"].tap()
        type("Approved by Mia", in: app)
        XCTAssertTrue(text.wait(for: \.label, toEqual: "Approved by Mia", timeout: 5), text.label)
        app.buttons["pdf-undo"].tap()
        XCTAssertTrue(text.wait(for: \.label, toEqual: "Paid in full", timeout: 5), text.label)
        app.buttons["pdf-redo"].tap()
        XCTAssertTrue(text.wait(for: \.label, toEqual: "Approved by Mia", timeout: 5), text.label)
        keep("PDF text selected", app)
        // 往下挪到空白处：后面加的图片落在正中，不会叠在一起；导出以后也好认字。
        drag(text, by: CGVector(dx: 0, dy: 120), in: app)
        deselect(in: app)

        addImage(in: app)
        let image = app.buttons["pdf-markup-image"]
        XCTAssertTrue(image.waitForExistence(timeout: 20), app.debugDescription)
        app.buttons["pdf-undo"].tap()
        XCTAssertTrue(image.waitForNonExistence(timeout: 5))
        app.buttons["pdf-redo"].tap()
        XCTAssertTrue(image.waitForExistence(timeout: 5))
        keep("PDF with text and image", app)

        XCTAssertTrue(saved(in: app), app.debugDescription)
        // 直接结束再启动，没有让关闭文档的逻辑替测试保存。
        app.terminate()
        app.launch()
        openPDF(Self.sample, in: app)
        XCTAssertTrue(text.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(text.label, "Approved by Mia")
        XCTAssertTrue(image.exists)

        app.buttons["pdf-export"].tap()
        let pages = app.textFields["pdf-export-pages"]
        XCTAssertTrue(pages.waitForExistence(timeout: 15), app.debugDescription)
        pages.tap()
        pages.typeText("1")
        XCTAssertTrue(app.staticTexts["pdf-export-hint"].wait(for: \.label, toEqual: "1 page will be exported.", timeout: 5))
        keep("PDF export options", app)
        confirmExport(in: app)
        // 样例所在的文件夹里事先放了一份同名文件，check-ios.sh 最后逐字节核对它和样例都没变。
        let first = saveExport(in: app)
        XCTAssertTrue(first.hasPrefix("\(Self.sample) (Annotated)"), first)
        keep("PDF saved", app)
        app.buttons["pdf-export"].tap()
        confirmExport(in: app)
        let second = saveExport(in: app)
        XCTAssertNotEqual(second, first, "The second export gets its own name")
        app.buttons["close-document"].tap()

        openPDF((first as NSString).deletingPathExtension, in: app)
        XCTAssertFalse(text.exists, "The exported file has the text drawn in, not as a draft")
        XCTAssertTrue(app.staticTexts["pdf-page-number"].wait(for: \.label, toEqual: "1 of 1", timeout: 5), "Only page 1 was exported")
        XCTAssertTrue(shows("Approved by Mia", in: app))
        keep("PDF export reopened", app)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
    }

    /// 从 PDF 切回工作簿：还是原来那个实例，活动工作表和撤销都在。
    @MainActor func testReturningToWorkbookKeepsSheetAndUndo() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        openPDF(Self.sample, in: app)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["Sheets"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Sheets"].tap()
        app.buttons["file-Arithmetic.xlsx"].tap()
        let sheets = app.buttons["sheet-picker"]
        XCTAssertTrue(sheets.waitForExistence(timeout: 20), app.debugDescription)
        sheets.tap()
        app.buttons["Sheet2"].tap()
        XCTAssertTrue(sheets.wait(for: \.label, toEqual: "Sheet2", timeout: 5), sheets.label)
        let cell = app.buttons["cell-B3"]
        XCTAssertTrue(cell.waitForExistence(timeout: 5), app.debugDescription)
        let before = cell.value as? String ?? ""
        cell.tap()
        let input = app.textFields["formula-input"]
        input.tap()
        input.typeText("731\n")
        XCTAssertTrue(becomes("731", in: cell), "\(String(describing: cell.value))")
        XCTAssertTrue(app.staticTexts["save-status"].wait(for: \.label, toEqual: "Saved", timeout: 60), app.debugDescription)

        tab("\(Self.sample).pdf", in: app).tap()
        XCTAssertTrue(app.buttons["pdf-add-text"].waitForExistence(timeout: 20), app.debugDescription)
        tab("Arithmetic.xlsx", in: app).tap()
        XCTAssertTrue(sheets.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertEqual(sheets.label, "Sheet2", "The active sheet is kept")
        XCTAssertTrue(becomes("731", in: cell), "\(String(describing: cell.value))")
        app.buttons["workbook-options"].tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(undo.isEnabled, "The undo history is kept")
        undo.tap()
        XCTAssertTrue(becomes(before, in: cell), "\(String(describing: cell.value))")
        XCTAssertTrue(app.staticTexts["save-status"].wait(for: \.label, toEqual: "Saved", timeout: 60), app.debugDescription)
        app.buttons["close-workbook"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
    }

    /// 横屏、竖屏：缩略图能跳页，工具都点得到，打字时文字框露在输入框上面。
    /// check-ios.sh 用浅色、深色各跑一遍，深浅由模拟器设好，经环境变量告诉这里。
    @MainActor func testRotationAndThumbnails() throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        defer { device.orientation = .portrait }
        let appearance = ProcessInfo.processInfo.environment["SKYFOLIO_APPEARANCE"] ?? "light"
        let app = XCUIApplication()
        app.launch()
        openPDF(Self.sample, in: app)
        XCTAssertEqual(try isDark(app.buttons["pdf-pages"]), appearance == "dark", "The toolbar follows the \(appearance) appearance")
        removeMarkups(in: app)
        keep("PDF \(appearance) portrait", app)
        goToPage(2, in: app, screenshot: "PDF \(appearance) pages")
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            let name = "\(appearance) \(orientation == .portrait ? "portrait" : "landscape")"
            device.orientation = orientation
            checkTools(in: app)
            keep("PDF \(name) tools", app)
            app.buttons["pdf-add-text"].tap()
            type("Note \(name)", in: app, whileTyping: {
                let editor = app.textViews["pdf-text-editor"].frame
                let box = markup("Note \(name)", in: app).frame
                keep("PDF \(name) typing", app)
                // 小手机横过来，键盘和输入框就占满了高度，页面露不出来，只核对能打字。
                if app.frame.height > 600 { XCTAssertLessThan(box.midY, editor.minY, "The text box stays above the keyboard panel") }
            })
            XCTAssertTrue(app.buttons["pdf-font-size"].isHittable, app.debugDescription)
            keep("PDF \(name) selected", app)
            deselect(in: app)
        }
        removeMarkups(in: app)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
    }

    /// 字还没点「Done」就切到别的文件、切到后台、或者 App 当场被结束，那几个字也要在。原文件始终不变。
    @MainActor func testUnfinishedTextSurvivesSwitchingAndBackground() throws {
        continueAfterFailure = false
        let pdf = try makePDF("Switch Test")
        defer { try? FileManager.default.removeItem(at: pdf) }
        let original = try Data(contentsOf: pdf)
        let app = XCUIApplication()
        app.open(pdf)
        XCTAssertTrue(app.buttons["pdf-add-text"].waitForExistence(timeout: 40), app.debugDescription)
        app.buttons["close-document"].tap()
        // 再开一份 Markdown，顶上就有两个标签可以来回切。
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
        app.buttons["Markdown"].tap()
        app.buttons["file-Preview.md"].tap()
        let heading = app.webViews.firstMatch.staticTexts["Harbor Ledger"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 25), app.debugDescription)
        let pdfTab = tab(pdf.lastPathComponent, in: app)
        pdfTab.tap()
        XCTAssertTrue(app.buttons["pdf-add-text"].waitForExistence(timeout: 15), app.debugDescription)

        startText("Half typed", in: app)
        tab("Preview.md", in: app).tap()
        XCTAssertTrue(heading.waitForExistence(timeout: 25), app.debugDescription)
        pdfTab.tap()
        XCTAssertTrue(markup("Half typed", in: app).waitForExistence(timeout: 15), app.debugDescription)

        deselect(in: app)
        startText("Left in background", in: app)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        Thread.sleep(forTimeInterval: 2)
        app.terminate()
        app.open(pdf)
        XCTAssertTrue(markup("Left in background", in: app).waitForExistence(timeout: 40), app.debugDescription)
        XCTAssertTrue(markup("Half typed", in: app).exists)

        // 打字途中隔两秒存一次草稿。直接结束，不给它收尾的机会，和崩溃一样。
        startText("Before a crash", in: app)
        Thread.sleep(forTimeInterval: 5)
        app.terminate()
        app.open(pdf)
        XCTAssertTrue(markup("Before a crash", in: app).waitForExistence(timeout: 40), app.debugDescription)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: pdf), original, "The original PDF is never written")
    }

    /// 别的 App 改了原文件：标注留着，提示核对位置；确认过就不再提示。文件改了名，标注也跟着走。
    @MainActor func testChangedOriginalKeepsMarkups() throws {
        continueAfterFailure = false
        let pdf = try makePDF("First edition")
        let renamed = pdf.deletingLastPathComponent().appendingPathComponent("Renamed \(pdf.lastPathComponent)")
        defer { for url in [pdf, renamed] { try? FileManager.default.removeItem(at: url) } }
        let app = XCUIApplication()
        app.open(pdf)
        XCTAssertTrue(app.buttons["pdf-add-text"].waitForExistence(timeout: 40), app.debugDescription)
        addText("Check me", in: app)
        XCTAssertTrue(saved(in: app))
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
        try pdfData("Second edition").write(to: pdf)
        app.open(pdf)
        let notice = app.staticTexts["pdf-source-changed"]
        XCTAssertTrue(notice.waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertEqual(app.buttons["pdf-markup-text"].label, "Check me")
        keep("PDF original changed", app)
        app.buttons["pdf-accept-changed"].tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 5))
        XCTAssertTrue(saved(in: app))
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
        app.open(pdf)
        XCTAssertTrue(app.buttons["pdf-markup-text"].waitForExistence(timeout: 20))
        XCTAssertFalse(notice.exists)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
        try FileManager.default.moveItem(at: pdf, to: renamed)
        app.open(renamed)
        XCTAssertTrue(markup("Check me", in: app).waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertFalse(notice.exists)
        app.buttons["close-document"].tap()
    }

    /// 原文件变短了，用户还没确认位置：标注原来在第几页、什么位置都还记着，原文件换回来就回到原处。
    @MainActor func testUnconfirmedPositionsAreKept() throws {
        continueAfterFailure = false
        let long = pdfData("Two pages", pages: 2)
        let pdf = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        try long.write(to: pdf)
        defer { try? FileManager.default.removeItem(at: pdf) }
        let app = XCUIApplication()
        func reopen() {
            app.open(pdf)
            XCTAssertTrue(app.buttons["pdf-add-text"].waitForExistence(timeout: 40), app.debugDescription)
        }
        func close() {
            XCTAssertTrue(saved(in: app), app.debugDescription)
            app.buttons["close-document"].tap()
            XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
        }
        let notice = app.staticTexts["pdf-source-changed"]
        reopen()
        goToPage(2, in: app)
        addText("On page two", in: app)
        close()

        try pdfData("One page").write(to: pdf)
        reopen()
        XCTAssertTrue(notice.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(markup("On page two", in: app).waitForExistence(timeout: 10))
        // 不点 OK，另加一条，草稿会再存一次。
        app.buttons["pdf-add-text"].tap()
        type("Added later", in: app)
        close()
        reopen()
        XCTAssertTrue(notice.waitForExistence(timeout: 10), "The positions are still unconfirmed")
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))

        try long.write(to: pdf)
        reopen()
        XCTAssertFalse(notice.waitForExistence(timeout: 3), "This is the file the markups were placed on")
        goToPage(2, in: app)
        let box = markup("On page two", in: app)
        XCTAssertTrue(box.waitForExistence(timeout: 10), app.debugDescription)
        let page = app.descendants(matching: .any)["pdf-page-2"].frame
        XCTAssertTrue(page.contains(CGPoint(x: box.frame.midX, y: box.frame.midY)), "\(box.frame) on page 2 at \(page)")
        keep("PDF positions restored", app)
        app.buttons["close-document"].tap()
    }

    /// 打不开要说原因，不能停在空白页。
    @MainActor func testUnreadablePDFExplainsWhy() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        try Data("not a pdf".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let app = XCUIApplication()
        app.open(url)
        let reason = app.alerts.staticTexts["SkyFolio couldn’t read this PDF."]
        XCTAssertTrue(reason.waitForExistence(timeout: 40), app.debugDescription)
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
    }

    // MARK: - 首页

    @MainActor private func openPDF(_ name: String, in app: XCUIApplication) {
        // 首页的列表很长时，下面的行还没建出来。按类型筛一下，PDF 就都在屏幕上。
        let filter = app.buttons["PDF"]
        XCTAssertTrue(filter.waitForExistence(timeout: 15), app.debugDescription)
        filter.tap()
        let entry = app.buttons["file-\(name).pdf"]
        XCTAssertTrue(entry.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        entry.tap()
        XCTAssertTrue(app.buttons["pdf-add-text"].waitForExistence(timeout: 25), app.debugDescription)
    }

    /// 顶上的文件标签。
    @MainActor private func tab(_ file: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", file)).firstMatch
    }

    @MainActor private func goToPage(_ page: Int, in app: XCUIApplication, screenshot: String? = nil) {
        // 宽窗口的缩略图一直在侧边，窄的要点开。
        let thumbnail = app.buttons["pdf-thumbnail-\(page)"]
        if !thumbnail.waitForExistence(timeout: 2) { app.buttons["pdf-pages"].tap() }
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 5), app.debugDescription)
        if let screenshot { keep(screenshot, app) }
        // 按位置点：iPad 侧边栏里的缩略图，XCTest 说它点不到（2026-12-24，iPadOS 26.5），真点下去有没有反应由页码来核对。
        thumbnail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let number = app.staticTexts["pdf-page-number"]
        let arrived = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "\(page) of "), object: number)
        XCTAssertEqual(XCTWaiter.wait(for: [arrived], timeout: 5), .completed, app.debugDescription)
    }

    /// 等格子变成这个值。空格子的 value 可能是 nil，也可能是空字符串。
    @MainActor private func becomes(_ value: String, in cell: XCUIElement) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while (cell.value as? String ?? "") != value {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return true
    }

    // MARK: - 编辑

    @MainActor private func addText(_ string: String, in app: XCUIApplication) {
        app.buttons["pdf-add-text"].tap()
        type(string, in: app)
        XCTAssertTrue(app.buttons["pdf-markup-text"].waitForExistence(timeout: 5), app.debugDescription)
    }

    /// 输入框一出现就全选着，直接打字会换掉原来的。
    @MainActor private func type(_ string: String, in app: XCUIApplication, whileTyping: @MainActor () -> Void = {}) {
        let editor = app.textViews["pdf-text-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10), app.debugDescription)
        focus(editor)
        editor.typeText(string)
        XCTAssertEqual(editor.value as? String, string)
        whileTyping()
        app.buttons["pdf-text-done"].tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
    }

    /// 上一次没跑完会留下草稿，清掉了重跑才不会接着上次的。
    @MainActor private func removeMarkups(in app: XCUIApplication) {
        let markups = app.buttons.matching(NSPredicate(format: "identifier IN %@", ["pdf-markup-text", "pdf-markup-image"]))
        while markups.firstMatch.exists {
            let count = markups.count
            markups.firstMatch.tap()
            app.buttons["pdf-delete"].tap()
            let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count < %d", count), object: markups)
            XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 5), .completed, app.debugDescription)
        }
    }

    /// 打几个字，不点「Done」。
    @MainActor private func startText(_ string: String, in app: XCUIApplication) {
        app.buttons["pdf-add-text"].tap()
        let editor = app.textViews["pdf-text-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10), app.debugDescription)
        focus(editor)
        editor.typeText(string)
        keep("PDF typing \(string)", app)
    }

    @MainActor private func markup(_ string: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "pdf-markup-text", string)).firstMatch
    }

    @MainActor private func focus(_ editor: XCUIElement) {
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: editor)
        XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 10), .completed, "The text box takes the keyboard on its own")
    }

    /// 窄屏选中一项时，底栏换成那一项的按钮，取消选中才有「加图片」和「导出」。宽屏没有这个按钮，点画布边上的空白。
    @MainActor private func deselect(in app: XCUIApplication) {
        let done = app.buttons["pdf-deselect"]
        if done.exists { done.tap() }
        else { app.scrollViews["pdf-canvas"].coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5)).tap() }
        XCTAssertTrue(app.buttons["pdf-delete"].waitForNonExistence(timeout: 5), app.debugDescription)
    }

    @MainActor private func drag(_ element: XCUIElement, by offset: CGVector, in app: XCUIApplication) {
        let before = element.frame
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(offset))
        let deadline = Date().addingTimeInterval(5)
        while abs(element.frame.minY - before.minY - offset.dy) > 12, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertEqual(element.frame.minY - before.minY, offset.dy, accuracy: 12, "\(before) moved to \(element.frame)")
    }

    /// 转屏以后每个按钮都还在屏幕里、点得到。
    @MainActor private func checkTools(in app: XCUIApplication) {
        for id in ["close-document", "pdf-pages", "pdf-add-text", "pdf-add-image", "pdf-undo", "pdf-export"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 10), "\(id)\n\(app.debugDescription)")
            XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(button.frame), "\(id) at \(button.frame) in \(app.frame)")
        }
    }

    @MainActor private func saved(in app: XCUIApplication) -> Bool {
        app.staticTexts["pdf-draft-status"].wait(for: \.label, toEqual: "Markups saved on this device", timeout: 20)
    }

    // MARK: - 系统面板

    /// 不碰系统相册，也不走「文件」选择器（见 MobilePDFEditor.chooseFile）。
    @MainActor private func addImage(in app: XCUIApplication) {
        app.buttons["pdf-add-image"].tap()
        let files = app.alerts.buttons["Files"]
        XCTAssertTrue(files.waitForExistence(timeout: 10), app.debugDescription)
        keep("PDF add image", app)
        files.tap()
    }

    /// 导出会丢什么要在后台查，查完按钮才能点。
    @MainActor private func confirmExport(in app: XCUIApplication) {
        let confirm = app.buttons["pdf-export-confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(confirm.wait(for: \.isEnabled, toEqual: true, timeout: 20), app.debugDescription)
        confirm.tap()
    }

    /// 选样例所在的文件夹存进去，返回存成的文件名。文件夹选择器一开始就停在那里。
    @MainActor private func saveExport(in app: XCUIApplication) -> String {
        let choose = app.buttons["pdf-choose-folder"]
        XCTAssertTrue(choose.waitForExistence(timeout: 30), app.debugDescription)
        keep("PDF ready", app)
        choose.tap()
        let open = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "DOCPicker.actionButton", "Open")).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 60), app.debugDescription)
        for _ in 0..<5 {
            if open.wait(for: \.isEnabled, toEqual: true, timeout: 5) { break }
            stepTowardsLocalFiles(in: app)
        }
        keep("PDF folder picker", app)
        XCTAssertTrue(open.isEnabled, app.debugDescription)
        open.tap()
        let saved = app.staticTexts["pdf-saved"]
        XCTAssertTrue(saved.waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(choose.waitForNonExistence(timeout: 10))
        let parts = saved.label.components(separatedBy: CharacterSet(charactersIn: "“”"))
        XCTAssertEqual(parts.count, 3, saved.label)
        return parts.count == 3 ? parts[1] : ""
    }

    /// 「文件」面板记得上次的位置：每次按当前停在哪里走一步，和 WorkbookUITests 的走法一样。
    @MainActor private func stepTowardsLocalFiles(in app: XCUIApplication) {
        let names = ["On My iPhone", "On My iPad"]
        let phoneBack = app.buttons["BackButton"]
        let padBack = app.buttons["DOC.navBarButton.backInHistory"]
        let local = app.cells.matching(NSPredicate(format: "label IN %@", names)).firstMatch
        let browse = app.buttons["Browse"]
        if phoneBack.isHittable, names.contains(phoneBack.label) { phoneBack.tap() }
        else if padBack.isHittable, padBack.isEnabled, app.buttons["SkyFolio, Actions Menu"].exists { padBack.tap() }
        else if local.isHittable { local.tap() }
        else if browse.isHittable { browse.tap() }
    }

    // MARK: - 核对

    @MainActor private func keep(_ name: String, _ app: XCUIApplication) {
        // 拍整个屏幕：横屏时 app.screenshot() 会切掉一截。
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// 工具栏这一块的平均亮度。深色模式没生效时画面照样能过别的检查，所以单独看一眼。
    @MainActor private func isDark(_ element: XCUIElement) throws -> Bool {
        let image = try XCTUnwrap(element.screenshot().image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel[0..<3].reduce(0) { $0 + Int($1) } < 3 * 128
    }

    /// 页面是一张图，读不到里面的字，用文字识别看画出来没有。页面在后台画，多等几次。
    @MainActor private func shows(_ expected: String, in app: XCUIApplication) -> Bool {
        let deadline = Date().addingTimeInterval(20)
        repeat {
            if let image = app.screenshot().image.cgImage {
                let request = VNRecognizeTextRequest()
                try? VNImageRequestHandler(cgImage: image).perform([request])
                let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                if text.localizedCaseInsensitiveContains(expected) { return true }
            }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < deadline
        return false
    }

    private func makePDF(_ title: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        try pdfData(title).write(to: url)
        return url
    }

    private func pdfData(_ title: String, pages: Int = 1) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            for _ in 1..<pages { context.beginPage() }
            context.beginPage()
            (title as NSString).draw(at: CGPoint(x: 72, y: 72), withAttributes: [.font: UIFont.systemFont(ofSize: 24)])
        }
    }
}
