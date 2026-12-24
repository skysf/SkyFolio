import Foundation
import SkyOPC

/// 一段字到底长什么样：文档默认、段落样式、字符样式、直接格式一层层叠起来以后的结果。
struct WordTextLook: Equatable {
    var bold = false, italic = false, strike = false, caps = false, smallCaps = false, hidden = false
    var underline: String?
    /// 六位十六进制，nil 是自动（黑）。
    var color: String?
    var highlight: String?
    var shade: String?
    /// 磅。
    var size = 10.0
    var latin: String?
    var eastAsian: String?
    /// superscript、subscript。
    var vertical: String?
    var letterSpacing = 0.0
}

/// 一段话的排法。长度都是磅。
struct WordParagraphLook: Equatable {
    var align: String?
    var left = 0.0, right = 0.0
    /// 第一行多缩进多少，负的是悬挂。
    var firstLine = 0.0
    /// 按字数写的首行缩进（中文文档的「首行缩进 2 字符」），有就盖掉 `firstLine`。
    var firstLineCharacters: Double?
    var before = 0.0, after = 0.0
    /// 几倍行距，或者固定 / 至少几磅。
    var lines = 1.0
    var exactLine: Double?
    var atLeastLine: Double?
    var shade: String?
    var borders: [String: WordBorder] = [:]
    var pageBreakBefore = false
    var isRightToLeft = false
    var isContextual = false
    var followsGrid = true
}

struct WordBorder: Equatable {
    let style: String
    /// 磅。
    let width: Double
    let color: String?

    init?(_ element: MarkupElement?) {
        guard let element, let value = element["val"] else { return nil }
        style = value
        width = max(0.5, (element["sz"].flatMap(Double.init) ?? 4) / 8)
        let color = element["color"]
        self.color = color == "auto" ? nil : color
    }

    var isNone: Bool { style == "nil" || style == "none" }
}

/// styles.xml、主题字体和文档默认值。界面画字、工具栏显示状态、「取消加粗」要不要写明关掉，都问它。
final class WordStyleSheet: @unchecked Sendable {
    struct Style {
        let id: String
        let type: String
        let name: String
        let element: MarkupElement
        var basedOn: String? { element.child("basedOn")?["val"] }
    }

    let styles: [String: Style]
    let defaultParagraph: String?
    let defaultTable: String?
    /// 默认制表位。
    let tabStop: Double
    private let defaults: MarkupElement?
    private let fonts: [String: String]
    private let lock = NSLock()
    private var textCache: [String: WordTextLook] = [:]
    private var paragraphCache: [String: WordParagraphLook] = [:]

    init(styles root: MarkupElement?, theme: MarkupElement?, settings: MarkupElement?) {
        var styles: [String: Style] = [:]
        var paragraph: String?, table: String?
        for element in root?.elements ?? [] where element.local == "style" {
            guard let id = element["styleId"] else { continue }
            let type = element["type"] ?? "paragraph"
            styles[id] = Style(id: id, type: type, name: element.child("name")?["val"] ?? id, element: element)
            if element["default"].map(WordElement.onOff) == true {
                if type == "paragraph" { paragraph = id }
                if type == "table" { table = id }
            }
        }
        self.styles = styles
        defaultParagraph = paragraph
        defaultTable = table
        defaults = root?.child("docDefaults")
        tabStop = settings?.child("defaultTabStop")?["val"].flatMap(Double.init).map { $0 / 20 } ?? 36
        fonts = Self.themeFonts(theme, language: settings?.child("themeFontLang")?["eastAsia"])
    }

    convenience init(_ file: WordFile) {
        self.init(styles: file.root(of: "styles"), theme: file.root(of: "theme"), settings: file.settings)
    }

