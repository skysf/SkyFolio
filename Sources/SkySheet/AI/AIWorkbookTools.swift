import AppKit
import SkyDocs
import SkySheetCore
import SkySheetFiles
import SkySheetMCPKit

// MARK: - 工作簿一级的工具：get_status、open_file、show（设计 9.2 节）；save_copy 在 AIWorkbookTools+SaveCopy

@MainActor
enum AIWorkbookTools {
    static func status() async -> AIToolResult {
        let documents = AIWorkbooks.open
        let info = app
        // 版本以 app 为准，说明和文档只讲它。skysheet 是改名前的键，内容一样，只为还在按它取版本的旧客户端留着，别往里加东西。
        var result: [String: JSONValue] = ["app": info, "skysheet": info, "workbooks": []]
        let currentDocument = AIDocumentTools.current
        var readers: [JSONValue] = []
        for document in AIDocumentTools.open {
            readers.append(.object(await AIDocumentTools.summary(document, current: document === currentDocument)))
        }
        result["documents"] = .array(readers)
        let workspace = WorkspaceController.shared.store.snapshot
        result["workspace"] = [
            "access_level": .string(workspace.mcpAccessLevel.rawValue),
            "default_storage": .string(workspace.defaultStorage.rawValue),
            "projects": .number(Double(workspace.projects.count)),
            "recent": .number(Double(workspace.recents.count)),
        ]
        if documents.isEmpty, readers.isEmpty {
            result["next_step"] = "No file is open. Call list_workspace to browse projects and recents, or ask the user which file to use and call open_file."
        }
        if !documents.isEmpty {
            let current = try? AIWorkbooks.context(AIToolArguments([:])).document
            result["workbooks"] = .array(documents.map { summary($0, current: $0 === current) })
        }
        return .ok(.object(result))
    }

    /// 这个 SkySheet 是哪一版、什么时候打的包。模型看不到握手里 serverInfo 的版本：用户问「SkySheet 是什么版本、
    /// 什么时候的」，只能从这里答（2026-10-14 桌面版的聊天答不上来，跑去网上搜）。
    private static var app: JSONValue {
        var info: [String: JSONValue] = ["version": .string(MCPBridge.appVersion(of: .main))]
        if let built = MCPBridge.appBuildDate(of: .main) { info["built"] = .string(built) }
        return .object(info)
    }

    /// 一个工作簿的概况（get_status、open_file 都回它）。
    static func summary(_ document: WorkbookDocument, current: Bool) -> JSONValue {
        guard let session = document.session else { return [:] }
        let workbook = session.workbook
        let sheets: [JSONValue] = workbook.sheets.map { sheet in
            var item: [String: JSONValue] = [
                "name": .string(sheet.name),
                "role": sheet.role.isAI ? "ai" : "original",
                "used_range": usedRange(sheet).map { .string($0.a1) } ?? .null,
            ]
            if let authorship = sheet.role.authorship { item["by"] = .string(byline(authorship.created)) }
            if sheet.visibility != .visible { item["hidden"] = true }
            return .object(item)
        }
        // 整列整行写成 C:E、3:5。
        var selection = session.selection.range.label
        if session.selection.range.start == session.selection.range.end { selection = session.selection.cursor.a1 }
        // 保存状态和底栏读同一个值（WorkbookSaveState），不在这里另外判断。
        let save = session.saveState
        var summary: [String: JSONValue] = [
            "workbook": .string(AIWorkbooks.label(document)),
            "path": document.fileURL.map { .string($0.path) } ?? .null,
            "kind": LoadedWorkbook.isDelimitedText(url: document.fileURL, typeName: document.fileType) ? "csv" : "xlsx",
            "save_state": .string(save.code),
            "unsaved_changes": .bool(save.hasUnsavedChanges),
            "current": .bool(current),
            "sheets": .array(sheets),
            "user_is_on": .string(session.sheet.name),
            "selection": .string(selection),
        ]
        if let reason = save.reason { summary["save_error"] = .string(reason) }
        if let note = save.note { summary["save_note"] = .string(note) }
        return .object(summary)
    }

