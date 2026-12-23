import Foundation

/// 没导出的标注自动存在本机，关掉再开还在。不写进原 PDF，也不跨设备同步。
public struct PDFDraftStore: Sendable {
    public struct Draft: Sendable {
        public let markups: [PDFMarkup]
        /// 存草稿以后原 PDF 又变了。标注照旧给，由界面提示用户核对位置。
        public let sourceChanged: Bool

        public init(markups: [PDFMarkup], sourceChanged: Bool) {
            self.markups = markups
            self.sourceChanged = sourceChanged
        }
    }

    public let root: URL

    public init(root: URL) { self.root = root }

    /// 没有草稿返回 nil；草稿在但读不懂就抛错，不能当成没有，不然下次保存会盖掉它。
    public func load(for file: URL, source: Data) throws -> Draft? { nil } // 契约占位：核心那一路实现。

    /// 空数组等于删掉草稿。
    public func save(_ markups: [PDFMarkup], for file: URL, source: Data) throws {} // 契约占位：核心那一路实现。

    /// 文件改名或挪走以后，草稿跟着走。
    public func move(from old: URL, to new: URL) throws {} // 契约占位：核心那一路实现。
}
