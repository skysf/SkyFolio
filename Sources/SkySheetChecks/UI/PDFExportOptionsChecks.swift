import AppKit
import SkyPDF
@testable import SkyPDFEditor

/// 导出选项：会丢什么没查出来，就不能当成什么都不会丢。
@MainActor
func pdfExportOptionsChecks() async {
    Checks.currentGroup = "pdf: exporting waits until the losses are known"
    do {
        let session = try PDFEditSession(bytes: try PDFSamples.plain(pages: 3), undoManager: nil)
        var exports: [[Int]?] = []

        // 真的查不了：内容不是 PDF。
        var stage = PDFStage(session, options: PDFExportOptionsView(source: Data("not a PDF".utf8), markups: [], pageCount: 3, cancel: {}, export: { exports.append($0) }))
        await stage.settle(1000)
        check(!stage.isEnabled("pdf-export-confirm"), "nothing can be exported while the losses are unknown")
        await stage.press(button: "pdf-export-confirm")
        checkEqual(exports.count, 0, "clicking Export does nothing")
        check(stage.shows("pdf-export-error"), "the reason is shown")

        // 第一次查不出来，再试就好了；会丢的东西要先让用户看到，才能导出。
        let answers = Answers()
        stage = PDFStage(session, options: PDFExportOptionsView(pageCount: 3, findLosses: { try answers.next($0) }, cancel: {}, export: { exports.append($0) }))
        await stage.wait { stage.shows("pdf-export-error") }
        check(stage.words(of: "pdf-export-error").contains("The disk went away."), "with what went wrong: \(stage.words(of: "pdf-export-error"))")
        check(!stage.isEnabled("pdf-export-confirm") && stage.isEnabled("pdf-export-retry"), "Export stays off and Try Again is on")
        await stage.press(button: "pdf-export-retry")
        await stage.wait { answers.asked == 2 && stage.shows("pdf-export-error") }
        await stage.settle()
        check(!stage.isEnabled("pdf-export-confirm"), "failing again keeps Export off")
        await stage.press(button: "pdf-export-confirm")
        checkEqual(exports.count, 0)
        await stage.press(button: "pdf-export-retry")
        check(await stage.wait { stage.isEnabled("pdf-export-confirm") }, "Export is on once the losses are known")
        check(!stage.shows("pdf-export-error") && !stage.shows("pdf-export-retry"), "the error is gone")
        check(stage.shows("pdf-export-loss-\(PDFExportLoss.signature.rawValue)"), "and the user sees what will be lost")
        checkEqual(answers.asked, 3, "asked once per try")
        await stage.press(button: "pdf-export-confirm")
        checkEqual(exports.count, 1)
        exports = []

        // 查得了的照常。
        stage = PDFStage(session, options: PDFExportOptionsView(source: try PDFSamples.plain(pages: 3), markups: [], pageCount: 3, cancel: {}, export: { exports.append($0) }))
        await stage.settle(1000)
        check(stage.isEnabled("pdf-export-confirm") && !stage.shows("pdf-export-error"), "a PDF that can be checked can be exported")
        await stage.press(button: "pdf-export-confirm")
        checkEqual(exports.count, 1)
    } catch { fail("unexpected error: \(error)") }
}

/// 头两次查不出来，第三次查出来签名会失效。
private final class Answers: @unchecked Sendable {
    private struct Trouble: LocalizedError { var errorDescription: String? { "The disk went away." } }
    private let lock = NSLock()
    private var count = 0
    var asked: Int { lock.withLock { count } }

    func next(_ pages: [Int]?) throws -> [PDFExportLoss] {
        let turn = lock.withLock { count += 1; return count }
        if turn < 3 { throw Trouble() }
        return [.signature]
    }
}