    /// 有内容的格子（有值或公式）围成的范围；只刷了样式的空格子不算（Sheet.contentRange）。
    static func usedRange(_ sheet: Sheet) -> CellRange? {
        sheet.contentRange
    }

    static func byline(_ mark: AIAuthorship.Mark) -> String {
        switch mark.author {
        case .user: return "the user"
        case .ai(let client, let model): return model.map { "\(client) (\($0))" } ?? client
        }
    }

    // MARK: - open_file

    static func openFile(_ arguments: AIToolArguments) async throws -> AIToolResult {
        let path = try arguments.requiredString("path")
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        // 若路径落在任意已登记项目的登记路径内，先复核项目根目录身份和路径边界，防止目录掉包后打开替代文件。
        // 严格位于所有项目之外、由用户明确提供的外部路径照常放行。
        let workspaceStore = WorkspaceController.shared.store
        if let matchedProject = workspaceStore.registeredProjectCovering(url) {
            do {
                _ = try workspaceStore.verifyProjectRoot(matchedProject)
                guard workspaceStore.isURL(url, inside: matchedProject) else {
                    throw WorkspaceError.outsideProject
                }
            } catch {
                throw AIToolError(error.localizedDescription)
            }
        }
        guard FileManager.default.fileExists(atPath: url.path) else { throw AIToolError("There is no file at \(url.path).") }
        guard DocumentKind(url: url) != nil || url.pathExtension.lowercased() == "txt" else {
            throw AIToolError("SkyFolio opens .xlsx, .csv, .tsv, .md, .markdown, .pdf, Word (.docx, .dotx, .docm) and PowerPoint (.pptx, .potx, .pptm, .ppsx) files.")
        }
        let (opened, _) = try await WorkspaceWindowController.shared.performNonInteractive {
            try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        }
        WorkspaceController.shared.recordOpen(url)
        if let document = opened as? ReadOnlyDocument {
            AIDocumentTools.makeCurrent(document)
            return .ok(.object(await AIDocumentTools.summary(document, current: true, withPosition: false)))
        }
        guard let document = opened as? WorkbookDocument else { throw AIToolError("SkyFolio could not open that file.") }
        AIWorkbooks.makeCurrent(document)
        return .ok(summary(document, current: true))
    }

    // MARK: - show

    /// 切到那张 sheet、选中那块，把窗口摆到最前面但不抢键盘（orderFrontRegardless 不激活 App）。
    static func show(_ arguments: AIToolArguments) throws -> AIToolResult {
        let context = try AIWorkbooks.context(arguments)
        let index = try arguments.string("sheet").map(context.sheetIndex) ?? context.session.sheetIndex
        context.session.showSheet(index)
        if let text = try arguments.string("range") {
            context.session.select(try AIFormat.range(text).range)
        }
        let place = "\(context.workbook.sheets[index].name)!\(context.session.selection.range.label)"
        guard bringForward(context.document) else {
            return .ok(["shown": .null, "message": .string("\(place) is selected, but \(notInView(AIWorkbooks.label(context.document)))")])
        }
        return .ok(["shown": .string(place)])
    }

    /// 把文档带到用户眼前，回答他现在看不看得见。用户正在别的标签里打字时，工作区不切走（focusTab 照样回 true），
    /// 所以要再看一眼标签，不能当成已经给用户看了。表格和文档的 show 都走这里。
    static func bringForward(_ document: NSDocument) -> Bool {
        let workspace = WorkspaceWindowController.shared
        guard workspace.focusTab(for: document) else {
            if WorkspaceWindowController.usesUnifiedWindow { document.windowControllers.first?.window?.orderFrontRegardless() }
            return true
        }
        let id = ObjectIdentifier(document), state = workspace.tabState
        return state.activeTabID == id || state.secondaryTab?.id == id
    }

    static func notInView(_ name: String) -> String {
        "SkyFolio did not switch to \(name) because the user is typing in another file. Tell them to open its tab, or call show again later."
    }
}
