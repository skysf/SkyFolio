import Foundation
import SkyPDF

/// 一次导出从头到尾用的同一份内容：查保不住什么、选页码、真的画，都用它。
/// 选到一半原文件变了，就不能接着用：提示、页码说的都是旧的那份。宿主在弹保存面板前、写文件前各问一次
/// `isCurrent(in:)`；不是了就用 `afterChange: true` 重新做一份，让用户再确认。
public struct PDFExportRequest: Identifiable, Sendable {
    public let id = UUID()
    public let source: Data
    public let markups: [PDFMarkup]
    public let pageCount: Int
    /// 上一份作废了，这是重新来的：选项里会说明原文件变了。
    public let afterChange: Bool
    /// 原文件一变，宿主就会换一个会话，所以会话就是「哪个版本」。
    private let session: PDFEditSession

    /// 先把正在输入的字落进标注，再定下来。source 是这个会话打开的那份字节。
    @MainActor
    public init(session: PDFEditSession, source: Data, afterChange: Bool = false) {
        session.finishEditing()
        self.session = session
        self.source = source
        markups = session.markups
        pageCount = session.pageSizes.count
        self.afterChange = afterChange
    }

    @MainActor
    public func isCurrent(in session: PDFEditSession) -> Bool { self.session === session }

    /// 画出来并核对好的 PDF 字节。放在后台调。
    public func export(pages: [Int]?) throws -> Data { try PDFExporter.export(source, markups: markups, pages: pages) }
}
