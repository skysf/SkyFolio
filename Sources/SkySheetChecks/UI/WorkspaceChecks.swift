import AppKit
import Foundation
import SkyDocs
import SkySheetCore
import SkySheetFiles
import SkySheetMCPKit

/// 工作区 MCP 工具（list_workspace / create_file / manage_workspace）、L2/L3 权限、窗口分屏/撤销与 AI 连接状态自检。
@MainActor
func workspaceUIChecks() async {
    Checks.currentGroup = "workspace: MCP tools, L2/L3 access and AI client directory"
    do {
        let temp = try makeTemporaryDirectory()
        let catalogURL = temp.appendingPathComponent("workspace.json")
        let localRoot = temp.appendingPathComponent("Local", isDirectory: true)
        let icloudRoot = temp.appendingPathComponent("iCloud", isDirectory: true)
        let testStore = WorkspaceStore(catalogURL: catalogURL, localRootURL: localRoot, iCloudRootURL: .some(icloudRoot))
        WorkspaceController.shared.replaceStoreForTesting(testStore)

        let originalConfirm = AIWorkspaceTools.confirmDeletion
        let originalTimeout = AIWorkspaceTools.requestTimeoutSeconds
        defer {
            AIWorkspaceTools.confirmDeletion = originalConfirm
            AIWorkspaceTools.requestTimeoutSeconds = originalTimeout
            AIWorkbooks.open.forEach { $0.close() }
            AIDocumentTools.open.forEach { $0.close() }
            AIClientDirectory.shared.resetLiveClientsForTesting()
        }

        func call(_ tool: MCPToolName, _ args: JSONValue = [:], client: String = "codex-cli",
                  expectError: Bool = false) async -> JSONValue {
            let response = await AIToolRouter.shared.handle(.init(tool: tool.rawValue, arguments: args, client: client))
            let text = response["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            checkEqual(response["isError"]?.boolValue, expectError, "\(tool.rawValue) -> \(text)")
            if expectError { return .string(text) }
            return (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .null
        }

        let project = try testStore.createProjectFolder(name: "Mortgage 2026", storage: .iCloud)
        WorkspaceController.shared.refresh()
        await WorkspaceController.shared.waitForScans()

        // L2：list_workspace 可读。
        let listed = await call(.listWorkspace, client: "codex-cli")
        checkEqual(listed["access_level"]?.stringValue, "L2", "reports L2 by default")
        checkEqual(listed["projects"]?.arrayValue?.first?["name"]?.stringValue, "Mortgage 2026", "lists project")
        check(AIClientDirectory.shared.isConnected(.codex), "MCP handshake marks Codex as connected")

        // L2：非法 open 参数必须在写入磁盘前拒绝，不得留下孤立文件。
        _ = await call(.createFile, [
            "project": "Mortgage 2026",
            "name": "InvalidOpen.md",
            "open": "yes",
        ], expectError: true)
        check(!FileManager.default.fileExists(atPath: project.url.appendingPathComponent("InvalidOpen.md").path),
              "invalid open argument rejected before creating file")

        // L2：create_file 保留已有子目录的首尾空格（" Reports" 不得写进 "Reports"）。
        let spacedDir = project.url.appendingPathComponent(" Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: spacedDir, withIntermediateDirectories: true)
        let spacedCreated = await call(.createFile, [
            "project": "Mortgage 2026",
            "subfolder": " Reports",
            "name": "Summary.md",
            "open": false,
        ], client: "codex-cli")
        checkEqual(spacedCreated["created"]?.boolValue, true, "L2 creates file inside spaced subfolder")
        check(FileManager.default.fileExists(atPath: spacedDir.appendingPathComponent("Summary.md").path),
              "file written into exact spaced subfolder")
        check(!FileManager.default.fileExists(atPath: project.url.appendingPathComponent("Reports").path),
              "trimmed sibling directory was not created")

        // L2：create_file 允许在已登记项目内创建 .xlsx 和 .md，拒绝越界与覆盖。
        let createdXLSX = await call(.createFile, [
            "project": "Mortgage 2026",
            "name": "Comparison.xlsx",
        ], client: "antigravity-ide")
        checkEqual(createdXLSX["created"]?.boolValue, true, "L2 creates xlsx in project")
        check(AIClientDirectory.shared.isConnected(.antigravity), "MCP handshake marks Antigravity as connected")
        guard let xlsxPath = createdXLSX["path"]?.stringValue else { fail("missing created xlsx path"); return }
        check(FileManager.default.fileExists(atPath: xlsxPath), "created xlsx exists")

        // 统一窗口模式不挂载 WorkbookWindowController 时，SpreadsheetView.undoManager 直连文档撤销管理器，
        // 且切换标签前自动提交格内未按回车的草稿输入，避免切回后丢失。
        if let openBook = AIWorkbooks.open.first(where: { $0.fileURL?.standardizedFileURL.path == URL(fileURLWithPath: xlsxPath).standardizedFileURL.path }),
           let session = openBook.session {
            // 隔离测试工作簿的自动保存历史和备份到临时目录，不写入用户的 Application Support。
            if let loaded = openBook.loaded {
                let xlsxURL = URL(fileURLWithPath: xlsxPath)
                openBook.attachAutosave(
                    url: xlsxURL,
                    loaded: loaded,
                    history: WorkbookHistory(file: xlsxURL, root: temp.appendingPathComponent("History", isDirectory: true)),
                    backups: BackupStore(root: temp.appendingPathComponent("Backups", isDirectory: true))
                )
            }
            let grid = SpreadsheetView(session: session)
            check(grid.undoManager === openBook.undoManager, "SpreadsheetView.undoManager resolves workbook undoManager directly")
            session.apply("Edit Cell", groupUndo: true) { wb in
                wb.sheets[0].cells[CellAddress(row: 0, column: 0)] = Cell(value: .number(42))
            }
            checkEqual(session.sheet.cells[CellAddress(row: 0, column: 0)]?.value, .number(42), "edited cell written")
            grid.undo(nil)
            check(session.sheet.cells[CellAddress(row: 0, column: 0)] == nil, "SpreadsheetView.undo reverts edit via workbook undoManager")
            grid.redo(nil)
            checkEqual(session.sheet.cells[CellAddress(row: 0, column: 0)]?.value, .number(42), "SpreadsheetView.redo restores edit")

            // 模拟统一窗口切换标签：只读 MCP show (focusTab) 绝不提交草稿；用户主动切标签才会提交草稿。
            let wc = WorkspaceWindowController.shared
            let dummyDoc = NSDocument()
            wc.host(openBook, viewController: WorkbookViewController(session: session), activate: true)
            wc.host(dummyDoc, viewController: NSViewController(), activate: false)
            session.select(CellAddress(row: 1, column: 0))
            session.beginEditing(.typing, text: "987")
            check(session.editing != nil, "cell editing draft active before focusTab")
            _ = wc.focusTab(for: dummyDoc)
            checkEqual(wc.tabState.activeTabID, ObjectIdentifier(openBook),
                       "read-only MCP show defers tab switch while user is actively typing in a cell")
            checkEqual(session.editing?.text, "987", "read-only MCP show does not commit or discard user cell draft")
            check(session.sheet.cells[CellAddress(row: 1, column: 0)] == nil, "read-only MCP show leaves workbook cell untouched")
            // MCP 非交互式 open_file/create_file 经 revealTab 呈现后台标签时，同样保留用户编辑标签与草稿。
            _ = await wc.performNonInteractive {
                wc.revealTab(for: dummyDoc)
            }
            checkEqual(wc.tabState.activeTabID, ObjectIdentifier(openBook),
                       "non-interactive MCP revealTab keeps user's active editing tab on screen")
            checkEqual(session.editing?.text, "987", "non-interactive MCP revealTab preserves active workbook draft")
            check(session.sheet.cells[CellAddress(row: 1, column: 0)] == nil, "non-interactive MCP revealTab leaves draft unwritten")
            // 回收前锁定编辑期间，不允许产生新的格内输入、修改或消耗 UndoManager 栈；解锁后撤销仍完整可用。
            session.isEditingLocked = true
            session.commitEditing(groupUndo: true)
            checkEqual(session.editing?.text, "987", "locked session ignores commitEditing during trash critical section")
            session.apply("Blocked Edit") { wb in
                wb.sheets[0].cells[CellAddress(row: 5, column: 5)] = Cell(value: .number(999))
            }
            check(session.sheet.cells[CellAddress(row: 5, column: 5)] == nil, "locked session blocks new workbook edits")
            let savedDraft = session.editing
            session.editing = nil
            grid.undo(nil)
            checkEqual(session.sheet.cells[CellAddress(row: 0, column: 0)]?.value, .number(42),
                       "locked SpreadsheetView.undo does not mutate workbook")
            check(openBook.undoManager?.canUndo == true, "locked SpreadsheetView.undo does not consume UndoManager stack")
            session.editing = savedDraft
            session.isEditingLocked = false
            // 卸载后台无关标签时绝不提交当前工作簿的格内草稿。
            wc.detach(dummyDoc)
            checkEqual(session.editing?.text, "987", "detaching another document preserves active workbook draft")
            check(session.sheet.cells[CellAddress(row: 1, column: 0)] == nil, "detaching another document does not write draft cell")
            wc.selectTab(nil)
            check(session.editing == nil, "user tab switch committed active cell editing")
            checkEqual(session.sheet.cells[CellAddress(row: 1, column: 0)]?.value, .number(987),
                       "uncommitted draft preserved as cell value across user tab switch")
            wc.detach(openBook)
            openBook.finishAutosave()
        } else {
            fail("expected created workbook to be open")
        }

        // AI 新建的工作簿首张表就是 AI 表，可直接写入。
        _ = await call(.writeCells, [
            "sheet": "Sheet1",
            "start": "A1",
            "rows": [["Rate", "Payment"], [0.031, "=PMT(A2/12,360,-1000000)"]],
        ], client: "antigravity-ide")

        // 原文件被外部移走但 NSDocumentController 仍持有该 URL 的已开文档时，create_file 不应把旧内存文档当成新建文件返回。
        let stalePathURL = project.url.appendingPathComponent("StaleOpenPath.md")
        try Data("# old open".utf8).write(to: stalePathURL)
        let (staleDoc, _) = try await NSDocumentController.shared.openDocument(withContentsOf: stalePathURL, display: false)
        let movedStale = temp.appendingPathComponent("StaleOpenPathMoved.md")
        try FileManager.default.moveItem(at: stalePathURL, to: movedStale)
        // 模拟 NSDocument 仍挂着旧 URL（例如网络卷或未收到 presentedItemDidMove）。
        staleDoc.fileURL = stalePathURL
        let recreated = await call(.createFile, [
            "project": "Mortgage 2026",
            "name": "StaleOpenPath.md",
            "content": "# brand new\n",
            "open": true,
        ])
        checkEqual(recreated["created"]?.boolValue, true, "create_file creates new file at vacated path")
        checkEqual(recreated["opened"]?.boolValue, false, "create_file refuses reusing stale open document at same URL")
        check(recreated["open_error"]?.stringValue != nil, "create_file reports open_error when stale open document occupies URL")
        staleDoc.close()

        // 拒绝覆盖已有文件、拒绝路径穿越、拒绝未知项目。
        _ = await call(.createFile, ["project": "Mortgage 2026", "name": "Comparison.xlsx"], expectError: true)
        _ = await call(.createFile, ["project": "Mortgage 2026", "name": "Bad.xlsx", "subfolder": "../outside"], expectError: true)
        _ = await call(.createFile, ["project": "Unknown Project", "name": "Test.md"], expectError: true)

        let createdMD = await call(.createFile, [
            "project": "Mortgage 2026",
            "name": "Checklist.md",
            "content": "# Mortgage Checklist\n\n- Compare rates\n",
            "open": false,
        ], client: "workbuddy-cn")
        checkEqual(createdMD["created"]?.boolValue, true, "L2 creates markdown in project")
        check(AIClientDirectory.shared.isConnected(.workBuddyChina), "MCP handshake marks WorkBuddy China as connected")
        check(!AIClientDirectory.shared.isConnected(.workBuddyChina, now: Date().addingTimeInterval(AIClientDirectory.liveActivityTTL + 10)),
              "live activity expires instead of sticking forever")

        // 断开操作后立刻清除实时握手状态；但通过项目配置或 --mcp-config 实际连通的 Claude Code 刷新后应保持在线。
        AIClientDirectory.shared.noteConnectedClient("workbuddy-global")
        check(AIClientDirectory.shared.isConnected(.workBuddyGlobal), "live client recorded before disconnect")
        AIClientDirectory.shared.noteDisconnected(.workBuddyGlobal)
        check(!AIClientDirectory.shared.isConnected(.workBuddyGlobal), "disconnect clears live client status")

        AIClientDirectory.shared.noteConnectedClient("claude-code")
        AIClientDirectory.shared.refresh()
        check(AIClientDirectory.shared.isConnected(.claudeCode), "refresh preserves active live Claude Code session")
        AIClientDirectory.shared.noteDisconnected(.claudeCode)

        // Codex config.toml 解析：忽略注释、enabled=false 和指向其他副本的路径。
        let expectedHelper = "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp"
        check(!AIClientDirectory.codexConfigHasSkyFolio(text: "# [mcp_servers.skyfolio]\n# command = \"\(expectedHelper)\"\n",
                                                        expectedHelperPath: expectedHelper),
              "commented codex config is not treated as connected")
        check(!AIClientDirectory.codexConfigHasSkyFolio(text: "[mcp_servers.skyfolio]\ncommand = \"\(expectedHelper)\"\nenabled = false\n",
                                                        expectedHelperPath: expectedHelper),
              "disabled codex server is not treated as connected")
        check(!AIClientDirectory.codexConfigHasSkyFolio(text: "[mcp_servers.skyfolio]\ncommand = \"/Other/skyfolio-mcp\"\n",
                                                        expectedHelperPath: expectedHelper),
              "codex server pointing to another copy is not treated as connected")
        check(AIClientDirectory.codexConfigHasSkyFolio(text: "[mcp_servers.skyfolio]\ncommand = \"\(expectedHelper)\"\nenabled = true\n",
                                                       expectedHelperPath: expectedHelper),
              "enabled codex server matching helper path is detected")

        // 验证统一工作区窗口响应 AppKit 主菜单实际发出的保存/另存/复原/版本历史 selector。
        let workspaceWC = WorkspaceWindowController.shared
        check(workspaceWC.responds(to: #selector(NSDocument.save(_:))), "WorkspaceWindowController responds to saveDocument:")
        check(workspaceWC.responds(to: #selector(NSDocument.saveAs(_:))), "WorkspaceWindowController responds to saveDocumentAs:")
        check(workspaceWC.responds(to: #selector(NSDocument.revertToSaved(_:))), "WorkspaceWindowController responds to revertDocumentToSaved:")
        check(workspaceWC.responds(to: #selector(WorkbookDocument.showVersionHistory(_:))), "WorkspaceWindowController responds to showVersionHistory:")

        // 客户端 A 上报过的模型按客户端保留：B 插入调用后不会借用 A 的模型，A 恢复调用时仍保留原模型。
        AISession.shared.noteCall(client: "claude-code")
        AISession.shared.model = "claude-opus-4"
        let modelIsolated = await call(.createFile, [
            "project": "Mortgage 2026",
            "name": "IsolatedAuthor.xlsx",
            "open": false,
        ], client: "codex-cli")
        if let isoPath = modelIsolated["path"]?.stringValue {
            let isoWB = try XLSXReader.read(Data(contentsOf: URL(fileURLWithPath: isoPath)))
            checkEqual(isoWB.sheets.first?.role.authorship?.created.author, .ai(client: "Codex", model: nil),
                       "create_file never borrows prior client's model")
            checkEqual(isoWB.sheets.first?.tabColor, AIAuthorship.defaultTabColor,
                       "AI-created workbook writes persistent purple AI tabColor")
        }
        AISession.shared.noteCall(client: "claude-code")
        checkEqual(AISession.shared.model, "claude-opus-4",
                   "prior client's reported model is preserved across another client's calls")
        // 不排队的 get_status 轮询只续期活跃计时，绝不改写当前客户端署名或模型。
        _ = await call(.getStatus, client: "deepseek-desktop")
        checkEqual(AISession.shared.clientName, "Claude Code", "get_status polling does not overwrite active client name")
        checkEqual(AISession.shared.model, "claude-opus-4", "get_status polling does not overwrite active client model")

        // 已取消登记的失效项目 ID 不能静默回落到独立默认目录新建文件。
        WorkspaceController.shared.errorMessage = nil
        WorkspaceController.shared.createFile(kind: .markdown, name: "MustNotFallback.md", projectID: UUID(), storage: .local)
        check(WorkspaceController.shared.errorMessage != nil, "unregistered project ID sets error instead of falling back")
        check(!FileManager.default.fileExists(atPath: localRoot.appendingPathComponent("MustNotFallback.md").path),
              "unregistered project ID does not create file in default local root")
        WorkspaceController.shared.errorMessage = nil

        // list_workspace 明确区分不可由 open_file 打开的 PowerPoint 文件（openable: false）。
        try Data("fake pptx".utf8).write(to: project.url.appendingPathComponent("Deck.pptx"))
        let projectListing = await call(.listWorkspace, ["project": "Mortgage 2026"])
        let listedFiles = projectListing["files"]?.arrayValue ?? []
        let pptxEntry = listedFiles.first { $0["name"]?.stringValue == "Deck.pptx" }
        let mdEntry = listedFiles.first { $0["name"]?.stringValue == "Checklist.md" }
        checkEqual(pptxEntry?["openable"]?.boolValue, false, "pptx marked openable: false in list_workspace")
        checkEqual(mdEntry?["openable"]?.boolValue, true, "markdown marked openable: true in list_workspace")

        // 超过扫描深度上限时，list_workspace 搜索也必须报告 truncated = true。
        var deepDir = project.url
        for level in 1...(WorkspaceStore.maxScanDepth + 2) {
            deepDir = deepDir.appendingPathComponent("Depth\(level)", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: deepDir, withIntermediateDirectories: true)
        try Data("# buried".utf8).write(to: deepDir.appendingPathComponent("BuriedNeedle.md"))
        let truncatedSearch = await call(.listWorkspace, ["project": "Mortgage 2026", "query": "BuriedNeedle"])
        checkEqual(truncatedSearch["truncated"]?.boolValue, true, "list_workspace reports truncated when scan hit depth cap")

        // L2 下拒绝 manage_workspace。
        let l2Refusal = await call(.manageWorkspace, ["action": "create_project", "name": "Blocked"], expectError: true)
        check(l2Refusal.stringValue?.contains("L3") == true, "L2 refusal explains how to enable L3")

        // 切到 L3：允许创建/重命名/取消登记项目，删除前必须经过用户确认。
        try testStore.setMCPAccessLevel(.l3)
        WorkspaceController.shared.refresh()
        await WorkspaceController.shared.waitForScans()

        let newProj = await call(.manageWorkspace, ["action": "create_project", "name": "Q4 Budget", "storage": "local"],
                                 client: "deepseek-desktop")
        checkEqual(newProj["created"]?.boolValue, true, "L3 creates project")
        check(AIClientDirectory.shared.isConnected(.deepSeek), "MCP handshake marks DeepSeek as connected")

        _ = await call(.manageWorkspace, ["action": "rename_project", "project": "Q4 Budget", "new_name": "Q4 Plan"])

        // 切换新建目标项目时，不得把当前浏览项目的子目录拼到目标项目里。
        let subA = project.url.appendingPathComponent("SubOnlyA", isDirectory: true)
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        let q4Project = try testStore.resolveProject("Q4 Plan")
        WorkspaceController.shared.selectSection(.project(project.id))
        WorkspaceController.shared.openSubfolder("SubOnlyA")
        WorkspaceController.shared.createFile(kind: .markdown, name: "AtQ4Root.md", projectID: q4Project.id, storage: .local)
        check(FileManager.default.fileExists(atPath: q4Project.url.appendingPathComponent("AtQ4Root.md").path),
              "new file lands at target project root when switching project")
        check(!FileManager.default.fileExists(atPath: q4Project.url.appendingPathComponent("SubOnlyA").path),
              "source project subfolder is not created in target project")

        let unlinked = await call(.manageWorkspace, ["action": "unlink_project", "project": "Q4 Plan"])
        checkEqual(unlinked["files_kept_on_disk"]?.boolValue, true, "unlink keeps folder on disk")

        // 嵌套已登记项目根（及其上级目录）在 L3 下也必须禁止删除。
        let wrapperDir = project.url.appendingPathComponent("NestedWrap", isDirectory: true)
        let nestedProjDir = wrapperDir.appendingPathComponent("SubProject", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedProjDir, withIntermediateDirectories: true)
        let nestedProj = try testStore.linkProjectFolder(url: nestedProjDir)
        var promptAsked = false
        AIWorkspaceTools.confirmDeletion = { _ in promptAsked = true; return .approved }
        _ = await call(.manageWorkspace, ["action": "delete_file", "project": "Mortgage 2026", "path": "NestedWrap/SubProject"],
                       expectError: true)
        check(!promptAsked, "refuses deleting nested registered project root before prompting")
        _ = await call(.manageWorkspace, ["action": "delete_file", "project": "Mortgage 2026", "path": "NestedWrap"],
                       expectError: true)
        check(!promptAsked, "refuses deleting ancestor folder containing a nested registered project")
        try testStore.removeProject(id: nestedProj.id)

        // 位于项目外、但指向项目内文件的软链接必须被拒绝，不能借目标路径通过归属检查。
        guard let mdPath = createdMD["path"]?.stringValue else { fail("missing md path"); return }
        let outsideSymlink = temp.appendingPathComponent("outside-link-to-project.md")
        try FileManager.default.createSymbolicLink(at: outsideSymlink, withDestinationURL: URL(fileURLWithPath: mdPath))
        promptAsked = false
        _ = await call(.manageWorkspace, ["action": "delete_file", "path": .string(outsideSymlink.path)], expectError: true)
        check(!promptAsked, "refuses deleting terminal symlink outside project pointing inside project")
        check(WorkspaceStore.lstatIdentity(atPath: outsideSymlink.path)?.isSymlink == true, "outside symlink untouched")
        check(FileManager.default.fileExists(atPath: mdPath), "target inside project untouched")

        // 删除项目外文件即使在 L3 也必须拒绝，且不会弹确认框。
        let outsideFile = temp.appendingPathComponent("outside-protected.md")
        try Data("keep".utf8).write(to: outsideFile)
        _ = await call(.manageWorkspace, ["action": "delete_file", "path": .string(outsideFile.path)], expectError: true)
        check(!promptAsked, "refuses outside-project deletion before prompting user")
        check(FileManager.default.fileExists(atPath: outsideFile.path), "outside file untouched")

        // 删除项目根目录本身也要拒绝。
        _ = await call(.manageWorkspace, ["action": "delete_file", "path": .string(project.url.path)], expectError: true)
        check(!promptAsked, "refuses deleting project root")

        // 目标工作簿存在格内编辑草稿或没写进文件的改动时，delete_file 必须直接拒绝，绝不替用户提交草稿。
        if let openBook = AIWorkbooks.open.first(where: { $0.fileURL?.standardizedFileURL.path == URL(fileURLWithPath: xlsxPath).standardizedFileURL.path }),
           let session = openBook.session {
            session.select(CellAddress(row: 2, column: 0))
            session.beginEditing(.typing, text: "555")
            promptAsked = false
            _ = await call(.manageWorkspace, ["action": "delete_file", "path": .string(xlsxPath)], expectError: true)
            check(!promptAsked, "refuses deleting workbook with active cell draft before prompting")
            checkEqual(session.editing?.text, "555", "delete pre-check does not commit user cell draft")
            check(session.sheet.cells[CellAddress(row: 2, column: 0)] == nil, "draft cell remains unwritten on disk and model")
            session.cancelEditing()

            openBook.lastSaveIssue = WorkbookAutosave.Issue.externalChange
            promptAsked = false
            _ = await call(.manageWorkspace, ["action": "delete_file", "path": .string(xlsxPath)], expectError: true)
            check(!promptAsked, "refuses deleting workbook whose last save failed before prompting")
            check(FileManager.default.fileExists(atPath: xlsxPath), "unsaved workbook remains on disk")
            check(AIWorkbooks.open.contains(where: { $0 === openBook }), "unsaved workbook stays open")
            openBook.lastSaveIssue = nil
        }

        // 等待确认期间若目标文件被调包（inode 改变），批准后也必须拒绝删除。
        let swapURL = project.url.appendingPathComponent("SwapTarget.md")
        try Data("# original".utf8).write(to: swapURL)
        AIWorkspaceTools.confirmDeletion = { req in
            checkEqual(req.client, "Codex", "confirmation names requesting client")
            let movedAside = temp.appendingPathComponent("SwapOriginalMoved.md")
            try? FileManager.default.moveItem(at: swapURL, to: movedAside)
            try? Data("# replacement".utf8).write(to: swapURL)
            return .approved
        }
        AISession.shared.noteCall(client: "antigravity-ide")
        let swapErr = await call(.manageWorkspace, ["action": "delete_file", "path": .string(swapURL.path)],
                                 client: "codex-cli", expectError: true)
        check(swapErr.stringValue?.contains("changed") == true, "TOCTOU swap rejected after confirmation")
        checkEqual(try String(contentsOf: swapURL, encoding: .utf8), "# replacement", "replacement file untouched")

        // 无可见工作区窗口（后台唤起）时拒绝删除并提示先打开 SkyFolio。
        AIWorkspaceTools.confirmDeletion = { _ in .noVisibleWindow }
        let noWinErr = await call(.manageWorkspace, ["action": "delete_file", "path": .string(swapURL.path)], expectError: true)
        check(noWinErr.stringValue?.contains("open SkyFolio") == true, "no visible workspace window refuses deletion cleanly")
        check(FileManager.default.fileExists(atPath: swapURL.path), "file untouched when no window visible")

        // 排队已超出请求预算时，不得再弹出删除确认框。
        AIWorkspaceTools.requestTimeoutSeconds = 1.0
        promptAsked = false
        AIWorkspaceTools.confirmDeletion = { _ in promptAsked = true; return .approved }
        let timeoutErr = await call(.manageWorkspace, ["action": "delete_file", "path": .string(swapURL.path)], expectError: true)
        check(!promptAsked, "expired request does not prompt for deletion")
        check(timeoutErr.stringValue?.contains("timed out") == true, "expired request returns timeout error")
        AIWorkspaceTools.requestTimeoutSeconds = originalTimeout

        // 缺少 client 名时，确认框显示中性称呼，绝不借用 AISession 里其他客户端的名字。
        AISession.shared.noteCall(client: "antigravity-ide")
        var observedClient = ""
        AIWorkspaceTools.confirmDeletion = { req in
            observedClient = req.client
            return .declined
        }
        let anonResp = await AIToolRouter.shared.handle(.init(
            tool: MCPToolName.manageWorkspace.rawValue,
            arguments: ["action": "delete_file", "path": .string(swapURL.path)],
            client: nil
        ))
        checkEqual(anonResp["isError"]?.boolValue, true, "declined anonymous delete returns error")
        check(observedClient != "Antigravity", "missing client name does not borrow prior client from AISession")
        checkEqual(observedClient, "An AI client", "missing client name uses neutral label")

        // 用户拒绝确认时，文件原封不动。
        AIWorkspaceTools.confirmDeletion = { req in
            promptAsked = true
            checkEqual(req.projectName, "Mortgage 2026", "confirmation names owning project")
            return .declined
        }
        _ = await call(.manageWorkspace, ["action": "delete_file", "path": .string(mdPath)], expectError: true)
        check(promptAsked, "asked user before delete")
        check(FileManager.default.fileExists(atPath: mdPath), "declined delete leaves file intact")

        // 统一窗口分屏：3 标签中激活副窗格时保留原配对只对调主副，关闭至只剩 1 个标签时自动退出分屏。
        let splitDocA = try await NSDocumentController.shared.openDocument(withContentsOf: URL(fileURLWithPath: mdPath), display: false).0
        let splitDocB = try await NSDocumentController.shared.openDocument(withContentsOf: swapURL, display: false).0
        let splitDocC = NSDocument()
        let wc = WorkspaceWindowController.shared
        wc.host(splitDocA, viewController: NSViewController(), activate: true)
        wc.host(splitDocB, viewController: NSViewController(), activate: true)
        wc.host(splitDocC, viewController: NSViewController(), activate: true)
        wc.openInSplit(splitDocC, alongside: ObjectIdentifier(splitDocB))
        check(wc.tabState.isSplitView, "split view enabled with B and C")
        checkEqual(wc.tabState.activeTabID, ObjectIdentifier(splitDocB), "split view preserves primary tab B")
        checkEqual(wc.tabState.secondaryTabID, ObjectIdentifier(splitDocC), "split view places C in secondary pane")
        // 非焦点抢占的 MCP show (focusTab) 不应把焦点从主窗格 B 移走；交互式显露 (revealTab) 则把焦点移入副窗格 C 且保持分屏布局稳定。
        check(wc.focusTab(for: splitDocC), "focusTab acknowledges visible secondary tab C")
        checkEqual(wc.tabState.activeTabID, ObjectIdentifier(splitDocB), "read-only focusTab does not steal active tab from B")
        check(wc.focusedDocument === splitDocB, "read-only focusTab keeps keyboard focus on primary pane B")
        check(wc.revealTab(for: splitDocC), "revealTab focuses secondary tab C for interactive reopen")
        check(wc.focusedDocument === splitDocC, "revealTab moves keyboard focus into secondary pane C")
        check(wc.activeDocument === splitDocC, "revealTab routes document commands to secondary pane C")
        checkEqual(wc.tabState.activeTabID, ObjectIdentifier(splitDocB), "revealTab keeps split layout stable without jumping panes")
        checkEqual(wc.tabState.secondaryTabID, ObjectIdentifier(splitDocC), "revealTab keeps C in secondary pane")
        wc.selectTab(ObjectIdentifier(splitDocC))
        checkEqual(wc.tabState.activeTabID, ObjectIdentifier(splitDocC), "activating secondary tab C makes C active")
        checkEqual(wc.tabState.secondaryTabID, ObjectIdentifier(splitDocB), "activating secondary tab C preserves pair with B instead of switching to A")
        wc.detach(splitDocA)
        wc.detach(splitDocC)
        check(!wc.tabState.isSplitView, "closing down to one tab exits split view")
        check(wc.tabState.secondaryTabID == nil, "secondaryTabID cleared when exiting split view")
        checkEqual(wc.tabState.activeTabID, ObjectIdentifier(splitDocB), "remaining tab becomes active")
        wc.detach(splitDocB)
        splitDocA.close()
        splitDocB.close()

        // open_file 遇到项目根目录被掉包成指向外部的软链时必须拒绝，但直接打开外部目标目录里的真实路径不应被误拦；
        // 且指定项目查询 list_workspace(project:) 不扫描其他失效项目，项目页选中失效项目时保留可读错误原因。
        let guardedProj = try testStore.createProjectFolder(name: "Guarded Open", storage: .local)
        let guardedMoved = temp.appendingPathComponent("GuardedMoved", isDirectory: true)
        let guardedDecoy = temp.appendingPathComponent("GuardedDecoy", isDirectory: true)
        try FileManager.default.createDirectory(at: guardedDecoy, withIntermediateDirectories: true)
        let decoyFile = guardedDecoy.appendingPathComponent("Leak.md")
        try Data("# decoy".utf8).write(to: decoyFile)
        try FileManager.default.moveItem(at: guardedProj.url, to: guardedMoved)
        try FileManager.default.createSymbolicLink(at: guardedProj.url, withDestinationURL: guardedDecoy)
        let swappedOpenErr = await call(.openFile, ["path": .string(guardedProj.url.appendingPathComponent("Leak.md").path)],
                                        expectError: true)
        check(swappedOpenErr.stringValue?.localizedCaseInsensitiveContains("re-link") == true
              || swappedOpenErr.stringValue?.localizedCaseInsensitiveContains("original authorized folder") == true,
              "open_file rejects file under swapped project root")
        let directExternalOpen = await call(.openFile, ["path": .string(decoyFile.path)])
        checkEqual(directExternalOpen["title"]?.stringValue, "decoy",
                   "open_file still allows direct external path that a stale project symlink happens to point to")
        if let openedDecoy = AIDocumentTools.open.first(where: { $0.fileURL?.standardizedFileURL.path == decoyFile.standardizedFileURL.path }) {
            openedDecoy.close()
        }
        // 指定项目查询不触发对失效项目 Guarded Open 的扫描（projects 数组里不包含 Guarded Open 的 error 字段）。
        let scopedList = await call(.listWorkspace, ["project": "Mortgage 2026"])
        let scopedProjects = scopedList["projects"]?.arrayValue ?? []
        let guardedMeta = scopedProjects.first { $0["name"]?.stringValue == "Guarded Open" }
        check(guardedMeta?["error"] == nil, "list_workspace(project:) does not scan unrelated projects")
        // 选中失效项目页时保留扫描错误，不再伪装成空项目。
        WorkspaceController.shared.refresh()
        await WorkspaceController.shared.waitForScans()
        WorkspaceController.shared.selectSection(.project(guardedProj.id))
        await WorkspaceController.shared.waitForScans()
        check(WorkspaceController.shared.activeFolderError != nil, "broken project view preserves scan error instead of empty state")
        WorkspaceController.shared.selectSection(.recent)
        try? FileManager.default.removeItem(at: guardedProj.url)
        try testStore.removeProject(id: guardedProj.id)

        // 用户同意确认时，文件移入废纸篓（而非消失在项目里）并关闭已开文档。
        AIWorkspaceTools.confirmDeletion = { _ in .approved }
        let trashed = await call(.manageWorkspace, ["action": "delete_file", "path": .string(xlsxPath)])
        checkEqual(trashed["trashed"]?.boolValue, true, "approved delete moves file to Trash")
        check(!FileManager.default.fileExists(atPath: xlsxPath), "deleted file removed from project folder")
        if let trashPath = trashed["trash_path"]?.stringValue {
            check(FileManager.default.fileExists(atPath: trashPath), "trashed file exists in Trash")
            try? FileManager.default.removeItem(atPath: trashPath)
        }

        // 所有客户端的复制提示词都包含 skyfolio-mcp；WorkBuddy 提示词明确提醒信任与新开会话。
        for kind in AIClientKind.allCases {
            let prompt = kind.setupPrompt(helper: "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp")
            check(prompt.contains("skyfolio-mcp"), "\(kind.rawValue) setup prompt includes helper path")
        }
        for wbKind in [AIClientKind.workBuddyChina, AIClientKind.workBuddyGlobal] {
            let prompt = wbKind.setupPrompt(helper: "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp")
            check(prompt.contains("Trust") && prompt.contains("new chat") && prompt.contains("Do not click Trust yourself"),
                  "\(wbKind.rawValue) setup prompt guides user to Trust without delegating Trust click to agent")
        }

        // 直接从安装包或系统的临时位置里跑：不给连接，说明原因。装在别的可写位置（外置硬盘、主目录）照常能连。
        check(AIHelper.isTemporary(URL(fileURLWithPath: "/private/var/folders/x/T/AppTranslocation/AB-12/d/SkyFolio.app")),
              "a translocated copy is temporary")
        check(!AIHelper.isTemporary(FileManager.default.temporaryDirectory.appendingPathComponent("SkyFolio.app")),
              "a writable location is not")
        check(!AIHelper.isTemporary(URL(fileURLWithPath: "/Applications")), "nor is /Applications")
        check(AIHelper.unavailableReason(temporary: true, hasHelper: false)?.contains("Applications folder") == true,
              "says to move the app first")
        check(AIHelper.unavailableReason(temporary: false, hasHelper: false)?.contains("no AI helper") == true, "says there is no helper")
        checkEqual(AIHelper.unavailableReason(temporary: false, hasHelper: true), nil, "nothing to say when it can connect")
        // 断开以后配置里还有 skyfolio 才算失败；本来就没有时 claude 也报非零，不算。
        let stillThere = Data(#"{"mcpServers":{"skyfolio":{"command":"/x/skyfolio-mcp"}}}"#.utf8)
        check(ClaudeCodeSetup.disconnectFailure(exit: 1, configAfter: stillThere)?.contains("exited with 1") == true,
              "a failed disconnect is reported")
        checkEqual(ClaudeCodeSetup.disconnectFailure(exit: 1, configAfter: Data("{}".utf8)), nil, "nothing left: disconnected")
        // 关于窗口带着第三方许可的全文。
        let credits = AppDelegate.credits.string
        for notice in ThirdPartyNotice.all { check(credits.contains(notice.license), "About shows \(notice.name)'s license") }

        // 独立 Gemini CLI 与 Antigravity 保持各自署名；WorkBuddy CLI 握手上报服务名 "skyfolio" 时不污染 Other AI，
        // 且无法归属时写入切回中性 "AI" 而不继承上一位客户端的署名和模型。
        checkEqual(AIAuthorship.brand(ofClient: "gemini-cli"), "Gemini", "standalone Gemini CLI keeps Gemini brand")
        checkEqual(AIAuthorship.brand(ofClient: "antigravity-ide"), "Antigravity", "Antigravity keeps Antigravity brand")
        checkEqual(AIAuthorship.brand(ofClient: "skyfolio"), "AI", "server name skyfolio never becomes sheet brand")
        checkEqual(AIClientDirectory.resolveAmbiguousClientName("skyfolio", workBuddyChinaConnected: false), nil,
                   "unconfigured ambiguous skyfolio client falls back to nil")
        checkEqual(AIClientDirectory.resolveAmbiguousClientName("skyfolio", workBuddyChinaConnected: true), "workbuddy-cn",
                   "connected WorkBuddy resolves ambiguous skyfolio client to workbuddy-cn")
        AIClientDirectory.shared.resetLiveClientsForTesting()
        AIClientDirectory.shared.noteConnectedClient("skyfolio")
        check(!AIClientDirectory.shared.isConnected(.otherMCP), "ambiguous skyfolio client does not pollute Other AI")
        check(AIClientDirectory.shared.liveOtherNames.isEmpty, "ambiguous skyfolio client leaves liveOtherNames empty")

        // 先收到 Codex 请求，再收到无法归属的 "skyfolio" 请求时，AISession 必须切回中性 "AI"，绝不沿用 Codex 及其模型。
        AISession.shared.noteCall(client: "codex-cli")
        AISession.shared.model = "gpt-5"
        _ = await call(.listWorkspace, [:], client: "skyfolio")
        checkEqual(AISession.shared.clientName, "AI", "unattributed skyfolio call resets AISession clientName to AI")
        checkEqual(AISession.shared.model, nil, "unattributed skyfolio call does not inherit prior client's model")

        // Copy Setup Prompt 即使客户端有近期活跃调用也始终返回设置步骤；Copy Verification Prompt 才返回精简校验指令。
        AIClientDirectory.shared.noteConnectedClient("workbuddy-cn")
        let setupCopy = AIClientDirectory.shared.copySetupPrompt(for: .workBuddyChina)
        check(setupCopy.contains("skyfolio-mcp") && setupCopy.contains("mcp.json"),
              "copySetupPrompt always copies full setup steps even when client has live activity")
        let verifyCopy = AIClientDirectory.shared.copyVerificationPrompt(for: .workBuddyChina)
        check(verifyCopy.contains("get_status") && !verifyCopy.contains("mcp.json"),
              "copyVerificationPrompt copies concise verification prompt")
        AIClientDirectory.shared.resetLiveClientsForTesting()
    } catch {
        fail("unexpected workspace check error: \(error)")
    }
}
