import Foundation
import SkyDocs

/// 能在网页上直接改的一份文件：Word、PPT。
///
/// 值类型，里面是不可变的树：改出来是新的一份，旧的照样完整，撤销、版本历史、后台保存都直接拿着旧的那份用。
/// 编辑会话、工具栏、各端的窗口和保存、AI 的工具都只认这里写的，不分是哪一种文件。
public protocol EditableFile: Sendable {
    associatedtype Page: EditablePage where Page.File == Self

    init(_ data: Data) throws
    static var byteLimit: Int { get }
    /// 打开时用：连内容一起给。存盘核对用哪一套读取器，这里就先用它读一遍，存不回去的当场就打不开，不会改完了才发现。
    static func opened(_ data: Data) throws -> (file: Self, model: DocumentModel)
    /// 核对过的字节（设计第十节第 3 条）。
    func encoded() throws -> Data
    /// AI 读到的内容。`names` 让同一段话前后几次的编号不变。
    func model(names: BlockNames?) throws -> DocumentModel
    /// 能看不能改的原因。
    var lockMessage: String? { get }
    /// 改的时候要一直提醒用户的事。
    var notice: String? { get }
    /// 刚新建的，还没有内容。
    var isBlank: Bool { get }
    /// 某个部件里引用的图片的字节。
    func image(_ relationship: String, in part: String) -> Data?

    // MARK: 找

    func text(of paragraph: Int) -> String?
    /// 从最外面到这个元素，一层层的编号；没有它就是空的。
    func trail(to element: Int) -> [Int]
    /// 一块里的每一段（表格就是每一格里的）。
    func wholeParagraphs(in block: Int) -> [RichSelection]
    func format(at selection: RichSelection, pending: [RichChange]) -> RichFormat?
    /// 这一段在一张表里的话：每一格的第一段，和它在第几格。
    func cells(around paragraph: Int) -> (first: [Int], index: Int)?

    // MARK: 改字

    mutating func replaceText(in selection: RichSelection, with text: String, changes: [RichChange]) throws -> RichPoint
    mutating func delete(_ selection: RichSelection) throws -> RichPoint
    mutating func deleteBackward(at paragraph: Int) throws -> RichPoint
    mutating func deleteForward(at paragraph: Int) throws -> RichPoint
    mutating func insertBreak(in selection: RichSelection) throws -> RichPoint
    mutating func insert(_ blocks: [RichBlock], in selection: RichSelection) throws -> RichPoint
    mutating func insert(lines text: String, in selection: RichSelection) throws -> RichPoint
    mutating func insertImage(_ data: Data, description: String, in selection: RichSelection) throws -> RichPoint

    // MARK: 改格式

    mutating func format(_ selection: RichSelection, _ change: RichChange) throws
    mutating func align(_ selection: RichSelection, _ alignment: String) throws
    mutating func setList(_ kind: RichList?, in selection: RichSelection) throws
    mutating func indent(_ selection: RichSelection, by steps: Int) throws
    mutating func setLink(_ link: String?, in selection: RichSelection) throws
    /// 按名字换段落样式。没有样式这回事的（PPT）说做不了。
    mutating func setStyle(_ selection: RichSelection, named name: String) throws

    // MARK: 整块

    mutating func insertBlocks(_ blocks: [RichBlock], after anchor: Int?) throws -> [Int]
    mutating func replaceParagraph(_ paragraph: Int, with blocks: [RichBlock]) throws -> [Int]
    mutating func deleteBlocks(_ blocks: [Int]) throws
    /// 读给 AI 的一块其实不止这一段（修订删掉了中间的段落标记），整块动不得。
    func joinsNext(_ paragraph: Int) -> Bool

    // MARK: 表格

    mutating func changeTable(at paragraph: Int, _ change: RichTableChange) throws -> RichPoint?
    /// 第几行的元素编号。按读到的样子数，动手之前先换好，前面删了一行也不会改错。
    func rowElement(in table: Int, row: Int) -> Int?
    /// 第几行第几列那一格里的段落。落在合并格子的中间就是 nil。
    func cellParagraphs(in table: Int, row: Int, column: Int) -> [Int]?
    mutating func setCell(_ paragraphs: [Int], to text: String) throws -> [Int]
    mutating func insertRow(beside row: Int, above: Bool, cells: [String]) throws -> Int
    mutating func deleteRow(_ row: Int) throws

    // MARK: 页面上特有的

    /// 页面发来的、只有这一种文件才有的事（PPT 里拖形状）。返回 nil 是不认识。
    mutating func act(_ message: [String: Any]) throws -> EditOutcome?
}

