import AppKit
import SkySheetCore
import SkySheetMCPKit

@MainActor
func formulaSupportUIChecks() async {
    Checks.currentGroup = "ui-ai: formula catalog, compatibility preflight and cell navigation"
    func call(_ tool: MCPToolName, _ arguments: JSONValue = [:], error: Bool = false) async -> JSONValue {
        let response = await AIToolRouter.shared.handle(.init(tool: tool.rawValue, arguments: arguments, client: "check"))
        if tool == .checkFormulas, !error {
            check(response.encodedString().utf8.count <= AIFormulaTools.responseByteLimit, "encoded MCP result fits the byte budget")
        }
        let text = response["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        checkEqual(response["isError"]?.boolValue, error, "\(tool) returned \(text)")
        return error ? .string(text) : (try? JSONValue.decode(Data(text.utf8))) ?? .null
    }
    let catalog = await call(.listFunctions)
    checkEqual(catalog["functions"]?.arrayValue?.compactMap(\.stringValue), FunctionLibrary.names)
    checkEqual(catalog["groups"]?.arrayValue?.compactMap { $0["category"]?.stringValue }, FunctionLibrary.groups.map(\.category))
    checkEqual(SupportedFunctionsView.names(category: "Financial", search: " pMt "), ["CUMIPMT", "IPMT", "PMT", "PPMT"])
    checkEqual(SupportedFunctionsView.names(category: "Text", search: "PMT"), [])
    checkEqual(SupportedFunctionsView.names(category: "Text", search: "sub"), ["SUBSTITUTE"])
    checkEqual(SupportedFunctionsView.names(category: "Statistical", search: "sub"), ["SUBTOTAL"])
    checkEqual(SupportedFunctionsView.names(category: nil, search: ""), FunctionLibrary.names)
    let menu = MainMenu.build()
    check(menu.items.contains { $0.submenu?.item(withTitle: String(localized: "Formula Support…"))?.action ==
        #selector(AppDelegate.showFormulaSupport(_:)) }, "formula panel is accessible from the menu")

    var data = Sheet(id: 12, name: "Data")
    for i in 0..<101 { data.cells[i, 0] = Cell(formula: CellFormula(source: "_xlfn.WebService(B1)")) }
    let mark = AIAuthorship.Mark(.ai(client: "Check", model: nil), date: Date(timeIntervalSince1970: 0))
    var other = Sheet(id: 3, name: " Data ", role: .ai(AIAuthorship(created: mark)))
    other.cells[1, 2] = Cell(formula: CellFormula(source: "MyName"))
    let workbook = Workbook(sheets: [data, other])
    let session = SheetSession(workbook: workbook)
    let document = WorkbookDocument()
    let manager = UndoManager()
    session.undoManager = manager
    document.session = session
    NSDocumentController.shared.addDocument(document)
    defer { NSDocumentController.shared.removeDocument(document) }
    AIWorkbooks.makeCurrent(document)

    let first = await call(.checkFormulas)
    checkEqual(first["total"]?.intValue, 102)
    checkEqual(first["issues"]?.arrayValue?.count, 100)
    checkEqual(first["next_offset"]?.intValue, 100)
    let second = await call(.checkFormulas, ["offset": first["next_offset"] ?? .null])
    checkEqual(second["issues"]?.arrayValue?.compactMap { $0["cell"]?.stringValue }, ["A101", "C2"])
    check(second["next_offset"] == nil, "no continuation at end")
    checkEqual(session.formulaIssueCache.buildCount, 1, "both offset pages share one full scan")
    let filtered = await call(.checkFormulas, ["sheet": " Data ", "workbook": .string(AIWorkbooks.label(document))])
    checkEqual(filtered["total"]?.intValue, 1, "sheet names with spaces can be targeted")
    checkEqual(session.formulaIssueCache.buildCount, 2, "a sheet-specific scan has its own cache entry")
    let row = filtered["issues"]?.arrayValue?.first
    checkEqual(row?["sheet"]?.stringValue, " Data ")
    checkEqual(row?["formula"]?.stringValue, "MyName")
    check(row?["reason"]?.stringValue?.contains("defined name called MyName") == true, "readable diagnosis")
    _ = await call(.checkFormulas, ["sheet": "Missing"], error: true)
    _ = await call(.checkFormulas, ["offset": -1], error: true)
    checkEqual(session.sheetIndex, 0, "inspecting another sheet leaves the user's selection alone")
    checkEqual(session.workbook, workbook)
    check(session.revision == 0 && !manager.canUndo, "queries do not create an edit or undo step")

    let read = await call(.readRange, ["sheet": " data ", "range": "C2", "include": ["formulas"]])
    checkEqual(read["sheet"]?.stringValue, row?["sheet"]?.stringValue, "preflight and read resolve the same sheet")
    checkEqual(read["formulas"]?.arrayValue?.first?.arrayValue?.first?.stringValue, "=MyName")
    let qualified = await call(.readRange, ["range": " Data !C2", "include": ["formulas"]])
    checkEqual(qualified["sheet"]?.stringValue, " Data ", "qualified reads preserve the sheet name before the bang")
    let wrote = await call(.writeCells, ["sheet": " data ", "start": "C2", "rows": [[42]]])
    checkEqual(wrote["sheet"]?.stringValue, row?["sheet"]?.stringValue, "preflight, read and write agree on the exact sheet")
    checkEqual(session.workbook.sheets[1].cells[1, 2]?.value, .number(42))
    let refused = await call(.writeCells, ["sheet": "Data", "start": "C2", "rows": [[13]]], error: true)
    check(refused.stringValue?.contains("original data") == true, "the original namesake remains read-only")
    check(session.workbook.sheets[0].cells[1, 2] == nil, "neither write touches the original sheet")
    let fallback = await call(.checkFormulas, ["sheet": "  Data  "])
    checkEqual(fallback["sheet"]?.stringValue, "Data", "trimmed fallback remains available when there is no exact name")

    // 转义后的字节数比原文大，续页必须从实际返回的末尾接上。
    let longSource = #"NOPE(""# + String(repeating: "\"\"\\\n金额", count: 1200) + #"")"#
    var longSheet = Sheet(id: 17, name: "Long")
    for i in 0..<24 { longSheet.cells[i, 0] = Cell(formula: CellFormula(source: longSource)) }
    session.workbook = Workbook(sheets: [longSheet])
    let scansBeforePaging = session.formulaIssueCache.buildCount
    var args: JSONValue = [:]
    var cells: [String] = []
    for pageNumber in 0..<24 {
        let page = await call(.checkFormulas, args)
        let rows = page["issues"]?.arrayValue ?? []
        check(!rows.isEmpty, "every nonempty page makes progress")
        if pageNumber == 0 {
            check(rows.count < 24, "the byte limit takes effect before the item limit")
        }
        for item in rows {
            let prefix = item["formula"]?.stringValue ?? ""
            check(item["formula_truncated"]?.boolValue == true && !prefix.isEmpty && longSource.utf8.starts(with: prefix.utf8),
                  "long formulas report a valid UTF-8 prefix and a truncation flag")
        }
        cells += rows.compactMap { $0["cell"]?.stringValue }
        guard let next = page["next_offset"] else { break }
        checkEqual(next.intValue, cells.count, "next_offset advances by the returned number of issues")
        args = ["offset": next]
    }
    checkEqual(cells, (1...24).map { "A\($0)" }, "budgeted pages visit each formula exactly once")
    checkEqual(session.formulaIssueCache.buildCount, scansBeforePaging + 1, "all budgeted pages share one scan")
    session.workbook.sheets[0].cells[0, 0]?.formula?.source = "SUM(1)"
    let afterEdit = await call(.checkFormulas)
    checkEqual(afterEdit["total"]?.intValue, 23, "the edited formula is gone from the next query")
    checkEqual(session.formulaIssueCache.buildCount, scansBeforePaging + 2, "editing a formula invalidates the cached issues")

    await formulaNavigationChecks()
}

@MainActor
private func formulaNavigationChecks() async {
    Checks.currentGroup = "ui-ai: formula inspection snapshot, document lifecycle and split focus"
    var data = Sheet(id: 12, name: "Data")
    data.cells[1, 2] = Cell(formula: CellFormula(source: "MyName"))
    var hidden = Sheet(id: 13, name: "Hidden")
    hidden.visibility = .hidden
    hidden.cells[1, 2] = data.cells[1, 2]
    var veryHidden = hidden
    veryHidden.id = 14
    veryHidden.name = "Very Hidden"
    veryHidden.visibility = .veryHidden
    let workbook = Workbook(sheets: [data, hidden, veryHidden])
    let session = SheetSession(workbook: workbook)
    let document = WorkbookDocument()
    document.session = session
    let docs = NSDocumentController.shared
    docs.addDocument(document)

    let workspace = WorkspaceWindowController.shared
    let primary = NSDocument()
    let third = NSDocument()
    workspace.host(primary, viewController: NSViewController())
    workspace.host(document, viewController: WorkbookViewController(session: session))
    workspace.host(third, viewController: NSViewController())
    defer {
        workspace.detach(primary)
        workspace.detach(document)
        workspace.detach(third)
        if docs.documents.contains(where: { $0 === document }) { docs.removeDocument(document) }
    }

    let model = FormulaSupportModel(document: document)
    check(model.report == nil, "opening the catalog does not scan the workbook")
    await model.refresh()
    guard let first = model.report, let visible = first.issues.first else { fail("missing inspection snapshot"); return }
    checkEqual(first.issues.map(\.sheetVisibility), [.visible, .hidden, .veryHidden], "hidden sheets are still reported")
    for issue in first.issues.dropFirst() {
        check(!model.selectIssue(issue, version: first.version), "hidden sheets cannot be selected")
    }
    session.workbook.sheets[0].visibility = .hidden
    check(!model.selectIssue(visible, version: first.version), "a sheet hidden after the scan cannot be selected")
    session.workbook.sheets[0].visibility = .visible

    session.workbook.sheets[0].cells[1, 2]?.formula?.source = "DifferentName"
    check(model.report == nil && model.needsRefresh, "an edit marks the panel stale without rescanning")
    check(!model.selectIssue(visible, version: first.version), "a replacement formula cannot be selected from a stale result")
    await model.refresh()
    guard let latest = model.report, let updated = latest.issues.first else { fail("missing refreshed issue"); return }
    checkEqual(updated.source, "DifferentName")
    session.beginEditing(.formulaBar, text: "=123")
    check(!model.selectIssue(updated, version: latest.version), "navigation preserves an unfinished edit")
    checkEqual(session.editing?.text, "=123")
    session.cancelEditing()

    workspace.selectTab(ObjectIdentifier(third))
    check(model.selectIssue(updated, version: latest.version), "a refreshed result selects the cell")
    model.revealWorkbook()
    check(workspace.activeDocument === document, "reveals the workbook after switching tabs")
    checkEqual(session.selection.cursor.a1, "C2")
    workspace.openInSplit(document, alongside: ObjectIdentifier(primary))
    workspace.selectTab(ObjectIdentifier(primary))
    check(workspace.activeDocument === primary, "primary pane has focus before the jump")
    check(model.selectIssue(updated, version: latest.version), "selects the formula while its workbook is in the secondary pane")
    model.revealWorkbook()
    check(workspace.focusedDocument === document, "reveals and focuses the formula's pane")
    checkEqual(workspace.tabState.activeTabID, ObjectIdentifier(primary), "the split layout stays in place")

    document.session = SheetSession(workbook: workbook)
    check(model.session == nil && !model.selectIssue(updated, version: latest.version), "an old panel cannot navigate a replaced session")
    document.session = session

    await formulaScanVersionChecks(model, session: session)
    let closing = PausedFormulaScan()
    let pending = Task { await model.refresh(using: closing.inspect) }
    await closing.waitUntilStarted()
    document.close()
    closing.release.continuation.finish()
    await pending.value
    let cancelledOnClose = await closing.wasCancelled()
    check(cancelledOnClose, "closing the workbook cancels the running scan")
    check(model.session == nil && model.report == nil, "closing the workbook drops the snapshot and leaves only the catalog")
    check(!model.selectIssue(updated, version: latest.version), "a retained panel cannot navigate a closed document")
}

@MainActor
private func formulaScanVersionChecks(_ model: FormulaSupportModel, session: SheetSession) async {
    Checks.currentGroup = "ui-ai: stale or cancelled formula scans cannot publish a report"
    session.workbook.sheets[0].cells[0, 0] = Cell(formula: CellFormula(source: "B1"))
    session.workbook.sheets[0].cells[0, 1] = Cell(value: .number(1))
    session.workbook.sheets[0].cells[1, 2] = nil
    session.workbook.sheets[1].cells[1, 2] = nil
    session.workbook.sheets[2].cells[1, 2] = nil

    // 空结果停在后台，等编辑建立循环以后才回到面板。
    let oldEmpty = PausedFormulaScan()
    let pending = Task { await model.refresh(using: oldEmpty.inspect) }
    await oldEmpty.waitUntilStarted()
    session.workbook.sheets[0].cells[0, 1] = Cell(formula: CellFormula(source: "A1"))
    oldEmpty.release.continuation.finish()
    await pending.value
    check(model.report == nil && model.needsRefresh, "a late empty scan cannot say the changed workbook is clean")
    await model.refresh()
    guard let circular = model.report, let a1 = circular.issues.first else { fail("missing circular formula"); return }
    checkEqual(circular.issues.map(\.reasons), [[.circular], [.circular]])

    let oldCircular = PausedFormulaScan()
    let superseded = Task { await model.refresh(using: oldCircular.inspect) }
    await oldCircular.waitUntilStarted()
    session.workbook.sheets[0].cells[0, 1] = Cell(value: .number(2))
    check(!model.selectIssue(a1, version: circular.version), "a resolved cycle cannot jump even though A1's formula is unchanged")
    await model.refresh()
    oldCircular.release.continuation.finish()
    await superseded.value
    let cancelledOnRefresh = await oldCircular.wasCancelled()
    check(cancelledOnRefresh, "refresh cancels the superseded scan")
    checkEqual(model.report?.version, session.workbookVersion, "the current snapshot survives the cancelled task returning")
    checkEqual(model.report?.issues.isEmpty, true, "only the current clean report is shown")
}

/// 用信号等到后台拿到结果再修改工作簿，避免靠时间长短判断扫描顺序。
private struct PausedFormulaScan: Sendable {
    private let started = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    private let finished = AsyncStream<Bool>.makeStream()

    func inspect(_ workbook: Workbook, _ cache: RecalcCache) async -> [FormulaIssue] {
        let issues = workbook.formulaIssues(cache: cache)
        started.continuation.yield(())
        var gate = release.stream.makeAsyncIterator()
        _ = await gate.next()
        finished.continuation.yield(Task.isCancelled)
        return issues
    }

    func waitUntilStarted() async {
        var signal = started.stream.makeAsyncIterator()
        _ = await signal.next()
    }

    func wasCancelled() async -> Bool {
        var signal = finished.stream.makeAsyncIterator()
        return await signal.next() ?? false
    }
}
