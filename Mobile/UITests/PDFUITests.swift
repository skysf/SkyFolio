import UIKit
import Vision
import XCTest

final class PDFUITests: XCTestCase {
    private static let sample = "HarborGuide"

    // MARK: - 用例

    /// 加文字、改字、加图片、撤销，关掉重开还在，导出，再打开导出的文件。
    @MainActor func testMarkUpReopenAndExport() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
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
        XCTAssertEqual(name, "\(Self.sample) (Annotated)")
        let exported = app.staticTexts["pdf-exported"]
        XCTAssertTrue(exported.waitForExistence(timeout: 30), app.debugDescription)
        keep("PDF exported", app)

        app.buttons["close-document"].tap()
        openPDF("\(Self.sample) (Annotated)", in: app)
        XCTAssertFalse(text.exists, "The exported file has the text drawn in, not as a draft")
        XCTAssertFalse(app.descendants(matching: .any)["pdf-page-2"].exists, "Only page 1 was exported")
        XCTAssertTrue(shows("Approved by Mia", in: app))
        keep("PDF export reopened", app)
        app.buttons["close-document"].tap()
    }

    /// 在保存面板里把名字改成原文件的、再点替换，原文件也要还是原来的样子（字节由 check-ios.sh 核对）。
    @MainActor func testExportNeverReplacesOriginal() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        openPDF(Self.sample, in: app)
        addText("Overwrite attempt", in: app)
        deselect(in: app)
        app.buttons["pdf-export"].tap()
        confirmExport(in: app)
        _ = saveExport(as: Self.sample, in: app)
        let refused = app.alerts.staticTexts["Choose a different name. SkyFolio doesn’t replace the original PDF."]
        XCTAssertTrue(refused.waitForExistence(timeout: 30), app.debugDescription)
        keep("PDF original kept", app)
        app.alerts.buttons["OK"].tap()
        app.terminate()
        app.launch()
        openPDF(Self.sample, in: app)
        let text = markup("Overwrite attempt", in: app)
        XCTAssertTrue(text.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.staticTexts["pdf-source-changed"].exists, "The original is back, byte for byte")
        text.tap()
        app.buttons["pdf-delete"].tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 5))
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
    @MainActor private func type(_ string: String, in app: XCUIApplication) {
        let editor = app.textViews["pdf-text-editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10), app.debugDescription)
        focus(editor)
        editor.typeText(string)
        XCTAssertEqual(editor.value as? String, string)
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

    /// 窄屏选中一项时，底栏换成那一项的按钮，取消选中才有「加图片」和「导出」。
    @MainActor private func deselect(in app: XCUIApplication) {
        let done = app.buttons["pdf-deselect"]
        if done.exists { done.tap() }
    }

    @MainActor private func drag(_ element: XCUIElement, by offset: CGVector, in app: XCUIApplication) {
        let before = element.frame
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(offset))
        let deadline = Date().addingTimeInterval(5)
        while abs(element.frame.minY - before.minY - offset.dy) > 12, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertEqual(element.frame.minY - before.minY, offset.dy, accuracy: 12, "\(before) moved to \(element.frame)")
    }

    @MainActor private func saved(in app: XCUIApplication) -> Bool {
        app.staticTexts["pdf-draft-status"].wait(for: \.label, toEqual: "Markups saved on this device", timeout: 20)
    }

    // MARK: - 系统面板

    /// 从「文件」里选 SkyFolio 自己文件夹的 Signal.png，不碰系统相册。
    @MainActor private func addImage(in app: XCUIApplication) {
        app.buttons["pdf-add-image"].tap()
        let files = app.alerts.buttons["Files"]
        XCTAssertTrue(files.waitForExistence(timeout: 10), app.debugDescription)
        keep("PDF add image", app)
        files.tap()
        let picker = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ OR identifier BEGINSWITH %@", "Browse View (Picker)", "DOC.")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 60), app.debugDescription)
        let file = app.cells.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Signal")).firstMatch
        let folder = app.cells.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "SkyFolio")).firstMatch
        let local = app.cells.matching(NSPredicate(format: "label IN %@", ["On My iPhone", "On My iPad"])).firstMatch
        let browse = app.buttons["Browse"]
        // 选择器记得上次的位置，每走一步重新看停在哪里。
        for _ in 0..<8 {
            if file.wait(for: \.isHittable, toEqual: true, timeout: 5) { break }
            // 点文件夹的图标：格子正中压着名字，点上去进不了文件夹。
            if folder.isHittable { folder.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap() } else if local.isHittable { local.tap() } else if browse.isHittable { browse.tap() }
        }
        XCTAssertTrue(file.wait(for: \.isHittable, toEqual: true, timeout: 20), app.debugDescription)
        file.tap()
    }

    /// 导出会丢什么要在后台查，查完按钮才能点。
    @MainActor private func confirmExport(in app: XCUIApplication) {
        let confirm = app.buttons["pdf-export-confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(confirm.wait(for: \.isEnabled, toEqual: true, timeout: 20), app.debugDescription)
        confirm.tap()
    }

    /// 保存面板一开始就停在 SkyFolio 自己的文件夹。返回面板给出的默认名；给了名字就先改成它，同名的就替换。
    @MainActor private func saveExport(as name: String? = nil, in app: XCUIApplication) -> String {
        let save = app.buttons["DOCPicker.actionButton"]
        XCTAssertTrue(save.waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        let field = app.textFields["DOCPicker.filenameTextField"]
        let suggested = field.value as? String ?? ""
        if let name {
            field.tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: suggested.count) + name)
            XCTAssertEqual(field.value as? String, name)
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

    // MARK: - 核对

    @MainActor private func keep(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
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