extension EditableFile {
    public static func opened(_ data: Data) throws -> (file: Self, model: DocumentModel) {
        let file = try Self(data)
        return (file, try file.model(names: nil))
    }

    public var notice: String? { nil }
    public func joinsNext(_ paragraph: Int) -> Bool { false }
    public mutating func setStyle(_ selection: RichSelection, named name: String) throws { throw EditError.unsupportedPlace }
    public mutating func act(_ message: [String: Any]) throws -> EditOutcome? { nil }

    public func isInTable(_ paragraph: Int) -> Bool { cells(around: paragraph) != nil }

    /// 整段文字。
    public func whole(_ paragraph: Int) -> RichSelection {
        RichSelection(start: RichPoint(paragraph: paragraph, offset: 0), end: RichPoint(paragraph: paragraph, offset: text(of: paragraph)?.utf16.count ?? 0))
    }

    /// 一段原文在这一块里出现在哪几处。不跨段。
    public func matches(of text: String, in block: Int) -> [RichSelection] {
        guard !text.isEmpty else { return [] }
        return wholeParagraphs(in: block).flatMap { whole -> [RichSelection] in
            let paragraph = whole.start.paragraph, content = (self.text(of: paragraph) ?? "") as NSString
            var result: [RichSelection] = []
            var from = 0
            while from < content.length {
                let found = content.range(of: text, options: .literal, range: NSRange(location: from, length: content.length - from))
                guard found.location != NSNotFound else { break }
                result.append(RichSelection(start: RichPoint(paragraph: paragraph, offset: found.location), end: RichPoint(paragraph: paragraph, offset: NSMaxRange(found))))
                from = found.location + 1
            }
            return result
        }
    }
}

/// 一次改动叫什么（撤销菜单上的字），做完以后光标放哪、选中哪个形状。
public struct EditOutcome {
    public var title: String
    public var selection: RichSelection?
    public var object: Int?

    public init(_ title: String, selection: RichSelection? = nil, object: Int? = nil) {
        self.title = title
        self.selection = selection
        self.object = object
    }
}

/// 一份文件画成的网页。`data-c` 是一层，`data-k` 是一段或一张表，`data-x` 是别的能点中的（形状、一页），`data-r` 是一段格式一样的字，
/// `data-a` 是整体算一个字的，都写着元素编号，网页和文档靠它们对上。
public protocol EditablePage: Sendable {
    associatedtype File

    init(_ file: File)
    func html() -> String
    /// 从 `old` 那一版到现在，页面上要换掉哪几块。
    func update(from old: Self) -> PageUpdate
    /// 把这一段（在表格里就是整张表）重画一遍；找不到它就整页重画。
    func redraw(_ paragraph: Int) -> PageUpdate
    /// 系统在里面写过字的段落，换成标准画法的 HTML。画不成单独一段的（表格里的）是 nil。
    func tidied(_ paragraph: Int) -> String?
    /// 一段画出来时每个 `data-r` 里有几个字。界面自己先把字打上去了，拿它对一下，对不上（字落进了不该进的那段格式里）才重画。
    func spanLengths(of paragraph: Int) -> [Int]
    /// 段落前面的编号或符号。
    func marker(of paragraph: Int) -> String?
    /// 这个元素画在页面上的哪一块里。
    func shownBlock(of element: Int) -> Int?
}

public enum EditError: Error, Equatable, LocalizedError {
    /// 整份都不能改，原因写在里面。
    case locked(String)
    /// 那一段已经不在了（界面和文档没对上）。
    case missingParagraph
    /// 这里做不了：内容控件锁着、表格结构不规则……
    case unsupportedPlace
    case unsupportedImage
    /// 一次贴太多。
    case tooMuch
    /// 要写字的那一格被合并的格子盖着（第几列，从 0 数）。
    case mergedCell(Int)
    /// PPT 至少要有一页。
    case lastSlide
    case verificationFailed

    public var errorDescription: String? {
        switch self {
        case .locked(let reason): reason
        case .missingParagraph: String(localized: "That part of the file has changed. Try again.")
        case .unsupportedPlace: String(localized: "SkyFolio can’t change this part of the file. Nothing was changed.")
        case .unsupportedImage: String(localized: "Use a PNG, JPEG, GIF, BMP or TIFF picture.")
        case .tooMuch: String(localized: "That’s too much to paste at once. Nothing was changed. Paste it in smaller parts, or open the file it came from.")
        case .mergedCell(let column): String(localized: "Column \(column + 1) of that row is inside a merged cell. Leave it empty.")
        case .lastSlide: String(localized: "A presentation needs at least one slide.")
        case .verificationFailed: String(localized: "The saved file didn’t match your edits, so the original was left as it was.")
        }
    }
}
