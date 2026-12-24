import UIKit
import Vision
import XCTest

final class PDFUITests: XCTestCase {
    private static let sample = "HarborGuide"

    /// 断言失败会直接中断用例，defer 不执行。横竖屏在这里恢复，一条失败才不会连累后面的。
    override func setUp() async throws { await MainActor.run { XCUIDevice.shared.orientation = .portrait } }
    override func tearDown() async throws { await MainActor.run { XCUIDevice.shared.orientation = .portrait } }

    // MARK: - 用例

    /// 加文字、改字、加图片、撤销，关掉重开还在；导出，再打开导出的文件。
    /// check-ios.sh 事先放了一份和导出同名的文件，跑完核对导出换了名字、那一份和样例都没变。
    @MainActor func testMarkUpReopenAndExport() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["SKYFOLIO_TEST_IMAGE"] = "Signal.png"
        app.launch()
        openPDF(Self.sample, in: app)
        removeMarkups(in: app)
        addText("Paid in full", in: app)
        // 键盘收了又弹回来过（iOS 18.6，2026-12-24）：底栏跟着上下滑，紧接着的一下就点歪了。
        let calm = Date().addingTimeInterval(1.2)
        while Date() < calm { XCTAssertFalse(app.keyboards.firstMatch.exists, "The keyboard stays down after Done") }
        let text = app.buttons["pdf-markup-text"]
        XCTAssertEqual(text.label, "Paid in full")
        app.buttons["pdf-edit-text"].tap()
        type("Approved by Mia", in: app)
        XCTAssertTrue(text.has(\.label, "Approved by Mia", within: 5), text.label)
        app.buttons["pdf-undo"].tap()
        XCTAssertTrue(text.has(\.label, "Paid in full", within: 5), text.label)
        app.buttons["pdf-redo"].tap()
        XCTAssertTrue(text.has(\.label, "Approved by Mia", within: 5), text.label)
        keep("PDF text selected", app)
        // 往下挪到空白处：后面加的图片落在正中，不会叠在一起；导出以后也好认字。
        drag(text, by: CGVector(dx: 0, dy: 120), in: app)
        deselect(in: app)

        addImage(in: app)
        let image = app.buttons["pdf-markup-image"]
        XCTAssertTrue(image.appears(within: 20), app.debugDescription)
        app.buttons["pdf-undo"].tap()
        XCTAssertTrue(image.disappears(within: 5))
        app.buttons["pdf-redo"].tap()
        XCTAssertTrue(image.appears(within: 5))
        keep("PDF with text and image", app)

        XCTAssertTrue(saved(in: app), app.debugDescription)
        // 直接结束再启动，没有让关闭文档的逻辑替测试保存。
        app.terminate()
        app.launch()
        openPDF(Self.sample, in: app)
        XCTAssertTrue(text.appears(within: 10), app.debugDescription)
        XCTAssertEqual(text.label, "Approved by Mia")
        XCTAssertTrue(image.exists)

        app.buttons["pdf-export"].tap()
        let pages = app.textFields["pdf-export-pages"]
        XCTAssertTrue(pages.appears(within: 15), app.debugDescription)
        pages.tap()
        pages.typeText("1")
        XCTAssertTrue(app.staticTexts["pdf-export-hint"].has(\.label, "1 page will be exported.", within: 5))
        keep("PDF export options", app)
        confirmExport(in: app)
        let name = saveExport(in: app)
        XCTAssertTrue(name.hasPrefix("\(Self.sample) (Annotated)"), name)
        keep("PDF saved", app)
        app.buttons["close-document"].tap()

