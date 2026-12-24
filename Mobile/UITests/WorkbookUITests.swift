import XCTest
import Vision

final class WorkbookUITests: XCTestCase {
    @MainActor private func browseToLocalFiles(in app: XCUIApplication) -> XCUIElement {
        continueAfterFailure = false
        app.launch()
        app.buttons["open-workbook"].tap()
        // iPad 上 Files 作为另一个进程加载，刚弹出时仍只能查到后面的 SkyFolio。
        let picker = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ OR identifier BEGINSWITH %@", "Browse View (Picker)", "DOC.")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 60), app.debugDescription)
        let file = app.cells.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Picker Seed,")).firstMatch
        let local = app.cells.matching(NSPredicate(format: "label IN %@", ["On My iPhone", "On My iPad"])).firstMatch
        // Browse 可能先显示最近使用、位置列表或上次的子目录。每次导航后重新查看所在位置。
        let phoneBack = app.buttons["BackButton"]
        let padBack = app.buttons["DOC.navBarButton.backInHistory"]
        let browse = app.buttons["Browse"]
        for _ in 0..<5 {
            if file.wait(for: \.isHittable, toEqual: true, timeout: 5) { break }
            if phoneBack.isHittable, ["On My iPhone", "On My iPad"].contains(phoneBack.label) {
                phoneBack.tap()
            } else if padBack.isHittable, padBack.isEnabled, app.buttons["SkyFolio, Actions Menu"].exists {
                padBack.tap()
            } else if local.isHittable { local.tap() }
            else if browse.isHittable { browse.tap() }
        }
        XCTAssertTrue(file.wait(for: \.isHittable, toEqual: true, timeout: 40), app.debugDescription)
        return file
    }

    @MainActor private func generatedFile(in app: XCUIApplication) -> XCUIElement {
        app.cells.matching(NSPredicate(format: "label BEGINSWITH[c] %@ AND NOT (label BEGINSWITH[c] %@)",
                                       "Picker Seed", "Picker Seed,")).firstMatch
    }

    @MainActor func testPrepareFileUsingSystemProvider() {
        let app = XCUIApplication()
        defer { app.terminate() }
        let file = browseToLocalFiles(in: app)
        let copy = generatedFile(in: app)
        // Files 可能在上一次等待超时后才把副本登记好。重跑先找它，免得再复制出一份。
        guard !copy.waitForExistence(timeout: 5) else { return }
        // 经过系统提供方创建一个文稿，让 Files 自己分配和登记文件标识。
        file.press(forDuration: 1.2)
        let duplicate = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Duplicate")).firstMatch
        XCTAssertTrue(duplicate.wait(for: \.isHittable, toEqual: true, timeout: 20), app.debugDescription)
        duplicate.tap()
        XCTAssertTrue(copy.wait(for: \.isHittable, toEqual: true, timeout: 30), app.debugDescription)
    }

    @MainActor func testSelectExternalWorkbookFromFiles() {
        let app = XCUIApplication()
        _ = browseToLocalFiles(in: app)
        let copy = generatedFile(in: app)
        XCTAssertTrue(copy.wait(for: \.isHittable, toEqual: true, timeout: 30), app.debugDescription)
        copy.tap()
        editExternalCSV(in: app)
    }

