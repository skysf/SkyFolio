import SkySheetCore

/// 每个会话只留最近检查的几种范围，给 MCP 翻页复用。预检命中或未命中都不会写重算缓存。
@MainActor
final class AIFormulaIssueCache {
    private struct Entry {
        let workbookVersion: Int
        let sheet: Int?
        let task: Task<[FormulaIssue], Never>
    }

    private var entries: [Entry] = []
    private static let scopeLimit = 3
    private(set) var buildCount = 0

    func issues(in workbook: Workbook, version: Int, sheet: Int?, recalcCache: RecalcCache) async -> [FormulaIssue] {
        if let index = entries.firstIndex(where: { $0.workbookVersion == version && $0.sheet == sheet }) {
            let entry = entries.remove(at: index)
            entries.append(entry)
            return await entry.task.value
        }

        // 保存任务也让同一范围的并发请求共用这一次扫描。
        let task = Task.detached(priority: .userInitiated) {
            workbook.formulaIssues(sheet: sheet, cache: recalcCache)
        }
        buildCount += 1
        if entries.count == Self.scopeLimit { entries.removeFirst() }
        entries.append(Entry(workbookVersion: version, sheet: sheet, task: task))
        return await task.value
    }

    func invalidate() {
        for entry in entries { entry.task.cancel() }
        entries.removeAll()
    }
}