        openPDF((name as NSString).deletingPathExtension, in: app)
        XCTAssertFalse(text.exists, "The exported file has the text drawn in, not as a draft")
        XCTAssertTrue(app.staticTexts["pdf-page-number"].has(\.label, "1 of 1", within: 20), "Only page 1 was exported")
        XCTAssertTrue(shows("Approved by Mia", in: app))
        keep("PDF export reopened", app)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].appears(within: 10))
    }

    /// 字还没点「Done」就从标签切走，那几个字也要在。切回工作簿还是原来那个实例：活动工作表和撤销都在。
    @MainActor func testSwitchingDocumentsKeepsWork() throws {
        continueAfterFailure = false
        let pdf = try makePDF("Switch Test")
        defer { try? FileManager.default.removeItem(at: pdf) }
        let original = try Data(contentsOf: pdf)
        let app = XCUIApplication()
        app.open(pdf)
        XCTAssertTrue(app.buttons["pdf-add-text"].appears(within: 40), app.debugDescription)
        app.buttons["close-document"].tap()
        openPDF(Self.sample, in: app)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["Sheets"].appears(within: 10), app.debugDescription)
        app.buttons["Sheets"].tap()
        app.buttons["file-Arithmetic.xlsx"].tap()
        let sheets = app.buttons["sheet-picker"]
        XCTAssertTrue(sheets.appears(within: 20), app.debugDescription)
        sheets.tap()
        app.buttons["Sheet2"].tap()
        XCTAssertTrue(sheets.has(\.label, "Sheet2", within: 5), sheets.label)
        let cell = app.buttons["cell-B3"]
        XCTAssertTrue(cell.appears(within: 5), app.debugDescription)
        let before = cell.value as? String ?? ""
        cell.tap()
        let input = app.textFields["formula-input"]
        input.tap()
        input.typeText("731\n")
        XCTAssertTrue(becomes("731", in: cell), "\(String(describing: cell.value))")
        XCTAssertTrue(app.staticTexts["save-status"].has(\.label, "Saved", within: 60), app.debugDescription)

        // 工作簿 → PDF，打到一半 → 工作簿。
        switchTab(to: pdf.lastPathComponent, in: app)
        XCTAssertTrue(app.buttons["pdf-add-text"].appears(within: 20), app.debugDescription)
        startText("Half typed", in: app)
        switchTab(to: "Arithmetic.xlsx", in: app)
        XCTAssertTrue(sheets.appears(within: 20), app.debugDescription)
        XCTAssertEqual(sheets.label, "Sheet2", "The active sheet is kept")
        XCTAssertTrue(becomes("731", in: cell), "\(String(describing: cell.value))")
        app.buttons["workbook-options"].tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.appears(within: 5), app.debugDescription)
        XCTAssertTrue(undo.isEnabled, "The undo history is kept")
        undo.tap()
        XCTAssertTrue(becomes(before, in: cell), "\(String(describing: cell.value))")
        XCTAssertTrue(app.staticTexts["save-status"].has(\.label, "Saved", within: 60), app.debugDescription)

        // PDF，打到一半 → 另一份 PDF。
        switchTab(to: pdf.lastPathComponent, in: app)
        XCTAssertTrue(markup("Half typed", in: app).appears(within: 15), app.debugDescription)
        deselect(in: app)
        startText("Typed again", in: app)
        switchTab(to: "\(Self.sample).pdf", in: app)
        XCTAssertTrue(app.navigationBars["\(Self.sample).pdf"].appears(within: 15), app.debugDescription)
        switchTab(to: pdf.lastPathComponent, in: app)
        XCTAssertTrue(markup("Typed again", in: app).appears(within: 15), app.debugDescription)
        XCTAssertTrue(markup("Half typed", in: app).exists)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].appears(within: 10))
        XCTAssertEqual(try Data(contentsOf: pdf), original, "The original PDF is never written")
    }

    /// 横屏、竖屏、深色：缩略图能跳页，工具都点得到，打字时文字框露在输入框上面。
    @MainActor func testRotationAndDarkMode() throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let app = XCUIApplication()
        app.launch()
        openPDF(Self.sample, in: app)
        XCTAssertFalse(try isDark(app.buttons["pdf-pages"]))
        removeMarkups(in: app)
        goToPage(2, in: app, screenshot: "PDF pages")
        device.orientation = .landscapeLeft
        checkTools(in: app)
        let page = app.descendants(matching: .any)["pdf-page-2"].frame, tools = app.buttons["pdf-pages"].frame
        XCTAssertLessThan(abs(page.minY - tools.maxY), 60, "Page 2 stays at the top after rotating: \(page) below \(tools)")
        tryTools("landscape", in: app)
        device.orientation = .portrait
        tryTools("portrait", in: app)
        XCTAssertTrue(saved(in: app))
        app.terminate()

        app.launchEnvironment["SKYFOLIO_TEST_APPEARANCE"] = "dark"
        app.launch()
        openPDF(Self.sample, in: app)
        XCTAssertTrue(try isDark(app.buttons["pdf-pages"]), "The toolbar follows the dark appearance")
        tryTools("dark", in: app)
        removeMarkups(in: app)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].appears(within: 10))
    }

    /// 打字打到一半切到后台再被系统结束，或者当场被结束，那几个字也要在。
    @MainActor func testUnfinishedTextSurvivesBackgroundAndCrash() throws {
        continueAfterFailure = false
        let pdf = try makePDF("Crash Test")
        defer { try? FileManager.default.removeItem(at: pdf) }
        let app = XCUIApplication()
        app.open(pdf)
        XCTAssertTrue(app.buttons["pdf-add-text"].appears(within: 40), app.debugDescription)
        startText("Left in background", in: app)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        Thread.sleep(forTimeInterval: 2)
        app.terminate()
        app.open(pdf)
        XCTAssertTrue(markup("Left in background", in: app).appears(within: 40), app.debugDescription)

        // 打字途中隔两秒存一次草稿。直接结束，不给它收尾的机会，和崩溃一样。
        startText("Before a crash", in: app)
        Thread.sleep(forTimeInterval: 4)
        app.terminate()
        app.open(pdf)
        XCTAssertTrue(markup("Before a crash", in: app).appears(within: 40), app.debugDescription)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].appears(within: 10))
    }

    /// 别的 App 改了原文件：标注留着，提示核对位置。确认以前，原来在第几页、什么位置都记着，原文件换回来就回到原处；
    /// 确认以后不再提示。文件改了名，标注也跟着走。
    @MainActor func testChangedOriginalKeepsMarkups() throws {
        continueAfterFailure = false
        let long = pdfData("Two pages", pages: 2), short = pdfData("One page")
        let folder = FileManager.default.temporaryDirectory
        let pdf = folder.appendingPathComponent("\(UUID().uuidString).pdf"), renamed = folder.appendingPathComponent("\(UUID().uuidString).pdf")
        defer { for url in [pdf, renamed] { try? FileManager.default.removeItem(at: url) } }
        try long.write(to: pdf)
        let app = XCUIApplication()
        let notice = app.staticTexts["pdf-source-changed"]
        func reopen(with bytes: Data? = nil) throws {
            app.buttons["close-document"].tap()
            XCTAssertTrue(app.buttons["new-file"].appears(within: 10))
            try bytes?.write(to: pdf)
            openPDF(pdf.deletingPathExtension().lastPathComponent, in: app)
        }
        app.open(pdf)
        XCTAssertTrue(app.buttons["pdf-add-text"].appears(within: 40), app.debugDescription)
        goToPage(2, in: app)
        addText("On page two", in: app)
        XCTAssertTrue(saved(in: app), app.debugDescription)

        // 变成一页，不点 OK 又加一条：草稿再存一次，原来的位置也不能丢。
        try reopen(with: short)
        XCTAssertTrue(notice.appears(within: 10), app.debugDescription)
        XCTAssertTrue(markup("On page two", in: app).appears(within: 10))
        keep("PDF original changed", app)
        app.buttons["pdf-add-text"].tap()
        type("Added later", in: app)
        XCTAssertTrue(saved(in: app), app.debugDescription)

        try reopen(with: long)
        XCTAssertFalse(notice.exists, "This is the file the markups were placed on")
        goToPage(2, in: app)
        let box = markup("On page two", in: app)
        XCTAssertTrue(box.appears(within: 10), app.debugDescription)
        let page = app.descendants(matching: .any)["pdf-page-2"].frame
        XCTAssertTrue(page.contains(CGPoint(x: box.frame.midX, y: box.frame.midY)), "\(box.frame) on page 2 at \(page)")
        keep("PDF positions restored", app)

        try reopen(with: short)
        XCTAssertTrue(notice.appears(within: 10), app.debugDescription)
        app.buttons["pdf-accept-changed"].tap()
        XCTAssertTrue(notice.disappears(within: 5))
        XCTAssertTrue(saved(in: app))
        try reopen()
        XCTAssertTrue(markup("On page two", in: app).appears(within: 10), app.debugDescription)
        XCTAssertFalse(notice.exists)

        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].appears(within: 10))
        try FileManager.default.moveItem(at: pdf, to: renamed)
        app.open(renamed)
        XCTAssertTrue(markup("On page two", in: app).appears(within: 40), app.debugDescription)
        XCTAssertFalse(notice.exists)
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
        XCTAssertTrue(reason.appears(within: 40), app.debugDescription)
        app.alerts.buttons["OK"].tap()
        XCTAssertTrue(app.buttons["new-file"].appears(within: 10))
    }

    // MARK: - 首页

    @MainActor private func openPDF(_ name: String, in app: XCUIApplication) {
        // 首页的列表很长时，下面的行还没建出来。按类型筛一下，PDF 就都在屏幕上。
        let filter = app.buttons["PDF"]
        XCTAssertTrue(filter.appears(within: 15), app.debugDescription)
        filter.tap()
        let entry = app.buttons["file-\(name).pdf"]
        if !entry.has(\.isHittable, true, within: 10) { app.swipeUp() }
        XCTAssertTrue(entry.has(\.isHittable, true, within: 10), app.debugDescription)
        entry.tap()
        XCTAssertTrue(app.buttons["pdf-add-text"].appears(within: 25), app.debugDescription)
    }

    /// 点顶上的文件标签。标签比屏幕宽的时候，要先横着滚到它。
    @MainActor private func switchTab(to file: String, in app: XCUIApplication) {
        let label = NSPredicate(format: "label CONTAINS %@", file)
        let tab = app.buttons.matching(label).firstMatch
        XCTAssertTrue(tab.appears(within: 10), app.debugDescription)
        let strip = app.scrollViews.containing(label).firstMatch
        for _ in 0..<4 where !app.frame.contains(tab.frame) {
            if tab.frame.midX > app.frame.midX { strip.swipeLeft() } else { strip.swipeRight() }
        }
        tab.tap()
    }

    @MainActor private func goToPage(_ page: Int, in app: XCUIApplication, screenshot: String? = nil) {
        // 宽窗口的缩略图一直在侧边，窄的要点开。
        let thumbnail = app.buttons["pdf-thumbnail-\(page)"]
        if !thumbnail.appears(within: 2) { app.buttons["pdf-pages"].tap() }
        XCTAssertTrue(thumbnail.appears(within: 5), app.debugDescription)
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
        XCTAssertTrue(app.buttons["pdf-markup-text"].appears(within: 5), app.debugDescription)
    }

    /// 输入框一出现就全选着，直接打字会换掉原来的。
    @MainActor private func type(_ string: String, in app: XCUIApplication, whileTyping: @MainActor () -> Void = {}) {
        let editor = app.textViews["pdf-text-editor"]
        XCTAssertTrue(editor.appears(within: 10), app.debugDescription)
        focus(editor)
        editor.typeText(string)
        XCTAssertEqual(editor.value as? String, string)
        whileTyping()
        app.buttons["pdf-text-done"].tap()
        XCTAssertTrue(editor.disappears(within: 5))
        // 键盘还在收的时候底栏也在滑，等它停稳再点别的。
        XCTAssertTrue(app.keyboards.firstMatch.disappears(within: 10), app.debugDescription)
        settle(app.buttons["pdf-undo"])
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
        XCTAssertTrue(editor.appears(within: 10), app.debugDescription)
        focus(editor)
        editor.typeText(string)
        keep("PDF typing \(string)", app)
    }

    @MainActor private func markup(_ string: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "pdf-markup-text", string)).firstMatch
    }

    /// 连着两次读到同一个位置才算停稳，最多等 5 秒。
    @MainActor private func settle(_ element: XCUIElement) {
        let deadline = Date().addingTimeInterval(5)
        var last = CGRect.null
        while element.frame != last, Date() < deadline {
            last = element.frame
            Thread.sleep(forTimeInterval: 0.2)
        }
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
        XCTAssertTrue(app.buttons["pdf-delete"].disappears(within: 5), app.debugDescription)
    }

    @MainActor private func drag(_ element: XCUIElement, by offset: CGVector, in app: XCUIApplication) {
        let before = element.frame
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(offset))
        let deadline = Date().addingTimeInterval(5)
        while abs(element.frame.minY - before.minY - offset.dy) > 12, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertEqual(element.frame.minY - before.minY, offset.dy, accuracy: 12, "\(before) moved to \(element.frame)")
    }

    /// 每个按钮都点得到；加一条文字，打字时、打完以后各看一眼。
    @MainActor private func tryTools(_ name: String, in app: XCUIApplication) {
        checkTools(in: app)
        keep("PDF \(name) tools", app)
        app.buttons["pdf-add-text"].tap()
        type("Note \(name)", in: app, whileTyping: {
            let editor = app.textViews["pdf-text-editor"].frame
            let box = markup("Note \(name)", in: app).frame
            keep("PDF \(name) typing", app)
            let canvas = app.scrollViews["pdf-canvas"].frame
            XCTAssertLessThan(box.midY, editor.minY, "The text box stays above the keyboard panel")
            XCTAssertGreaterThan(box.midY, canvas.minY, "The text box stays inside the canvas at \(canvas)")
        })
        keep("PDF \(name) selected", app)
        // 按位置点：iOS 18 上 XCTest 说这个菜单点不到，界面上没有东西挡着它（2026-12-24）。能不能用，由字号变没变来核对。
        let size = app.buttons["pdf-font-size"].firstMatch
        size.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let larger = app.buttons["24"]
        XCTAssertTrue(larger.appears(within: 5), app.debugDescription)
        larger.tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "24"), object: size)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed, "\(String(describing: size.value))")
        deselect(in: app)
    }

    /// 转屏以后每个按钮都还在屏幕里、点得到。
    @MainActor private func checkTools(in app: XCUIApplication) {
        for id in ["close-document", "pdf-pages", "pdf-add-text", "pdf-add-image", "pdf-undo", "pdf-export"] {
            let button = app.buttons[id]
            XCTAssertTrue(button.has(\.isHittable, true, within: 10), "\(id)\n\(app.debugDescription)")
            XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(button.frame), "\(id) at \(button.frame) in \(app.frame)")
        }
    }

    @MainActor private func saved(in app: XCUIApplication) -> Bool {
        app.staticTexts["pdf-draft-status"].has(\.label, "Markups saved on this device", within: 20)
    }

    // MARK: - 系统面板

    /// 不碰系统相册，也不走「文件」选择器（见 MobilePDFEditor.chooseFile）。
    @MainActor private func addImage(in app: XCUIApplication) {
        app.buttons["pdf-add-image"].tap()
        let files = app.alerts.buttons["Files"]
        XCTAssertTrue(files.appears(within: 10), app.debugDescription)
        keep("PDF add image", app)
        files.tap()
    }

    /// 导出会丢什么要在后台查，查完按钮才能点。
    @MainActor private func confirmExport(in app: XCUIApplication) {
        let confirm = app.buttons["pdf-export-confirm"]
        XCTAssertTrue(confirm.appears(within: 15), app.debugDescription)
        XCTAssertTrue(confirm.has(\.isEnabled, true, within: 20), app.debugDescription)
        confirm.tap()
    }

    /// 选样例所在的文件夹存进去，返回存成的文件名。文件夹选择器一开始就停在那里。
    @MainActor private func saveExport(in app: XCUIApplication) -> String {
        let choose = app.buttons["pdf-choose-folder"]
        XCTAssertTrue(choose.appears(within: 30), app.debugDescription)
        keep("PDF ready", app)
        choose.tap()
        let open = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "DOCPicker.actionButton", "Open")).firstMatch
        XCTAssertTrue(open.appears(within: 60), app.debugDescription)
        for _ in 0..<5 {
            if open.has(\.isEnabled, true, within: 5) { break }
            stepTowardsLocalFiles(in: app)
        }
        keep("PDF folder picker", app)
        XCTAssertTrue(open.isEnabled, app.debugDescription)
        open.tap()
        let saved = app.staticTexts["pdf-saved"]
        XCTAssertTrue(saved.appears(within: 60), app.debugDescription)
        XCTAssertTrue(choose.disappears(within: 10))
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
        // 名字每次不同，重跑才不会接着上次的草稿；又要短，标签才不会把别的挤出屏幕。
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(title) \(UUID().uuidString.prefix(4)).pdf")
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

private extension XCUIElement {
    /// 先直接看一眼：系统的等待方法就算已经满足也要等一秒，几十处加起来有一分多钟。
    func appears(within timeout: TimeInterval) -> Bool { exists || waitForExistence(timeout: timeout) }
    func disappears(within timeout: TimeInterval) -> Bool { !exists || waitForNonExistence(timeout: timeout) }
    func has<Value: Equatable>(_ property: KeyPath<XCUIElement, Value>, _ value: Value, within timeout: TimeInterval) -> Bool {
        (exists && self[keyPath: property] == value) || wait(for: property, toEqual: value, timeout: timeout)
    }
}