    @MainActor func testOpenDocumentURLWritesBackToOriginalCSV() throws {
        continueAfterFailure = false
        // 由 UI 测试进程持有原件，通过系统的打开文稿事件交给 SkyFolio。独立从原路径读回。
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).csv")
        try Data("31,93\n".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let app = XCUIApplication()
        app.open(url)
        editExternalCSV(in: app)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: .newlines).filter { !$0.isEmpty }, ["31,93", ",47"])
    }

    @MainActor private func editExternalCSV(in app: XCUIApplication) {
        let input = app.textFields["formula-input"]
        // 消息开头「The workbook did not open」check-ios.sh 要认：模拟器「文件」交不出所选文件时，选文件那条停在这里。
        XCTAssertTrue(input.waitForExistence(timeout: 40), "The workbook did not open\n\(app.debugDescription)")
        XCTAssertEqual(input.value as? String, "31")
        app.buttons["cell-B2"].tap()
        input.tap()
        input.typeText("47\n")
        XCTAssertTrue(app.staticTexts["save-status"].wait(for: \.label, toEqual: "Saved", timeout: 60), app.debugDescription)
        app.terminate()
    }

    @MainActor func testEditReopenAndRestore() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        func awaitValue(_ value: String, of element: XCUIElement) -> Bool {
            let expected = value.isEmpty ? NSPredicate(format: "value == nil OR value == ''") : NSPredicate(format: "value == %@", value)
            return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: expected, object: element)], timeout: 10) == .completed
        }
        app.buttons["file-Arithmetic.xlsx"].tap()
        let input = app.textFields["formula-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        input.tap()
        input.typeText("7\n")
        let b1 = app.buttons["cell-B1"]
        XCTAssertTrue(b1.waitForExistence(timeout: 5))
        b1.tap()
        input.tap()
        input.typeText("=")
        XCTAssertEqual(input.value as? String, "=")
        app.buttons["cell-A1"].tap()
        XCTAssertTrue(awaitValue("=A1", of: input), "After tapping A1 the formula bar shows \(String(describing: input.value))")
        input.typeText("*3\n")
        XCTAssertTrue(awaitValue("21", of: b1))
        XCTAssertTrue(app.staticTexts["save-status"].wait(for: \.label, toEqual: "Saved", timeout: 60), app.debugDescription)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "SkyFolio Workbook"
        shot.lifetime = .keepAlways
        add(shot)
        // 直接结束再启动，既没有压保存按钮，也没有让关窗逻辑替测试保存。
        app.terminate()
        app.launch()
        app.buttons["file-Arithmetic.xlsx"].tap()
        XCTAssertTrue(b1.waitForExistence(timeout: 10))
        XCTAssertTrue(awaitValue("21", of: b1), "B1 shows \(String(describing: b1.value))")
        b1.tap()
        // 点了格子，输入框要等界面刷新才换成这一格的公式。立刻去读，慢机器上读到的还是上一格的「7」（2026-11-25 iPad 失败过一次）。
        XCTAssertTrue(awaitValue("=A1*3", of: input), "Formula bar shows \(String(describing: input.value))")
        let b2 = app.buttons["cell-B2"]
        b2.tap()
        input.tap()
        input.typeText("=SUM(")
        app.buttons["cell-A2"].press(forDuration: 0.6, thenDragTo: app.buttons["cell-A3"])
        XCTAssertTrue(awaitValue("=SUM(A2:A3", of: input), "After dragging to A3 the formula bar shows \(String(describing: input.value))")
        app.buttons["Cancel Formula"].tap()
        input.tap()
        input.typeText("=ISNUMBER(")
        app.buttons["sheet-picker"].tap()
        app.buttons["Sheet2"].tap()
        app.buttons["cell-A1"].tap()
        XCTAssertTrue(awaitValue("=ISNUMBER(Sheet2!A1", of: input))
        input.typeText(")\n")
        XCTAssertTrue(awaitValue("FALSE", of: b2), "Cross-sheet pick committed to Sheet1!B2")
        b2.tap()
        XCTAssertTrue(awaitValue("=ISNUMBER(Sheet2!A1)", of: input))
        app.buttons["workbook-options"].tap()
        app.buttons["Version History"].tap()
        app.buttons["Restore Edit Sheet1!A1"].tap()
        XCTAssertTrue(awaitValue("", of: b1))
        XCTAssertEqual(app.buttons["cell-A1"].value as? String, "7")
        app.buttons["close-workbook"].tap()
        app.buttons["file-Arithmetic.xlsx"].tap()
        XCTAssertTrue(b1.waitForExistence(timeout: 10))
        XCTAssertTrue((b1.value as? String ?? "").isEmpty)
    }

    /// 双击格子直接编辑；打完函数名点格子自动补「(」，括号里连点两格连成区域、再点挪终点，回车补「)」（2026-12-17 作者定）。
    @MainActor func testTapToEditAndPickRange() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        func awaitValue(_ value: String, of element: XCUIElement) -> Bool {
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: element)],
                           timeout: 10) == .completed
        }
        app.buttons["file-Arithmetic.xlsx"].tap()
        let input = app.textFields["formula-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        // A6、A7、B7 在样本里是空的，iPhone 不滚动也看得见。
        func edit(_ id: String, _ text: String) {
            let cell = app.buttons[id]
            XCTAssertTrue(cell.waitForExistence(timeout: 5))
            cell.doubleTap()
            let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: input)
            XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 5), .completed, "Double tapping \(id) starts editing")
            input.typeText(text)
        }
        edit("cell-A6", "2\n")
        edit("cell-A7", "3\n")
        edit("cell-B7", "=sum")
        app.buttons["cell-A6"].tap()
        XCTAssertTrue(awaitValue("=sum(A6", of: input), "Tapping after a function name shows \(String(describing: input.value))")
        app.buttons["cell-A7"].tap()
        XCTAssertTrue(awaitValue("=sum(A6:A7", of: input), "A second tap makes a range: \(String(describing: input.value))")
        app.buttons["cell-A8"].tap()
        XCTAssertTrue(awaitValue("=sum(A6:A8", of: input), "A third tap moves the end: \(String(describing: input.value))")
        input.typeText("\n")
        let b7 = app.buttons["cell-B7"]
        XCTAssertTrue(awaitValue("5", of: b7), "B7 shows \(String(describing: b7.value))")
        b7.tap()
        XCTAssertTrue(awaitValue("=sum(A6:A8)", of: input), "The missing parenthesis was added: \(String(describing: input.value))")
    }
}

