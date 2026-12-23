import UIKit
import Vision
import XCTest

final class PDFUITests: XCTestCase {
    private static let sample = "HarborGuide"

    // MARK: - 用例

    /// 加文字、改字、加图片、撤销，关掉重开还在，导出，再打开导出的文件；最后在保存面板里故意去盖它，它也要还是原样。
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
        let name = saveExport(in: app)
        XCTAssertEqual(name.replacingOccurrences(of: ".pdf", with: ""), "\(Self.sample) (Annotated)")
        XCTAssertTrue(app.staticTexts["pdf-exported"].waitForExistence(timeout: 60), app.debugDescription)
        keep("PDF exported", app)
        app.buttons["close-document"].tap()

        openExported("\(Self.sample) (Annotated)", in: app)
        XCTAssertFalse(text.exists, "The exported file has the text drawn in, not as a draft")
        XCTAssertTrue(app.staticTexts["pdf-page-number"].wait(for: \.label, toEqual: "1 of 1", timeout: 5), "Only page 1 was exported")
        XCTAssertTrue(shows("Approved by Mia", in: app))
        keep("PDF export reopened", app)

        addText("Overwrite attempt", in: app)
        deselect(in: app)
        app.buttons["pdf-export"].tap()
        confirmExport(in: app)
        _ = saveExport(as: "\(Self.sample) (Annotated)", in: app)
        let refused = app.alerts.staticTexts["Choose a different name. SkyFolio doesn’t replace the original PDF."]
        XCTAssertTrue(refused.waitForExistence(timeout: 60), app.debugDescription)
        keep("PDF original kept", app)
        app.alerts.buttons["OK"].tap()
        // 原文件的字节回来了：标注没有被画进去一遍，也没有「原文件变了」的提示。
        XCTAssertFalse(app.staticTexts["pdf-source-changed"].waitForExistence(timeout: 3))
        XCTAssertTrue(markup("Overwrite attempt", in: app).exists)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
    }

    /// 深色、横屏、竖屏：缩略图能跳页，工具都点得到，打字时文字框露在输入框上面。
    @MainActor func testDarkModeAndRotation() throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        defer {
            device.orientation = .portrait
            device.appearance = .light
        }
        device.appearance = .dark
        let app = XCUIApplication()
        app.launch()
        openPDF(Self.sample, in: app)
        removeMarkups(in: app)
        keep("PDF dark portrait", app)
        // 宽窗口的缩略图一直在侧边，窄的要点开。
        let second = app.buttons["pdf-thumbnail-2"]
        if !second.waitForExistence(timeout: 2) { app.buttons["pdf-pages"].tap() }
        XCTAssertTrue(second.waitForExistence(timeout: 5), app.debugDescription)
        keep("PDF dark pages", app)
        second.tap()
        XCTAssertTrue(app.staticTexts["pdf-page-number"].wait(for: \.label, toEqual: "2 of 4", timeout: 5), app.debugDescription)
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            let name = orientation == .portrait ? "portrait" : "landscape"
            device.orientation = orientation
            checkTools(in: app)
            keep("PDF dark \(name) tools", app)
            app.buttons["pdf-add-text"].tap()
            type("Note \(name)", in: app, whileTyping: {
                let editor = app.textViews["pdf-text-editor"].frame
                let box = markup("Note \(name)", in: app).frame
                keep("PDF dark \(name) typing", app)
                // 小手机横过来，键盘和输入框就占满了高度，页面露不出来，只核对能打字。
                if app.frame.height > 600 { XCTAssertLessThan(box.midY, editor.minY, "The text box stays above the keyboard panel") }
            })
            XCTAssertTrue(app.buttons["pdf-font-size"].isHittable, app.debugDescription)
            keep("PDF dark \(name) selected", app)
            deselect(in: app)
        }
        device.appearance = .light
        keep("PDF light portrait", app)
        removeMarkups(in: app)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 10))
    }

    /// 字还没点「Done」就切到别的文件、或者切到后台再被系统结束，那几个字也要在。原文件始终不变。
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
        let pdfTab = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", pdf.lastPathComponent)).firstMatch
        pdfTab.tap()
        XCTAssertTrue(app.buttons["pdf-add-text"].waitForExistence(timeout: 15), app.debugDescription)

        startText("Half typed", in: app)
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Preview.md")).firstMatch.tap()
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

    /// 返回保存面板给出的默认名；给了名字就先改成它，同名的就替换。
    /// 面板一开始停在 SkyFolio 自己的文件夹，模拟器里它常常列不出东西、存了也没结果，所以退到「我的 iPhone / iPad」再存。
    @MainActor private func saveExport(as name: String? = nil, in app: XCUIApplication) -> String {
        let save = app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", "DOCPicker.actionButton", "Save")).firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 60), app.debugDescription)
        let ownFolder = app.buttons["SkyFolio, Actions Menu"]
        for _ in 0..<4 {
            if !ownFolder.waitForExistence(timeout: 3), save.isEnabled { break }
            stepTowardsLocalFiles(in: app)
        }
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 20), app.debugDescription)
        let named = app.textFields["DOCPicker.filenameTextField"]
        let field = named.exists ? named : app.textFields.firstMatch
        let suggested = field.value as? String ?? ""
        if let name {
            field.tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: suggested.count) + name)
        }
        keep("PDF save panel \(name ?? "")", app)
        save.tap()
        let replace = app.buttons["Replace"]
        if replace.waitForExistence(timeout: name == nil ? 3 : 15) {
            keep("PDF save panel conflict", app)
            replace.tap()
        }
        return suggested
    }

    /// 导出的文件是「文件」自己建的，能从「我的 iPhone / iPad」里选到。
    @MainActor private func openExported(_ name: String, in app: XCUIApplication) {
        let open = app.buttons["open-workbook"]
        XCTAssertTrue(open.waitForExistence(timeout: 10), app.debugDescription)
        open.tap()
        let picker = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ OR identifier BEGINSWITH %@", "Browse View (Picker)", "DOC.")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 60), app.debugDescription)
        let file = app.cells.matching(NSPredicate(format: "label BEGINSWITH[c] %@", name)).firstMatch
        for _ in 0..<5 {
            if file.wait(for: \.isHittable, toEqual: true, timeout: 5) { break }
            stepTowardsLocalFiles(in: app)
        }
        XCTAssertTrue(file.wait(for: \.isHittable, toEqual: true, timeout: 40), app.debugDescription)
        file.tap()
        XCTAssertTrue(app.buttons["pdf-add-text"].waitForExistence(timeout: 40), "The exported PDF did not open\n\(app.debugDescription)")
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

    private func pdfData(_ title: String) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            context.beginPage()
            (title as NSString).draw(at: CGPoint(x: 72, y: 72), withAttributes: [.font: UIFont.systemFont(ofSize: 24)])
        }
    }
}
