import Foundation
import SkySheetCore
import SkySheetFiles
import SkySheetMCPKit

// MARK: - 一次工具调用怎么走（照 SrtFlow 的 AIToolRouter）
//
// 管什么：从通道上收到的调用 → 记客户端名 → 排队 → 交给对应的工具 → 结果。
// switch 对 `MCPToolName` 是穷举的：清单里加了工具、这里没接，编译不过（设计 9.1 节第 1 条）。
// 不管什么：收发（AIBridgeServer）、工具本身（AI*Tools）、这一轮（AISession）。
//
// **排队**：调用按到达的顺序一个接一个做。Claude 会在一条消息里并排发几个调用（比如先 add_sheet 再 write_cells），
// 不排队的话 open_file 这种要等一会儿的调用会被后面的抢先。get_status 只看不改，不排队。
// 等 PDF 文字的调用轮到自己时先认定文档、做完别的事，再让出队伍去等（AIToolCall.leaveQueue）：PDF 的文字没有工具能改，
// 晚一点读结果一样；不让的话，一份要读几分钟的 PDF 会把后面的表格、Markdown 工具都堵到超时。

@MainActor
final class AIToolRouter {
    static let shared = AIToolRouter()

    private var tail: Task<Void, Never>?

    private init() {}

    func handle(_ request: MCPBridge.Request, arrivedAt: ContinuousClock.Instant = ContinuousClock.now) async -> JSONValue {
        let requestClient = AIClientDirectory.shared.resolvedClientName(request.client)
        guard request.bridge == MCPBridge.version else {
            // 重启的是对面那个客户端（Claude Code、Claude 桌面版或 WorkBuddy），它才会换上新的小程序。
            let app = requestClient.map(AIAuthorship.brand(ofClient:)) ?? "their AI app"
            return MCPBridge.textResult(
                "This SkyFolio and its AI helper come from different versions. Ask the user to restart \(app).",
                isError: true)
        }
        guard let tool = MCPToolName(rawValue: request.tool) else {
            return MCPBridge.textResult("This SkyFolio does not have the tool \(request.tool). Ask the user to update SkyFolio.",
                                        isError: true)
        }
        AIClientDirectory.shared.noteConnectedClient(requestClient)
        let arguments = AIToolArguments(request.arguments)
        let call = AIToolCall(arrivedAt: arrivedAt)
        guard tool != .getStatus else {
            // 仅续期 30 秒整轮撤销计时，不改写当前排队写入请求的客户端署名。
            AISession.shared.touchActivity()
            return await execute(tool, arguments, client: requestClient, call)
        }
        let previous = tail
        let work = Task { @MainActor () -> JSONValue in
            await previous?.value
            defer { call.leaveQueue() }
            // 在排队的请求实际开始执行前才更新共享会话客户端名，避免等待期间其他客户端的 get_status 串改署名；
            // 无法归属到具体客户端（例如未配置的 "skyfolio" 或缺省 client）时明确切回中性 "AI"，绝不沿用上一位客户端及其模型。
            AISession.shared.noteCall(client: requestClient ?? "AI")
            return await self.execute(tool, arguments, client: requestClient, call)
        }
        tail = Task { await call.waitForTurnToEnd() }
        return await work.value
    }

    private func execute(_ tool: MCPToolName, _ arguments: AIToolArguments, client: String?, _ call: AIToolCall) async -> JSONValue {
        do {
            return try await run(tool, arguments, client: client, call).json
        } catch let error as AIToolError {
            return MCPBridge.textResult(error.message, isError: true)
        } catch let error as XLSXWriteError {
            return MCPBridge.textResult(error.errorDescription.map { $0 + (error.failureReason.map { " \($0)" } ?? "") }
                                        ?? "\(error)", isError: true)
        } catch {
            return MCPBridge.textResult("SkyFolio could not do that: \(error.localizedDescription)", isError: true)
        }
    }

    private func run(_ tool: MCPToolName, _ arguments: AIToolArguments, client: String?, _ call: AIToolCall) async throws -> AIToolResult {
        switch tool {
        case .getStatus: return await AIWorkbookTools.status()
        case .openFile: return try await AIWorkbookTools.openFile(arguments)
        case .describeSheet: return try AIReadTools.describe(arguments)
        case .readRange: return try AIReadTools.read(arguments)
        case .query: return try AIReadTools.query(arguments)
        case .listFunctions: return AIFormulaTools.list()
        case .checkFormulas: return try await AIFormulaTools.check(arguments)
        case .evaluate: return try AIReadTools.evaluate(arguments)
        case .exportSheet: return try AIReadTools.export(arguments)
        case .describeDocument: return try await AIDocumentTools.describe(arguments, call)
        case .readDocument: return try await AIDocumentTools.read(arguments, call)
        case .findInDocument: return try await AIDocumentTools.find(arguments, call)
        case .editDocument:
            if let office = try AIDocumentTools.resolve(arguments) as? OfficeDocument {
                guard let content = office.content else { throw AIToolError("This document is still opening.") }
                return try content.edit(arguments)
            }
            return try AIMarkdownTools.edit(arguments)
        case .listWorkspace: return try await AIWorkspaceTools.list(arguments)
        case .createFile: return try await AIWorkspaceTools.createFile(arguments, client: client)
        case .manageWorkspace: return try await AIWorkspaceTools.manage(arguments, client: client, arrivedAt: call.arrivedAt)
        case .show:
            let workbook = ["workbook", "sheet", "range"].contains(where: arguments.has)
            let document = ["document", "block"].contains(where: arguments.has)
            guard !workbook || !document else { throw AIToolError("Show a sheet or a document in one call.") }
            if document || (!workbook && !AIDocumentTools.open.isEmpty) { return try await AIDocumentTools.show(arguments, call) }
            return try AIWorkbookTools.show(arguments)
        case .saveCopy: return try AIWorkbookTools.saveCopy(arguments)
        case .addSheet: return try AIWriteTools.addSheet(arguments)
        case .writeCells: return try AIWriteTools.writeCells(arguments)
        case .formatCells: return try AIWriteTools.formatCells(arguments)
        case .editRowsColumns: return try AIRowColumnTools.edit(arguments)
        case .editSheet: return try AIWriteTools.editSheet(arguments)
        case .undo:
            if arguments.has("document") || (!arguments.has("workbook") && AIWorkbooks.open.isEmpty && !AIDocumentTools.open.isEmpty) {
                guard !arguments.has("workbook") else { throw AIToolError("Undo a workbook or a document in one call.") }
                if let content = (try AIDocumentTools.resolve(arguments) as? OfficeDocument)?.content { return try content.undo(arguments) }
                return try AIMarkdownTools.undo(arguments)
            }
            return try AIWriteTools.undo(arguments)
        }
    }
}