final class ReaderUITests: XCTestCase {
    /// 点首页列表里的文件。iOS 26 起 iPhone 的搜索框浮在列表底部，压在下面的行 isHittable 仍是 true，
    /// 点下去点到的是搜索框；刚关掉文档时列表还会自己滚一小段，滚动中的点击不算数。所以先等列表停稳，再让开搜索框。
    @MainActor private func tapFile(_ file: String, in app: XCUIApplication) {
        let entry = app.buttons["file-\(file)"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10), app.debugDescription)
        settle(entry)
        let search = app.searchFields.firstMatch
        let covered = search.exists && search.frame.minY > app.frame.midY && entry.frame.maxY > search.frame.minY
        if covered || !entry.isHittable {
            app.swipeUp()
            settle(entry)
        }
        entry.tap()
    }

    /// 连续三次读到同一个位置才算停稳，最多等 5 秒。
    @MainActor private func settle(_ element: XCUIElement) {
        let deadline = Date().addingTimeInterval(5)
        var last = element.frame
        var same = 0
        while same < 2, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            let now = element.frame
            same = now == last ? same + 1 : 0
            last = now
        }
    }

    @MainActor func testOpenMarkdownFixtures() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        for (file, heading) in [("Preview.md", "Harbor Ledger"), ("FieldNotes.markdown", "Field Notes")] {
            tapFile(file, in: app)
            let preview = app.webViews.firstMatch
            XCTAssertTrue(preview.staticTexts[heading].firstMatch.waitForExistence(timeout: 25), app.debugDescription)
            app.buttons["close-document"].tap()
        }
        XCTAssertTrue(app.buttons["file-Arithmetic.xlsx"].exists)
    }

    @MainActor func testOpenMarkdownFromDocumentURL() throws {
        continueAfterFailure = false
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).markdown")
        let original = Data("# External field notes\n".utf8)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let app = XCUIApplication()
        app.open(url)
        let heading = app.webViews.firstMatch.staticTexts["External field notes"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 25), app.debugDescription)
        app.buttons["close-document"].tap()
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    @MainActor func testMarkdownSourceEditsAndReopens() throws {
        continueAfterFailure = false
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).md")
        let bom = Data([0xEF, 0xBB, 0xBF])
        try (bom + Data("# Draft\r\n".utf8)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let app = XCUIApplication()
        app.open(url)
        let edit = app.buttons["edit-markdown"]
        XCTAssertTrue(edit.waitForExistence(timeout: 25), app.debugDescription)
        edit.tap()
        let source = app.textViews["markdown-source"]
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        source.tap()
        source.typeText("Q")
        XCTAssertTrue((source.value as? String ?? "").contains("Q"))
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 12))
        let deadline = Date().addingTimeInterval(10)
        var saved = try Data(contentsOf: url)
        while !saved.contains(0x51), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            saved = try Data(contentsOf: url)
        }
        XCTAssertTrue(saved.starts(with: bom))
        XCTAssertTrue(saved.contains(0x51))
        XCTAssertNotNil(saved.range(of: Data("\r\n".utf8)))
        app.open(url)
        XCTAssertTrue(edit.waitForExistence(timeout: 25))
        edit.tap()
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        XCTAssertTrue((source.value as? String ?? "").contains("Q"))
        app.buttons["close-document"].tap()
    }

    @MainActor func testOpenWordFixtures() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        for name in ["WordComments", "WordFootnotes", "WordRevisions", "WordStrict", "WordTable"] {
            let file = name + ".docx"
            tapFile(file, in: app)
            let close = app.buttons["close-document"]
            XCTAssertTrue(close.waitForExistence(timeout: 25), app.debugDescription)
            XCTAssertTrue(app.navigationBars[file].exists || app.staticTexts[file].exists, app.debugDescription)
            if name == "WordTable" {
                let screenshot = XCTAttachment(screenshot: try renderedWordTable(in: app))
                screenshot.name = "SkyFolio Word system preview"
                screenshot.lifetime = .keepAlways
                add(screenshot)
            }
            close.tap()
        }
    }

    /// 点一段文字，等到能打字：机器慢的时候，第一下会点在还没准备好的页面上。
    @MainActor private func focus(_ text: XCUIElement, in app: XCUIApplication) {
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasKeyboardFocus == true")).firstMatch
        for _ in 0..<4 {
            text.tap()
            if focused.waitForExistence(timeout: 5) { return }
        }
        XCTFail("no keyboard focus: " + app.debugDescription)
    }

    /// 打开 PPT：改标题、换行加一条、加一页，关掉再开还在；原文件写回原处。
    @MainActor func testEditPresentation() throws {
        continueAfterFailure = false
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Documents/Slides.pptx")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pptx")
        let original = try Data(contentsOf: sample)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let app = XCUIApplication()
        app.open(url)
        let edit = app.buttons["Edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 25), app.debugDescription)
        edit.tap()
        let page = app.webViews["slides-page"].exists ? app.webViews["slides-page"] : app.webViews.firstMatch
        func shows(_ text: String, within seconds: TimeInterval = 10) -> Bool {
            page.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.waitForExistence(timeout: seconds)
        }
        let title = page.staticTexts["Plan"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 15), app.debugDescription)
        focus(title, in: app)
        app.typeText("Typed")
        XCTAssertTrue(shows("Typed"), app.debugDescription)
        app.typeText("\n")
        app.buttons["word-bold"].tap()
        app.typeText("Under")
        XCTAssertTrue(shows("Under"), app.debugDescription)
        app.buttons["slides-slide"].tap()
        app.buttons["Duplicate Slide"].tap()
        XCTAssertTrue(page.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Under'")).element(boundBy: 1).waitForExistence(timeout: 10), app.debugDescription)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "SkyFolio slide editor"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertNotEqual(try Data(contentsOf: url), original, "written back to where it was opened from")
        app.open(url)
        XCTAssertTrue(edit.waitForExistence(timeout: 25))
        edit.tap()
        XCTAssertTrue(shows("Typed", within: 15) && shows("Under"), app.debugDescription)
        app.buttons["close-document"].tap()
    }

    /// 打字、回车、加粗、表格里换格，关掉再开还在；原文件写回原处。
    @MainActor func testEditWordDocument() throws {
        continueAfterFailure = false
        let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Documents/WordTable.docx")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).docx")
        let original = try Data(contentsOf: sample)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let app = XCUIApplication()
        app.open(url)
        let edit = app.buttons["Edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 25), app.debugDescription)
        edit.tap()
        let page = app.webViews["word-page"].exists ? app.webViews["word-page"] : app.webViews.firstMatch
        let above = page.staticTexts["Above"].firstMatch
        XCTAssertTrue(above.waitForExistence(timeout: 15), app.debugDescription)
        focus(above, in: app)
        app.typeText("Typed ")
        XCTAssertTrue(page.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Typed'")).firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        app.typeText("\n")
        app.buttons["word-bold"].tap()
        app.typeText("Bold")
        XCTAssertTrue(page.staticTexts["Bold"].firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        // 系统自己放光标时会越过格子（EditorScript 的 keepTapped）：来回点几次，字都要落在点的那一格里。
        // 不点光标已经在的地方：那样会弹出「粘贴、选择」的菜单，盖住下面的格子（2026-12-24 CI 的 iPad）。
        for round in 1...3 {
            page.staticTexts["Below"].firstMatch.tap()
            page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Top' AND label ENDSWITH 'left'")).firstMatch.tap()
            XCTAssertTrue(app.buttons["word-table"].waitForExistence(timeout: 5), "the table menu follows the caret")
            app.typeText("Cell")
            let cell = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Top' AND label ENDSWITH 'left' AND label CONTAINS %@", String(repeating: "Cell", count: round)))
            XCTAssertTrue(cell.firstMatch.waitForExistence(timeout: 5), "round \(round): " + app.debugDescription)
        }
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "SkyFolio Word editor"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["close-document"].tap()
        XCTAssertTrue(app.buttons["new-file"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertNotEqual(try Data(contentsOf: url), original, "written back to where it was opened from")
        app.open(url)
        XCTAssertTrue(edit.waitForExistence(timeout: 25))
        edit.tap()
        for text in ["Typed", "Bold", "Cell"] {
            XCTAssertTrue(page.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.waitForExistence(timeout: 15), text + app.debugDescription)
        }
        app.buttons["close-document"].tap()
    }

    @MainActor private func renderedWordTable(in app: XCUIApplication) throws -> XCUIScreenshot {
        // 系统预览异步生成正文。只看到标题栏时截图会得到白页，所以等能读到样例的表格文字。
        let deadline = Date().addingTimeInterval(25)
        var shot = app.screenshot()
        var text = ""
        repeat {
            if let image = shot.image.cgImage {
                let request = VNRecognizeTextRequest()
                try VNImageRequestHandler(cgImage: image).perform([request])
                text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                if text.localizedCaseInsensitiveContains("Top left") || text.localizedCaseInsensitiveContains("Bottom right") {
                    return shot
                }
            }
            Thread.sleep(forTimeInterval: 0.4)
            shot = app.screenshot()
        } while Date() < deadline
        XCTFail("Quick Look did not render the Word table. Recognized text: \(text)")
        return shot
    }
}
