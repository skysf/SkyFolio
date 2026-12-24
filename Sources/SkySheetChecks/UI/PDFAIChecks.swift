import AppKit
import SkyDocs
import SkyPDF
import SkySheetCore
import SkySheetFiles
import SkySheetMCPKit

/// PDF 和 AI 工具：没存成、读不出来、读得慢、中途关掉、没切过去，都要照实回答，也不能堵住别的工具。
@MainActor
func pdfAIChecks() async {
    let previousOverride = SafetyFolders.applicationSupportOverride
    let previousWait = AIToolCall.textWait
    defer {
        SafetyFolders.applicationSupportOverride = previousOverride
        AIToolCall.textWait = previousWait
        AIDocumentTools.open.forEach { $0.close() }
        AIWorkbooks.open.forEach { $0.close() }
    }
    do {
        let root = try makeTemporaryDirectory()
        SafetyFolders.applicationSupportOverride = root.appendingPathComponent("Application Support", isDirectory: true)
        WorkspaceController.shared.replaceStoreForTesting(
            WorkspaceStore(catalogURL: root.appendingPathComponent("workspace.json"),
                           localRootURL: root.appendingPathComponent("Local", isDirectory: true), iCloudRootURL: .some(nil)))
        let folder = root.appendingPathComponent("Files", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let parts: [@MainActor (URL) async throws -> Void] = [statusChecks, closingChecks, waitingChecks, queueChecks, showChecks]
        for part in parts {
            AIToolCall.textWait = previousWait
            try await part(folder)
            AIDocumentTools.open.forEach { $0.close() }
        }
    } catch { fail("unexpected error: \(error)") }
}

@MainActor
private func tool(_ tool: MCPToolName, _ arguments: JSONValue = [:], error: Bool = false,
                  arrivedAt: ContinuousClock.Instant = .now) async -> JSONValue {
    let response = await AIToolRouter.shared.handle(.init(tool: tool.rawValue, arguments: arguments, client: "check"), arrivedAt: arrivedAt)
    let text = response["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
    checkEqual(response["isError"]?.boolValue, error, "\(tool.rawValue): \(text)")
    return (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
}

@MainActor
private func openPDF(_ name: String, in folder: URL, pages: Int = 3) async throws -> SkyPDFDocument {
    let url = folder.appendingPathComponent(name)
    try PDFSamples.plain(pages: pages).write(to: url)
    let (document, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
    guard let pdf = document as? SkyPDFDocument else { throw CocoaError(.fileReadUnknown) }
    return pdf
}

@MainActor
private func openMarkdown(_ name: String, _ text: String, in folder: URL) async throws -> MarkdownDocument {
    let url = folder.appendingPathComponent(name)
    try Data(text.utf8).write(to: url)
    let (document, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
    guard let markdown = document as? MarkdownDocument else { throw CocoaError(.fileReadUnknown) }
    return markdown
}

/// 文字一直读不完的 PDF。真的几千页也要读很久，自检里不等那么久。
@MainActor
private func stall(_ pdf: SkyPDFDocument) -> Task<DocumentModel, any Error> {
    pdf.stopReadingText()
    let endless = Task.detached { () throws -> DocumentModel in
        try await Task.sleep(for: .seconds(600))
        return DocumentModel(blocks: [])
    }
    pdf.textState = .reading(endless)
    return endless
}

@MainActor
private func finishReading(_ pdf: SkyPDFDocument) throws {
    guard let bytes = pdf.snapshot?.bytes else { throw CocoaError(.fileReadUnknown) }
    pdf.textState = .ready(try PDFTextReader.read(bytes))
}

@MainActor
private func status(of name: String) async -> JSONValue? {
    await tool(.getStatus)["documents"]?.arrayValue?.first { $0["document"]?.stringValue == name }
}

@MainActor
private func seconds(_ body: () async throws -> Void) async rethrows -> Double {
    let start = ContinuousClock.now
    try await body()
    return start.duration(to: .now) / .seconds(1)
}

/// 做完了没有。等的那一方还没回来时，不能去 await 它。
@MainActor
private final class Pending {
    private(set) var answer: JSONValue?
    private var task: Task<Void, Never>?
    init(_ body: @escaping @MainActor () async -> JSONValue) { task = Task { @MainActor in self.answer = await body() } }
    func value() async -> JSONValue { await task?.value; return answer ?? .null }
}

// MARK: - 第 11 条：草稿没存成、文字读不出来

@MainActor
private func statusChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf ai: get_status is honest about failed saves and unreadable text"
    let pdf = try await openPDF("Status.pdf", in: folder)
    pdf.session?.addText()
    check(pdf.finishDraft(), "the draft is saved")
    var mine = await status(of: "Status.pdf")
    checkEqual(mine?["unsaved_changes"]?.boolValue, false)
    checkEqual(mine?["save_error"]?.isNull, true)

    let drafts = SkyPDFDocument.draftStore.root
    try FileManager.default.removeItem(at: drafts)
    try Data("in the way".utf8).write(to: drafts)
    pdf.session?.addText()
    check(!pdf.finishDraft(), "the draft cannot be saved")
    mine = await status(of: "Status.pdf")
    checkEqual(mine?["unsaved_changes"]?.boolValue, true, "additions that were not saved are reported")
    checkEqual(mine?["save_error"]?.stringValue, pdf.tab?.draftError, "with the reason the user sees")
    check(mine?["save_error"]?.stringValue?.isEmpty == false, "the reason is not empty")
    try FileManager.default.removeItem(at: drafts)
    pdf.retryDraft()
    check(pdf.finishDraft(), "the draft is saved again")
    mine = await status(of: "Status.pdf")
    checkEqual(mine?["unsaved_changes"]?.boolValue, false)
    checkEqual(mine?["save_error"]?.isNull, true)

    // 文字真的读不出来：快照里的字节坏了。
    guard let good = pdf.snapshot else { return fail("no snapshot") }
    pdf.stopReadingText()
    pdf.snapshot = .init(bytes: Data("not a pdf".utf8), model: good.model, markdown: nil, pdf: good.pdf)
    let refused = await tool(.readDocument, ["document": "Status.pdf"], error: true)
    let reason = PDFSourceError.unreadable.localizedDescription
    check(refused.stringValue?.contains(reason) == true, "read_document says why: \(refused)")
    mine = await status(of: "Status.pdf")
    checkEqual(mine?["text_ready"]?.boolValue, false)
    checkEqual(mine?["text_error"]?.stringValue, reason, "get_status says the text failed, and why")
    check(mine?["text_note"]?.stringValue?.contains("still reading") == false, "it does not keep saying it is reading: \(String(describing: mine?["text_note"]))")
    checkEqual(mine?["blocks"]?.isNull, true, "an unread PDF has no block count")
    pdf.snapshot = good
    let read = await tool(.readDocument, ["document": "Status.pdf", "section": "Page 2"])
    check(read["blocks"]?.arrayValue?.isEmpty == false, "asking again tries again")
    mine = await status(of: "Status.pdf")
    checkEqual(mine?["text_ready"]?.boolValue, true)
    checkEqual(mine?["text_error"]?.isNull, true, "a later success clears the failure")
    check(mine?["text_note"] == nil, "nothing left to explain")
}

// MARK: - 第 12 条：等文字的时候关掉

@MainActor
private func closingChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf ai: closing a PDF ends the calls waiting for its text"
    for (index, name) in [MCPToolName.describeDocument, .readDocument, .findInDocument].enumerated() {
        let pdf = try await openPDF("Closing \(index).pdf", in: folder)
        let reading = stall(pdf)
        let request = Pending {
            await tool(name, name == .findInDocument ? ["document": .string("Closing \(index).pdf"), "query": "Harbor"]
                       : ["document": .string("Closing \(index).pdf")], error: true)
        }
        try await Task.sleep(for: .milliseconds(120))
        check(request.answer == nil, "\(name.rawValue) waits for the text")
        pdf.close()
        var answer = JSONValue.null
        let took = await seconds { answer = await request.value() }
        check(answer.stringValue?.contains("closed") == true, "\(name.rawValue) says the PDF was closed: \(answer)")
        check(took < 2, "\(name.rawValue) answers at once, not after \(took) s")
        check(reading.isCancelled, "the reading stops")
        if case .idle = pdf.textState {} else { fail("\(name.rawValue) started reading a closed PDF again: \(pdf.textState)") }
        pdf.startReadingText()
        if case .idle = pdf.textState {} else { fail("a closed PDF is never read again") }
    }
    // 几份一起搜，关掉其中一份：别的照样搜完。
    let gone = try await openPDF("Gone.pdf", in: folder), stays = try await openPDF("Stays.pdf", in: folder)
    _ = stall(gone)
    _ = stall(stays)
    let search = Pending { await tool(.findInDocument, ["query": "Harbor page 1, line 1:"]) }
    try await Task.sleep(for: .milliseconds(120))
    gone.close()
    try finishReading(stays)
    let found = await search.value()
    checkEqual(found["matches"]?.arrayValue?.compactMap { $0["document"]?.stringValue }, ["Stays.pdf"])
    check(found["notices"]?.arrayValue?.contains { $0["document"]?.stringValue == "Gone.pdf" && $0["notice"]?.stringValue?.contains("closed") == true } == true,
          "the closed PDF is named: \(String(describing: found["notices"]))")
}

// MARK: - 第 13 条：几份慢的一起搜

@MainActor
private func waitingChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf ai: searching several slow PDFs answers in time"
    let slow = [try await openPDF("Slow A.pdf", in: folder), try await openPDF("Slow B.pdf", in: folder), try await openPDF("Slow C.pdf", in: folder)]
    let quick = try await openPDF("Quick.pdf", in: folder)
    let notes = try await openMarkdown("Notes.md", "# Notes\n\nHarbor page 1 is in the red folder.\n", in: folder)
    slow.forEach { _ = stall($0) }
    AIToolCall.textWait = .seconds(2)
    var found = JSONValue.null
    let took = await seconds { found = await tool(.findInDocument, ["query": "Harbor page 1"]) }
    check(took < 3.8, "three slow PDFs share one time limit: \(took) s")
    let matched = Set(found["matches"]?.arrayValue?.compactMap { $0["document"]?.stringValue } ?? [])
    checkEqual(matched, ["Quick.pdf", "Notes.md"], "everything that can be read is searched")
    for name in ["Slow A.pdf", "Slow B.pdf", "Slow C.pdf"] {
        check(found["notices"]?.arrayValue?.contains { $0["document"]?.stringValue == name && $0["notice"]?.stringValue?.contains("still reading") == true } == true,
              "\(name) is named as not searched")
    }
    checkEqual(found["notices"]?.arrayValue?.count, 3, "and nothing else is")

    // 结果已经够了，不用再等慢的。
    let enough = await seconds { found = await tool(.findInDocument, ["query": "Harbor page 1", "limit": 1]) }
    checkEqual(found["limit_reached"]?.boolValue, true)
    check(enough < 1.5, "a full result does not wait for slow PDFs: \(enough) s")

    // 时限从请求到达算起：排队用掉的也算。
    AIToolCall.textWait = .seconds(20)
    let late = await seconds {
        let answer = await tool(.readDocument, ["document": "Slow A.pdf"], error: true, arrivedAt: .now - .seconds(30))
        check(answer.stringValue?.contains("still reading") == true, "says it is still reading: \(answer)")
    }
    check(late < 2, "a call that already waited in line does not start a new wait: \(late) s")
    // 读完了就给，哪怕时限已经过了。
    let ready = await tool(.readDocument, ["document": "Quick.pdf", "section": "Page 1"], arrivedAt: .now - .seconds(30))
    check(ready["blocks"]?.arrayValue?.isEmpty == false, "text that is ready is returned even when the time is up")
    (slow + [quick]).forEach { $0.close() }
    notes.close()
}

@MainActor
private func queueChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf ai: a slow PDF does not hold up other tools, and calls stay in order"
    let slow = try await openPDF("Queue.pdf", in: folder)
    let notes = try await openMarkdown("Queue.md", "# Plan\n\nBerth four is a draft.\n", in: folder)
    AIToolCall.textWait = .seconds(6)
    _ = stall(slow)
    let blocks = await tool(.readDocument, ["document": "Queue.md"])
    guard let target = blocks["blocks"]?.arrayValue?.last, let id = target["id"], let expect = target["fingerprint"] else { return fail("no fingerprint: \(blocks)") }

    // 一起到的四个：等文字的先到，后面的不用等它；搜索拿到的是它那一刻的 Markdown，不是后来改过的。
    let read = Pending { await tool(.readDocument, ["document": "Queue.pdf", "section": "Page 2"]) }
    let implied = Pending { await tool(.describeDocument) }
    let search = Pending { await tool(.findInDocument, ["query": "draft"]) }
    let edit = Pending {
        await tool(.editDocument, ["document": "Queue.md", "edits": [["op": "replace_text", "block": id, "expect": expect, "find": "draft", "text": "decision"]]])
    }
    let list = Pending { await tool(.listFunctions) }
    let took = await seconds { _ = await edit.value(); _ = await list.value() }
    check(took < 3, "Markdown and workbook tools do not wait for the PDF: \(took) s")
    check(read.answer == nil && implied.answer == nil && search.answer == nil, "the calls that need the text are still waiting")
    check(notes.source?.text.contains("decision") == true, "the edit went through")
    try finishReading(slow)
    let page = await read.value()
    check(page["blocks"]?.arrayValue?.contains { $0["text"]?.stringValue?.contains("Harbor page 2, line 1") == true } == true, "the waiting read gets its page")
    let outline = await implied.value()
    checkEqual(outline["document"]?.stringValue, "Queue.pdf", "a call without a document means the PDF the call before it used")
    let found = await search.value()
    checkEqual(found["matches"]?.arrayValue?.compactMap { $0["document"]?.stringValue }, ["Queue.md"], "the search saw the Markdown before the later edit")

    // 等文字的那个后来才做完，不能把「当前文档」又抢回来。
    _ = stall(slow)
    let first = Pending { await tool(.readDocument, ["document": "Queue.pdf"]) }
    let second = Pending { await tool(.readDocument, ["document": "Queue.md"]) }
    let quick = await seconds { _ = await second.value() }
    check(quick < 3, "reading Markdown does not wait for the PDF: \(quick) s")
    try finishReading(slow)
    _ = await first.value()
    let current = await tool(.describeDocument)
    checkEqual(current["document"]?.stringValue, "Queue.md", "the document used last stays current")

    // show 会动界面，先后不能乱，所以不让队；但也只等一小会儿。
    AIToolCall.textWait = .seconds(50)
    _ = stall(slow)
    let shown = await seconds {
        let answer = await tool(.show, ["document": "Queue.pdf", "block": "b1"], error: true)
        check(answer.stringValue?.contains("still reading") == true, "show says the text is not ready: \(answer)")
    }
    check(shown < 10, "show gives up soon: \(shown) s")
    notes.finishAutosave()
}

// MARK: - 第 16 条：没切过去

@MainActor
private func showChecks(_ folder: URL) async throws {
    Checks.currentGroup = "pdf ai: show does not claim what the user cannot see"
    let pdf = try await openPDF("Show.pdf", in: folder, pages: 5)
    let notes = try await openMarkdown("Show.md", "# Notes\n\nPier.\n", in: folder)
    let wordURL = folder.appendingPathComponent("Show.docx")
    try FileManager.default.copyItem(at: fixtureURL("Documents/WordTable.docx"), to: wordURL)
    _ = await tool(.openFile, ["path": .string(wordURL.path)])
    guard let word = AIDocumentTools.current as? WordDocument else { return fail("Word did not open") }
    for name in ["Typing.xlsx", "Target.xlsx"] {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.copyItem(at: fixtureURL("IronCalc/arithmetic.xlsx"), to: url)
        _ = await tool(.openFile, ["path": .string(url.path)])
    }
    guard let typing = AIWorkbooks.open.first(where: { $0.fileURL?.lastPathComponent == "Typing.xlsx" }), let session = typing.session,
          let target = AIWorkbooks.open.first(where: { $0.fileURL?.lastPathComponent == "Target.xlsx" }), let targetSession = target.session,
          let tab = pdf.tab else { return fail("workbooks did not open") }
    _ = await tool(.describeDocument, ["document": "Show.pdf"])
    guard let model = pdf.text, let third = SkyPDFDocument.heading(ofPage: 2, in: model), let fifth = SkyPDFDocument.heading(ofPage: 4, in: model) else { return fail("no text") }

    // 正式版里这些文档都是统一窗口的标签。
    let workspace = WorkspaceWindowController.shared
    let documents: [(NSDocument, NSViewController)] = [
        (typing, WorkbookViewController(session: session)), (target, WorkbookViewController(session: targetSession)),
        (pdf, PDFViewController(tab: tab)), (notes, NSViewController()), (word, NSViewController())]
    for (document, controller) in documents { workspace.host(document, viewController: controller) }
    defer { documents.forEach { workspace.detach($0.0) } }
    let requests: [(name: String, document: NSDocument, arguments: JSONValue, shown: String)] = [
        ("PDF", pdf, ["document": "Show.pdf", "block": .string(third)], "Show.pdf"),
        ("Markdown", notes, ["document": "Show.md", "block": "b2"], "Show.md"),
        ("Word", word, ["document": "Show.docx", "block": "t1"], "Show.docx"),
        ("workbook", target, ["workbook": "Target.xlsx", "range": "B2"], "\(targetSession.sheet.name)!B2")]
    func showsNothing(_ who: String) async {
        let active = workspace.tabState.activeTabID
        for request in requests where ObjectIdentifier(request.document) != active {
            let answer = await tool(.show, request.arguments)
            checkEqual(workspace.tabState.activeTabID, active, "\(request.name): the user stays where they are typing (\(who))")
            checkEqual(answer["shown"]?.isNull, true, "\(request.name) is not reported as shown while \(who): \(answer)")
            check(answer["message"]?.stringValue?.contains("typing") == true, "\(request.name) says why: \(answer)")
            check(answer["navigation_available"]?.boolValue != true, "\(request.name) does not claim to have moved there: \(answer)")
        }
    }

    // 用户正在格子里打字。
    workspace.selectTab(ObjectIdentifier(typing))
    session.select(CellAddress(row: 1, column: 0))
    session.beginEditing(.typing, text: "987")
    await showsNothing("typing in a cell")
    checkEqual(session.editing?.text, "987", "the draft is untouched")
    // 分屏里另一边的也看得见。
    session.cancelEditing()
    workspace.openInSplit(pdf, alongside: ObjectIdentifier(typing))
    session.beginEditing(.typing, text: "987")
    let beside = await tool(.show, ["document": "Show.pdf", "block": .string(fifth)])
    checkEqual(beside["shown"]?.stringValue, "Show.pdf", "a PDF in the other half of the split is in view")
    checkEqual(beside["navigation_available"]?.boolValue, true)
    checkEqual(pdf.session?.page, 4)
    session.cancelEditing()
    workspace.toggleSplitView()

    // 不打字了：和以前一样切过去、一样回答。
    for request in requests {
        workspace.selectTab(ObjectIdentifier(typing))
        let answer = await tool(.show, request.arguments)
        checkEqual(workspace.tabState.activeTabID, ObjectIdentifier(request.document), "\(request.name) is brought forward")
        checkEqual(answer["shown"]?.stringValue, request.shown)
        switch request.name {
        case "PDF": checkEqual(answer["page"]?.doubleValue, 3); checkEqual(answer["navigation_available"]?.boolValue, true); check(answer["message"] == nil, "nothing to explain")
        case "Markdown": checkEqual(answer["block"]?.stringValue, "b2"); checkEqual(answer["navigation_available"]?.boolValue, true); check(answer["message"] == nil, "nothing to explain")
        case "Word": checkEqual(answer["block"]?.stringValue, "t1"); checkEqual(answer["navigation_available"]?.boolValue, true); check(answer["message"] == nil, "nothing to explain")
        default: checkEqual(answer.objectValue?.count, 1, "a workbook answer stays as it was: \(answer)")
        }
    }

    // 用户正在 PDF 上打字：别的不切过来，这一份自己看得见，只是不翻页。
    workspace.selectTab(ObjectIdentifier(pdf))
    pdf.session?.addText()
    await showsNothing("typing on a PDF")
    let own = await tool(.show, ["document": "Show.pdf", "block": .string(fifth)])
    checkEqual(own["shown"]?.stringValue, "Show.pdf")
    check(own["message"]?.stringValue?.contains("did not turn the page") == true, "the page stays: \(own)")
    checkEqual(pdf.session?.page, 2)
    pdf.session?.finishEditing()
}
