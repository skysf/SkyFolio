import Foundation
import PDFKit

/// 导出时保不住的东西，导出前告诉用户。
public enum PDFExportLoss: String, CaseIterable, Sendable {
    /// 数字签名：内容一变就失效。
    case signature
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

/// 把标注画进一份新 PDF。没加标注的页原样保留；加了标注的页重画页面内容，再把链接、表单、旋转和目录指向搬过去
/// （做法和实测见 docs/plans/2026-12-23-pdf.md 第三节）。
public enum PDFExporter {
    /// pages 是从 0 开始的页码，nil 表示全部。返回的是读回来核对过的 PDF 字节。
    public static func export(_ source: Data, markups: [PDFMarkup], pages: [Int]? = nil) throws -> Data {
        throw PDFExportError.writeFailed // 契约占位：核心那一路实现。
    }

    public static func losses(exporting source: Data, markups: [PDFMarkup], pages: [Int]? = nil) throws -> [PDFExportLoss] {
        [] // 契约占位：核心那一路实现。
    }
}
