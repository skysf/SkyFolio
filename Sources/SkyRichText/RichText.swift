import Foundation

/// 文档里的一个位置：哪一段、这一段里第几个字（UTF-16，图片、脚注号这类各算一个字）。Word 和 PPT 共用。
public struct TextPoint: Hashable, Sendable {
    public var paragraph: Int
    public var offset: Int

    public init(paragraph: Int, offset: Int) {
        self.paragraph = paragraph
        self.offset = offset
    }
}

/// 选中的一段，`start` 在前。没选东西时两头一样，就是光标。
public struct TextSelection: Equatable, Sendable {
    public var start: TextPoint
    public var end: TextPoint

    public init(start: TextPoint, end: TextPoint) {
        self.start = start
        self.end = end
    }

    public init(at point: TextPoint) { self.init(start: point, end: point) }

    public var isCollapsed: Bool { start == end }
}

/// 对字做的一种格式改动。
public enum TextChange: Equatable, Sendable {
    case bold(Bool), italic(Bool), underline(Bool), strike(Bool), superscript(Bool), subscripted(Bool)
    /// 六位十六进制；nil 是自动。
    case color(String?)
    /// Word 的突出显示只有固定的十几种颜色，用它的名字（yellow……）；nil 是去掉。
    case highlight(String?)
    case size(Double)
    case font(String)
    /// 清除格式，回到样式定的样子。
    case plain
}

public enum ListKind: Equatable, Sendable { case bullet, numbered }

/// 要加进文档的一小段字：AI 写的、粘贴来的。只说是什么，长什么样照着文档里已有的来。
public struct RichRun: Equatable, Sendable {
    public var text: String
    public var bold = false, italic = false, underline = false, strike = false, code = false
    public var link: String?

    public init(_ text: String, bold: Bool = false, italic: Bool = false, underline: Bool = false, strike: Bool = false, code: Bool = false, link: String? = nil) {
        self.text = text
        self.bold = bold
        self.italic = italic
        self.underline = underline
        self.strike = strike
        self.code = code
        self.link = link
    }
}

public enum RichBlock: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case body, quote, heading(Int), bullet(Int), numbered(Int)
    }

    case paragraph(Kind, [RichRun])
    case table([[[RichRun]]], hasHeader: Bool)
    case pageBreak
}

/// 改完以后页面上要换掉哪几块。两份文档共用没动过的元素，比是不是同一个对象就知道哪里变了。
public struct PageUpdate: Sendable {
    public struct Patch: Equatable, Sendable {
        /// 哪一层里（`data-c`）。
        public let container: Int
        /// 接在哪一块后面，nil 是最前面。
        public let after: Int?
        public let remove: [Int]
        public let html: String

        public init(container: Int, after: Int?, remove: [Int], html: String) {
            self.container = container
            self.after = after
            self.remove = remove
            self.html = html
        }
    }

    public var patches: [Patch] = []
    /// 编号变了的段落；空字符串是不再有编号。
    public var markers: [Int: String] = [:]
    /// 改得牵一发动全身：整页重画。
    public var redrawsAll = false

    public init() {}

    public var isEmpty: Bool { patches.isEmpty && markers.isEmpty && !redrawsAll }
}

/// 画网页用的零碎。
public enum PageText {
    public static func escaped(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            // 界面拿 U+FEFF 当看不见的垫脚字，正文里真有的换成意思一样的另一个。
            case "\u{FEFF}": result += "\u{2060}"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// 1.5 → `1.5pt`，整数不带小数。
    public static func points(_ value: Double) -> String { number(value) + "pt" }

    public static func number(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let rounded = (value * 100).rounded() / 100
        return rounded == rounded.rounded() && abs(rounded) < 1e9 ? String(Int(rounded)) : String(rounded)
    }
}
