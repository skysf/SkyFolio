import Foundation
import Synchronization

/// 导出时保不住的东西，导出前告诉用户。
public enum PDFExportLoss: String, CaseIterable, Sendable {
    /// 数字签名：内容一变就失效。
    case signature
    /// 夹带在 PDF 里的附件文件：PDFKit 写新文件时不带。
    case attachments
    /// 有标注落在原 PDF 里已经没有的页上，或者整个在页面外面，画不上去。
    case missingPages
    /// 表单没能重新登记好：PDFKit 自己照样能填，别的阅读器可能不当它是表单。
    case forms
    /// 挡在标注上面的注释（图章、方框、文本注释等）会变成页面的一部分，不再是单独的注释。只有加密的、要重画的才会。
    case annotations
    /// 原来的文字，或者加上去的字，导出以后搜不到、复制不对。画面没有变化，用户自己发现不了。
    case text
    /// 导出的页和没选的页共用一张图或一段内容，导出的页只露出其中一部分：看不见的那部分还在文件里。
    case leftOutContent
    /// 自定义的页码、图层、特殊的链接动作，和不许打印、复制的限制。只有重写整份文件时会丢。
    case features
}

public enum PDFExportError: Error, LocalizedError, Equatable {
    case noPages, renderFailed(page: Int), verificationFailed, writeFailed, wouldReplaceSource
    /// 加密的文件，主人不许改动（PDF 的「拆分合并」权限）。不用密码就能打开看，银行账单常是这样。
    case restricted

    public var errorDescription: String? {
        switch self {
        case .noPages: String(localized: "There are no pages to export.")
        case .renderFailed(let page): String(localized: "SkyFolio couldn’t export page \(page).")
        case .verificationFailed: String(localized: "The exported PDF didn’t match the original, so nothing was saved.")
        case .writeFailed: String(localized: "SkyFolio couldn’t save the exported PDF.")
        case .wouldReplaceSource: String(localized: "Choose a different name. SkyFolio doesn’t replace the original PDF.")
        case .restricted: String(localized: "This PDF is protected, and its owner doesn’t allow changes to it. SkyFolio can’t export it.")
        }
    }
}

/// 把标注画进一份新 PDF。导出全部页时在原文件后面追加，原来的内容一个字节都不动；加密的、读不懂的、只导出部分页的，
/// 要先由 PDFKit 重写整份文件（三条路见 PDFExportJob，做法和实测见 docs/plans/2026-12-23-pdf.md 第三节）。
/// 放在后台调；外面的 Task 取消时抛 CancellationError。
public enum PDFExporter {
    /// pages 是从 0 开始的页码，nil 表示全部；导出的页总是按原来的先后排。返回的是读回来核对过的 PDF 字节。
    /// 指到没导出的页的链接和目录项会去掉，不留点了没反应、或者跳错页的。
    public static func export(_ source: Data, markups: [PDFMarkup], pages: [Int]? = nil) throws -> Data {
        try Task.checkCancellation()
        // 导出前问过 losses，那时已经真导过一遍，直接用。
        if let ready = PDFExportCache.take(source, markups: markups, pages: pages) { return ready }
        let job = try PDFExportJob(source, markups: markups, pages: pages)
        return job.changesAnything ? try job.run().data : source
    }

    /// 走哪条路、保不保得住，要真导一遍才知道，所以和 export 一样慢；结果留给紧接着的 export 用，不会算两遍。
    public static func losses(exporting source: Data, markups: [PDFMarkup], pages: [Int]? = nil) throws -> [PDFExportLoss] {
        try Task.checkCancellation()
        let job = try PDFExportJob(source, markups: markups, pages: pages)
        var losses: Set<PDFExportLoss> = job.hasMissingPages ? [.missingPages] : []
        if job.changesAnything {
            let outcome = try job.run()
            PDFExportCache.keep(outcome.data, for: source, markups: markups, pages: pages)
            losses.formUnion(outcome.losses)
        }
        return PDFExportLoss.allCases.filter(losses.contains)
    }

    /// 写到 target 会不会盖掉原 PDF。保存面板先问它，`write` 再用同一段判断兜底。
    /// bytes 是打开时读进来的原文件：原 PDF 打开以后在访达里改了名，地址就对不上了，只有内容认得出来。
    /// 和原 PDF 一模一样的另一份文件也会拦下，宁可多拦一次。
    public static func isSource(_ target: URL, source: URL, bytes: Data? = nil) -> Bool {
        PDFFileIdentity.isSame(target, source) || bytes.map { PDFFileIdentity.holds($0, at: target) } ?? false
    }

    /// 写导出的文件，目标就是原 PDF 时拒绝。要不要替换别的同名文件，由保存面板问用户。
    public static func write(_ pdf: Data, to destination: URL, source: URL, bytes: Data? = nil) throws {
        guard !isSource(destination, source: source, bytes: bytes) else { throw PDFExportError.wouldReplaceSource }
        do { try pdf.write(to: destination, options: .atomic) } catch { throw PDFExportError.writeFailed }
    }
}

/// losses 算好的那一份，只留最近一次，被 export 取走就清掉。原文件、标注、页码有一样不同就不用。
private enum PDFExportCache {
    private struct Entry {
        let source: Data, markups: [PDFMarkup], pages: [Int]?
        let result: Data
    }

    private static let last = Mutex<Entry?>(nil)

    static func keep(_ result: Data, for source: Data, markups: [PDFMarkup], pages: [Int]?) {
        last.withLock { $0 = Entry(source: source, markups: markups, pages: pages, result: result) }
    }

    static func take(_ source: Data, markups: [PDFMarkup], pages: [Int]?) -> Data? {
        let entry = last.withLock { entry in defer { entry = nil }; return entry }
        guard let entry, entry.pages == pages, entry.markups == markups, entry.source == source else { return nil }
        return entry.result
    }
}
