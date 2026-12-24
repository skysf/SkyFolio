import Foundation

/// 改完以后页面上要换掉哪几块。两份文档共用没动过的元素，比是不是同一个对象就知道哪里变了：
/// 打字、撤销、AI 改稿走的都是这一条路。
public struct PageUpdate: Sendable {
    public struct Patch: Equatable, Sendable {
        /// 哪一层里（`data-c`）。
        public let container: Int
        /// 接在哪一块（`data-k`、`data-x`）后面，nil 是最前面。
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
    /// 改得牵一发动全身（脚注重新编号、换了一份文件）：整页重画。
    public var redrawsAll = false

    public init() {}

    public static var everything: PageUpdate {
        var update = PageUpdate()
        update.redrawsAll = true
        return update
    }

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
        // 坏文件里什么数都有：转成整数之前先夹住，不然直接崩。
        let rounded = value.isFinite ? (min(1_000_000, max(-1_000_000, value)) * 100).rounded() / 100 : 0
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }

    /// 文档里的图片：部件名换成十六进制，不用管里面有什么字符。
    public static func imageSource(_ relationship: String, part: String) -> String {
        "skyfolio-part://part/\(Data(part.utf8).map { String(format: "%02x", $0) }.joined())/\(escaped(relationship))"
    }
}