    /// 样式里写的可能是「正文字体」这类名字，真名在主题里；中日韩的字体再按文档的语言挑。
    private static func themeFonts(_ theme: MarkupElement?, language: String?) -> [String: String] {
        guard let scheme = theme?.elements.first(where: { $0.local == "themeElements" })?.child("fontScheme") else { return [:] }
        let script = switch language?.lowercased() ?? "zh-cn" {
        case let tag where tag.hasPrefix("zh-tw") || tag.hasPrefix("zh-hk") || tag.hasPrefix("zh-hant"): "Hant"
        case let tag where tag.hasPrefix("ja"): "Jpan"
        case let tag where tag.hasPrefix("ko"): "Hang"
        default: "Hans"
        }
        var result: [String: String] = [:]
        for (kind, prefix) in [("majorFont", "major"), ("minorFont", "minor")] {
            guard let fonts = scheme.child(kind) else { continue }
            if let latin = fonts.child("latin")?["typeface"], !latin.isEmpty {
                for name in ["HAnsi", "Ascii"] { result[prefix + name] = latin }
            }
            let named = fonts.child("ea")?["typeface"] ?? ""
            let scripted = fonts.elements.first { $0.local == "font" && $0["script"] == script }?["typeface"]
            if let font = named.isEmpty ? scripted : named { result[prefix + "EastAsia"] = font }
        }
        return result
    }

    /// 名字（不分大小写）对应的样式：中文版 Word 里「heading 1」的编号可能就叫「1」。
    func style(named name: String, type: String = "paragraph") -> Style? {
        styles.values.filter { $0.type == type && $0.name.caseInsensitiveCompare(name) == .orderedSame }.min { $0.id < $1.id }
    }

    /// 从自己往上到最底下的样式。绕回来的只走一遍。
    func chain(_ id: String?) -> [Style] {
        var result: [Style] = []
        var next = id
        var seen: Set<String> = []
        while let id = next, seen.insert(id).inserted, seen.count <= 64, let style = styles[id] {
            result.append(style)
            next = style.basedOn
        }
        return result
    }

    // MARK: - 字

    /// 段落样式给字定的样子（`table` 是所在表格的样式另外加的）。
    func base(paragraphStyle: String?, table: [MarkupElement] = []) -> WordTextLook {
        let id = paragraphStyle ?? defaultParagraph ?? ""
        if table.isEmpty, let known = lock.withLock({ textCache[id] }) { return known }
        var look = WordTextLook()
        apply(defaults?.child("rPrDefault")?.child("rPr"), to: &look, togglesFlip: false)
        for properties in table { apply(properties, to: &look, togglesFlip: false) }
        for style in chain(id).reversed() { apply(style.element.child("rPr"), to: &look, togglesFlip: false) }
        if table.isEmpty { lock.withLock { textCache[id] = look } }
        return look
    }

    func look(_ base: WordTextLook, run properties: MarkupElement?) -> WordTextLook {
        guard let properties else { return base }
        var look = base
        // 粗体、斜体在段落样式和字符样式里都写了的，互相抵消（ECMA-376 第 1 部分 17.7.3）；直接写在字上的说了算。
        for style in chain(properties.child("rStyle")?["val"]).reversed() { apply(style.element.child("rPr"), to: &look, togglesFlip: true) }
        apply(properties, to: &look, togglesFlip: false)
        return look
    }

    private func apply(_ properties: MarkupElement?, to look: inout WordTextLook, togglesFlip: Bool) {
        for element in properties?.elements ?? [] as [MarkupElement] where element.namespace == .word {
            let value = element["val"]
            func toggle(_ path: WritableKeyPath<WordTextLook, Bool>) {
                let on = WordElement.onOff(value ?? "1")
                look[keyPath: path] = togglesFlip ? (on ? !look[keyPath: path] : look[keyPath: path]) : on
            }
            switch element.local {
            case "b": toggle(\.bold)
            case "i": toggle(\.italic)
            case "strike", "dstrike": toggle(\.strike)
            case "caps": toggle(\.caps)
            case "smallCaps": toggle(\.smallCaps)
            case "vanish": toggle(\.hidden)
            case "u": look.underline = value == "none" ? nil : value ?? "single"
            case "color": look.color = value == "auto" ? nil : value
            case "highlight": look.highlight = value == "none" ? nil : value
            case "shd": look.shade = element["fill"].flatMap { $0 == "auto" ? nil : $0 }
            case "sz": if let half = value.flatMap(Double.init), half > 0 { look.size = min(1_638, half / 2) }   // Word 的字最大 1638 磅
            case "vertAlign": look.vertical = value == "baseline" ? nil : value
            case "spacing": look.letterSpacing = (value.flatMap(Double.init) ?? 0) / 20
            case "rFonts":
                if let font = element["asciiTheme"].flatMap({ fonts[$0] }) ?? element["ascii"] { look.latin = font }
                if let font = element["eastAsiaTheme"].flatMap({ fonts[$0] }) ?? element["eastAsia"] { look.eastAsian = font }
            default: break
            }
        }
    }

