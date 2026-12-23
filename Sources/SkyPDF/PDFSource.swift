import Foundation
import PDFKit

public enum PDFSourceError: Error, LocalizedError, Equatable {
    case unreadable, passwordProtected, empty

    public var errorDescription: String? {
        switch self {
        case .unreadable: String(localized: "SkyFolio couldn’t read this PDF.")
        case .passwordProtected: String(localized: "This PDF is password-protected. Remove the password in another app, then open it again.")
        case .empty: String(localized: "This PDF has no pages.")
        }
    }
}

/// 打开 PDF 的唯一入口：界面、导出和给 AI 读文字都从这里拿 PDFDocument，能不能打开只有一个答案。
public enum PDFSource {
    public static let byteLimit = 256 * 1024 * 1024

    public static func open(_ bytes: Data) throws -> PDFDocument {
        guard let document = PDFDocument(data: bytes) else { throw PDFSourceError.unreadable }
        guard !document.isLocked else { throw PDFSourceError.passwordProtected }
        guard document.pageCount > 0 else { throw PDFSourceError.empty }
        return document
    }
}
