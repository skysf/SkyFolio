import Foundation
import Observation
import PDFKit
import SkyPDF

/// 一份打开的 PDF 的编辑状态，三端共用。只管内存里的标注、选中项和撤销；
/// 读写文件、草稿、选图片和导出面板由各端的宿主负责。
@MainActor
@Observable
public final class PDFEditSession {
    public let document: PDFDocument
    public private(set) var markups: [PDFMarkup]
    public var selection: UUID?
    /// 当前页，从 0 开始。新加的内容放在这一页。
    public var page = 0
    @ObservationIgnored public let undoManager: UndoManager?
    /// 每次改动（包括撤销、重做）之后调用，宿主在这里存草稿。拖动过程中不调，松手才算一次改动。
    @ObservationIgnored public var didChange: (([PDFMarkup]) -> Void)?

    public init(bytes: Data, markups: [PDFMarkup] = [], undoManager: UndoManager?) throws {
        document = try PDFSource.open(bytes)
        self.markups = markups
        self.undoManager = undoManager
    }

    // 契约占位：下面由共用界面那一路实现。每个方法是一步撤销。
    public func addText() {}
    public func addImage(_ data: Data) throws {}
    public func update(_ markup: PDFMarkup) {}
    public func deleteSelection() {}
}
