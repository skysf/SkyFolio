import Foundation
import SkyOPC

/// 文档里的一个位置：哪一段、这一段里第几个字（UTF-16，图片、脚注号这类各算一个字）。Word 和 PPT 共用。
public struct RichPoint: Hashable, Sendable {
    public var paragraph: Int
    public var offset: Int

    public init(paragraph: Int, offset: Int) {
        self.paragraph = paragraph
        self.offset = offset
    }
}

/// 选中的一段，`start` 在前。没选东西时两头一样，就是光标。
public struct RichSelection: Equatable, Sendable {
    public var start: RichPoint
    public var end: RichPoint

    public init(start: RichPoint, end: RichPoint) {
        self.start = start
        self.end = end
    }

    public init(at point: RichPoint) { self.init(start: point, end: point) }

    public var isCollapsed: Bool { start == end }
}

/// 对字做的一种格式改动。
public enum RichChange: Equatable, Sendable {
    case bold(Bool), italic(Bool), underline(Bool), strike(Bool), superscript(Bool), subscripted(Bool)
    /// 六位十六进制；nil 是自动。
    case color(String?)
    /// 突出显示的颜色名（yellow……，Word 只有固定的十几种）；nil 是去掉。
    case highlight(String?)
    case size(Double)
    case font(String)
    /// 清除格式，回到样式定的样子。
    case plain
}

public enum RichList: Equatable, Sendable { case bullet, numbered }

public enum RichTableChange: Equatable, Sendable {
    case addRow(above: Bool), addColumn(before: Bool), deleteRow, deleteColumn, deleteTable
}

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

/// 工具栏要显示的：选中的字、光标所在的段落现在是什么样。
public struct RichFormat: Equatable, Sendable {
    public var bold = false, italic = false, underline = false, strike = false
    /// 段落样式的编号和名字（Word）。
    public var style = ""
    public var styleName = ""
    public var heading: Int?
    /// left、center、right、both（两端对齐）。
    public var align = "left"
    public var list: RichList?
    public var size: Double?
    public var font: String?
    public var color: String?
    public var link: String?
    public var isInTable = false
    public var hasSelection = false

    public init() {}
}

public enum RichText {
    /// Word 的突出显示颜色名 → 网页的颜色。PPT 里能用任意颜色，界面上也只给这几种。
    public static let highlights: [String: String] = [
        "yellow": "#ffff00", "green": "#00ff00", "cyan": "#00ffff", "magenta": "#ff00ff", "blue": "#0000ff", "red": "#ff0000",
        "darkBlue": "#000080", "darkCyan": "#008080", "darkGreen": "#008000", "darkMagenta": "#800080", "darkRed": "#800000",
        "darkYellow": "#808000", "darkGray": "#808080", "lightGray": "#c0c0c0", "black": "#000000", "white": "#ffffff",
    ]

    /// 文件里不能有的字符去掉，各种换行统一成 \n。
    public static func cleaned(_ string: String) -> String {
        var result = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in string.unicodeScalars {
            defer { previous = scalar }
            switch scalar {
            case "\n" where previous == "\r": continue
            case "\r", "\u{2028}", "\u{2029}", "\u{B}", "\u{C}", "\u{85}": result.append("\n")
            case "\u{FFFC}", "\u{FEFF}": continue
            default: if MarkupEscaping.allows(scalar) { result.append(scalar) }
            }
        }
        return String(result)
    }

    /// 只收网页和邮件的链接。
    public static func isWebLink(_ link: String) -> Bool {
        guard let parts = URLComponents(string: link), let scheme = parts.scheme?.lowercased() else { return false }
        return scheme == "mailto" ? !parts.path.isEmpty : ["http", "https"].contains(scheme) && parts.host?.isEmpty == false
    }
}
