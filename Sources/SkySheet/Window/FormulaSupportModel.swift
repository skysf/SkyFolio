import AppKit
import Observation
import SkySheetCore

@MainActor
@Observable
final class FormulaSupportModel {
    struct Report {
        let version: Int
        let issues: [FormulaIssue]
    }

    // 面板可以比工作簿窗口活得久，不能把已经关闭的文档或原会话留在内存里。
    @ObservationIgnored private weak var document: WorkbookDocument?
    @ObservationIgnored private weak var originalSession: SheetSession?
    private let wasHosted: Bool
    private var closed = false

    private var lastScanVersion: Int?
    private var result: Report?
    private(set) var isChecking = false
    @ObservationIgnored private var scan: Task<[FormulaIssue], Never>?
    @ObservationIgnored private var scanID = 0

    init(document: WorkbookDocument?) {
        self.document = document
        originalSession = document?.session
        wasHosted = document.map { WorkspaceWindowController.shared.contains($0) } ?? false
        document?.formulaSupportModel = self
    }

    var session: SheetSession? {
        guard !closed, let document, let originalSession, document.session === originalSession,
              NSDocumentController.shared.documents.contains(where: { $0 === document }),
              !wasHosted || WorkspaceWindowController.shared.contains(document) else { return nil }
        return originalSession
    }

    func workbookDidClose() {
        closed = true
        cancelScan()
        result = nil
    }

    var report: Report? {
        guard let result, session?.workbookVersion == result.version else { return nil }
        return result
    }

    var needsRefresh: Bool {
        guard let lastScanVersion, let session else { return false }
        return session.workbookVersion != lastScanVersion
    }

    func refresh(using inspect: @escaping @Sendable (Workbook, RecalcCache) async -> [FormulaIssue] = {
        $0.formulaIssues(cache: $1)
    }) async {
        cancelScan()
        guard let snapshot = snapshot() else { return }
        lastScanVersion = snapshot.version
        result = nil
        isChecking = true
        let id = scanID
        let task = Task.detached(priority: .userInitiated) {
            await inspect(snapshot.workbook, snapshot.cache)
        }
        scan = task
        let issues = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        // 较早的任务即使晚返回，也不能清掉新任务的进度或把旧结果放回面板。
        guard scanID == id else { return }
        scan = nil
        isChecking = false
        guard !task.isCancelled, session?.workbookVersion == snapshot.version else { return }
        result = Report(version: snapshot.version, issues: issues)
    }

    func cancelScan() {
        guard let scan else { return }
        scan.cancel()
        self.scan = nil
        scanID += 1
        isChecking = false
    }

    private func snapshot() -> (workbook: Workbook, version: Int, cache: RecalcCache)? {
        guard let session else { return nil }
        return (session.workbook, session.workbookVersion, session.recalcCache)
    }

    func selectIssue(_ issue: FormulaIssue, version: Int) -> Bool {
        guard let session, result?.version == version, session.workbookVersion == version, session.editing == nil,
              let index = session.workbook.sheets.firstIndex(where: { $0.id == issue.sheetID }) else { return false }
        let sheet = session.workbook.sheets[index]
        guard sheet.visibility == .visible, issue.matchesFormula(in: sheet) else { return false }
        session.showSheet(index)
        session.select(issue.address)
        return true
    }

    // 等面板结束后再走文档的显示入口，分屏里焦点才会回到实际跳转的窗格。
    func revealWorkbook() {
        guard session != nil else { return }
        document?.showWindows()
    }
}
