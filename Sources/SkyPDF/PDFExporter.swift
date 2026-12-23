import Foundation

/// 导出时保不住的东西，导出前告诉用户。
public enum PDFExportLoss: String, CaseIterable, Sendable {
    /// 数字签名：内容一变就失效。
    case signature
    /// 夹带在 PDF 里的附件文件：PDFKit 写新文件时不带。
    case attachments
    /// 有标注落在原 PDF 里已经没有的页上，画不上去。
    case missingPages
}

public enum PDFExportError: Error, LocalizedError, Equatable {
    case noPages, renderFailed(page: Int), verificationFailed, writeFailed, wouldReplaceSource

    public var errorDescription: String? {
        switch self {
        case .noPages: String(localized: "There are no pages to export.")
        case .renderFailed(let page): String(localized: "SkyFolio couldn’t export page \(page).")
        case .verificationFailed: String(localized: "The exported PDF didn’t match the original, so nothing was saved.")
        case .writeFailed: String(localized: "SkyFolio couldn’t save the exported PDF.")
        case .wouldReplaceSource: String(localized: "Choose a different name. SkyFolio doesn’t replace the original PDF.")
        }
    }
}

/// 把标注画进一份新 PDF。没加标注的页由 PDFKit 照搬；加了标注的页重画页面内容，再把链接、表单、旋转和目录指向搬过去
/// （做法和实测见 docs/plans/2026-12-23-pdf.md 第三节）。放在后台调；外面的 Task 取消时抛 CancellationError。
public enum PDFExporter {
    /// pages 是从 0 开始的页码，nil 表示全部；导出的页总是按原来的先后排。返回的是读回来核对过的 PDF 字节。
    /// 指到没导出的页的链接和目录项会去掉，不留点了没反应、或者跳错页的。
    public static func export(_ source: Data, markups: [PDFMarkup], pages: [Int]? = nil) throws -> Data {
        try Task.checkCancellation()
        let job = try PDFExportJob(PDFSource.open(source), markups: markups, pages: pages)
        return job.changesAnything ? try job.run() : source
    }

    public static func losses(exporting source: Data, markups: [PDFMarkup], pages: [Int]? = nil) throws -> [PDFExportLoss] {
        try Task.checkCancellation()
        let document = try PDFSource.open(source), job = try PDFExportJob(document, markups: markups, pages: pages)
        return (job.changesAnything ? PDFExportLosses.find(in: document) : []) + (job.hasMissingPages ? [.missingPages] : [])
    }

    /// 写到 target 会不会盖掉原 PDF。保存面板先问它，`write` 再用同一段判断兜底。
    public static func isSource(_ target: URL, source: URL) -> Bool { PDFFileIdentity.isSame(target, source) }

    /// 写导出的文件，目标就是原 PDF 时拒绝。
    public static func write(_ pdf: Data, to destination: URL, source: URL) throws {
        guard !isSource(destination, source: source) else { throw PDFExportError.wouldReplaceSource }
        do { try pdf.write(to: destination, options: .atomic) } catch { throw PDFExportError.writeFailed }
    }
}