    // MARK: - 段落

    /// `level` 给出一个编号级别的 pPr：列表的缩进写在编号表里，段落自己写了缩进的以自己的为准。
    func look(paragraph properties: MarkupElement?, table: [MarkupElement] = [], level: (MarkupElement) -> MarkupElement?) -> WordParagraphLook {
        let id = properties?.child("pStyle")?["val"] ?? defaultParagraph ?? ""
        var look: WordParagraphLook
        if table.isEmpty, let known = lock.withLock({ paragraphCache[id] }) {
            look = known
        } else {
            look = WordParagraphLook()
            Self.apply(defaults?.child("pPrDefault")?.child("pPr"), to: &look)
            for properties in table { Self.apply(properties, to: &look) }
            for style in chain(id).reversed() {
                let own = style.element.child("pPr")
                if let number = own?.child("numPr") { Self.apply(level(number)?.child("ind").map { MarkupElement("w:pPr", .word, [], [.element($0)]) }, to: &look) }
                Self.apply(own, to: &look)
            }
            if table.isEmpty { lock.withLock { paragraphCache[id] = look } }
        }
        if let number = properties?.child("numPr") {
            Self.apply(level(number)?.child("ind").map { MarkupElement("w:pPr", .word, [], [.element($0)]) }, to: &look)
        }
        Self.apply(properties, to: &look)
        return look
    }

    private static func apply(_ properties: MarkupElement?, to look: inout WordParagraphLook) {
        for element in properties?.elements ?? [] as [MarkupElement] where element.namespace == .word {
            func points(_ name: String) -> Double? { element[name].flatMap(Double.init).map { $0 / 20 } }
            let on = WordElement.onOff(element["val"] ?? "1")
            switch element.local {
            case "jc": look.align = element["val"]
            case "ind":
                if let left = points("start") ?? points("left") { look.left = left }
                if let right = points("end") ?? points("right") { look.right = right }
                if let hanging = points("hanging") {
                    look.firstLine = -hanging
                    look.firstLineCharacters = nil
                } else if let first = points("firstLine") {
                    look.firstLine = first
                    look.firstLineCharacters = nil
                }
                if let characters = element["firstLineChars"].flatMap(Double.init) { look.firstLineCharacters = characters == 0 ? nil : characters / 100 }
            case "spacing":
                if let before = points("before") { look.before = before }
                if let after = points("after") { look.after = after }
                if let line = element["line"].flatMap(Double.init) {
                    (look.exactLine, look.atLeastLine) = (nil, nil)
                    switch element["lineRule"] {
                    case "exact": look.exactLine = line / 20
                    case "atLeast": look.atLeastLine = line / 20
                    default: look.lines = line / 240
                    }
                }
            case "shd": look.shade = element["fill"].flatMap { $0 == "auto" ? nil : $0 }
            case "pBdr": for edge in element.elements { look.borders[edge.local] = WordBorder(edge) }
            case "pageBreakBefore": look.pageBreakBefore = on
            case "bidi": look.isRightToLeft = on
            case "contextualSpacing": look.isContextual = on
            case "snapToGrid": look.followsGrid = on
            default: break
            }
        }
    }

    // MARK: - 大纲级别

    /// 1 到 9 是标题，nil 是正文。和给 AI 读的那一边同一个算法（WordStyles.properties）。
    func headingLevel(_ properties: MarkupElement?) -> Int? {
        if let level = properties?.child("outlineLvl")?["val"].flatMap(Int.init) { return (0..<9).contains(level) ? level + 1 : nil }
        let chain = chain(properties?.child("pStyle")?["val"] ?? defaultParagraph)
        for style in chain {
            if let level = style.element.child("pPr")?.child("outlineLvl")?["val"].flatMap(Int.init) { return (0..<9).contains(level) ? level + 1 : nil }
        }
        for style in chain {
            for name in [style.name, style.id] {
                let plain = name.lowercased().filter { !$0.isWhitespace }
                if plain.hasPrefix("heading"), let level = Int(plain.dropFirst(7)), (1...9).contains(level) { return level }
            }
        }
        return nil
    }
}
