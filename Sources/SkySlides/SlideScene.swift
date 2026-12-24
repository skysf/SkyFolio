import Foundation
import SkyOPC

/// 一段字到底长什么样。长度都是磅。
struct SlideTextLook: Equatable {
    var size = 18.0
    var bold = false, italic = false, strike = false
    var underline = false
    var caps: String?
    var color: SlideColor?
    var highlight: SlideColor?
    var latin: String?
    var eastAsian: String?
    /// 正的是上标，负的是下标（百分之几）。
    var baseline = 0.0
    var spacing = 0.0
}

struct SlideParagraphLook: Equatable {
    enum Bullet: Equatable { case none, character(String), number(String, Int), picture }
    var align = "l"
    var left = 0.0, indent = 0.0
    var lines = 1.0
    var exactLine: Double?
    /// 段前段后：多少磅，或者几行。
    var before = 0.0, beforeLines = 0.0
    var after = 0.0, afterLines = 0.0
    var bullet = Bullet.none
    var bulletColor: SlideColor?
    var bulletScale = 1.0
    var isRightToLeft = false
}

/// 位置和大小，磅，左上角是原点。
public struct SlideFrame: Equatable, Sendable {
    public var x = 0.0, y = 0.0, width = 0.0, height = 0.0
    /// 顺时针几度。
    public var rotation = 0.0
    public var flipsX = false, flipsY = false

    public init(x: Double = 0, y: Double = 0, width: Double = 0, height: Double = 0, rotation: Double = 0, flipsX: Bool = false, flipsY: Bool = false) {
        (self.x, self.y, self.width, self.height) = (x, y, width, height)
        self.rotation = rotation
        self.flipsX = flipsX
        self.flipsY = flipsY
    }
}

/// 看一页时要一起看的几样：版式、母版、主题。占位符自己没写的（位置、字号、项目符号）都从这几层里来。
struct SlideScene {
    let file: SlideFile
    let part: String
    let root: MarkupElement
    let layout: (part: String, root: MarkupElement)?
    let master: (part: String, root: MarkupElement)?
    private(set) var theme: SlideTheme
    private let defaults: MarkupElement?

    init?(_ file: SlideFile, part: String) {
        guard let root = file.draft.root(part) else { return nil }
        self.file = file
        self.part = part
        self.root = root
        func linked(_ part: String, _ type: String) -> (part: String, root: MarkupElement)? {
            file.linked(part, type).flatMap { target in file.draft.root(target).map { (target, $0) } }
        }
        layout = linked(part, "slideLayout")
        // 备注页直接连母版，没有版式。
        master = layout.flatMap { linked($0.part, "slideMaster") } ?? linked(part, "slideMaster") ?? linked(part, "notesMaster")
        func override(_ root: MarkupElement?) -> MarkupElement? { root?.find("clrMapOvr")?.elements.first { $0.local == "overrideClrMapping" } }
        let themeRoot = (master.flatMap { file.linked($0.part, "theme") } ?? file.linked(file.main, "theme")).flatMap { file.draft.root($0) }
        theme = SlideTheme(theme: themeRoot, map: master?.root.find("clrMap"), override: override(root) ?? override(layout?.root))
        defaults = file.draft.root(file.main)?.find("defaultTextStyle")
    }

    /// 画版式、母版上的东西时，颜色按正在看的这一页的配色来。
    func themed(like other: SlideScene) -> SlideScene {
        var scene = self
        scene.theme = other.theme
        return scene
    }

    static func tree(_ root: MarkupElement?) -> MarkupElement? { root?.find("cSld")?.find("spTree") }

    // MARK: - 占位符

    private static func isTitle(_ type: String) -> Bool { type == "title" || type == "ctrTitle" }

    /// 版式里和它对应的那个：先按编号，再按种类。
    func layoutShape(_ shape: MarkupElement) -> MarkupElement? {
        guard let holder = SlideFile.placeholder(of: shape), let tree = Self.tree(layout?.root) else { return nil }
        let all = SlideFile.shapes(in: tree).compactMap { shape in SlideFile.placeholder(of: shape).map { (shape, $0) } }
        if let index = holder.index, let same = all.first(where: { $0.1.index == index }) { return same.0 }
        return all.first { $0.1.type == holder.type || (Self.isTitle($0.1.type) && Self.isTitle(holder.type)) }?.0
    }

    /// 母版里的：标题对标题，页脚对页脚，别的都算正文。
    func masterShape(_ shape: MarkupElement) -> MarkupElement? {
        guard let holder = SlideFile.placeholder(of: shape), let tree = Self.tree(master?.root) else { return nil }
        let type = layoutShape(shape).flatMap(SlideFile.placeholder)?.type ?? holder.type
        let wanted = Self.isTitle(type) ? "title" : ["dt", "ftr", "sldNum", "hdr", "sldImg"].contains(type) ? type : "body"
        return SlideFile.shapes(in: tree).first { SlideFile.placeholder(of: $0)?.type == wanted }
    }

    /// 自己、版式里的、母版里的：前面的说了算。
    func inheritance(_ shape: MarkupElement) -> [MarkupElement] { [shape, layoutShape(shape), masterShape(shape)].compactMap { $0 } }

    static func transform(of shape: MarkupElement) -> MarkupElement? {
        switch shape.local {
        case "graphicFrame": shape.find("xfrm")
        case "grpSp": shape.find("grpSpPr")?.find("xfrm")
        default: shape.find("spPr")?.find("xfrm")
        }
    }

    func frame(of shape: MarkupElement) -> SlideFrame? {
        inheritance(shape).lazy.compactMap { Self.transform(of: $0) }.compactMap(Self.frame).first
    }

    static func frame(_ transform: MarkupElement) -> SlideFrame? {
        guard let offset = transform.find("off"), let extent = transform.find("ext") else { return nil }
        // 坏文件里什么数都有：位置夹在正负一万英寸里，角度只留一圈以内。
        func points(_ element: MarkupElement, _ name: String) -> Double {
            guard let value = element[name].flatMap(Double.init), value.isFinite else { return 0 }
            return min(720_000, max(-720_000, value / 12_700))
        }
        let turn = transform["rot"].flatMap(Double.init).flatMap { $0.isFinite ? ($0 / 60_000).truncatingRemainder(dividingBy: 360) : nil } ?? 0
        return SlideFrame(x: points(offset, "x"), y: points(offset, "y"), width: max(0, points(extent, "cx")), height: max(0, points(extent, "cy")),
                          rotation: turn,
                          flipsX: transform["flipH"].map(Self.isOn) ?? false, flipsY: transform["flipV"].map(Self.isOn) ?? false)
    }

    static func isOn(_ value: String) -> Bool { value == "1" || value == "true" }

    // MARK: - 字的样子

    /// 从下往上，第 `level` 级的定义：后面的盖住前面的。文档默认的单独给：形状样式的字色夹在它和别的中间。
    private func levels(for shape: MarkupElement?, level: Int) -> (defaults: MarkupElement?, own: [MarkupElement]) {
        let name = "lvl\(min(8, max(0, level)) + 1)pPr"
        guard let shape else { return (defaults?.find(name), []) }
        var styles: [MarkupElement?] = []
        let chain = inheritance(shape)
        let type = SlideFile.placeholder(of: chain.count > 1 ? chain[1] : shape)?.type ?? SlideFile.placeholder(of: shape)?.type
        let texts = master?.root.find("txStyles")
        if let type { styles.append(texts?.find(Self.isTitle(type) ? "titleStyle" : ["dt", "ftr", "sldNum"].contains(type) ? "otherStyle" : "bodyStyle") ?? master?.root.find("notesStyle")) }
        for item in chain.reversed() { styles.append(item.find("txBody")?.find("lstStyle")) }
        return (defaults?.find(name), styles.compactMap { $0?.find(name) })
    }

    func base(for shape: MarkupElement?, level: Int) -> SlideTextLook {
        var look = SlideTextLook()
        look.color = textColor
        look.latin = theme.font("+mn-lt")
        look.eastAsian = theme.font("+mn-ea")
        let levels = levels(for: shape, level: level)
        apply(levels.defaults?.find("defRPr"), to: &look)
        // 形状自带的样式里给字定的颜色：深底色的形状配白字。
        if let color = theme.color(in: shape?.find("style")?.find("fontRef")) { look.color = color }
        for item in levels.own { apply(item.find("defRPr"), to: &look) }
        return look
    }

    /// 没指定颜色的字用「文字 1」。
    private var textColor: SlideColor? { theme.color(MarkupElement("a:schemeClr", .drawing, [MarkupAttribute("val", "tx1")])) }

    func look(_ base: SlideTextLook, run: MarkupElement?) -> SlideTextLook {
        var look = base
        apply(run, to: &look)
        return look
    }

    private func apply(_ properties: MarkupElement?, to look: inout SlideTextLook) {
        guard let properties else { return }
        if let size = properties["sz"].flatMap(Double.init), size > 0 { look.size = min(4_000, size / 100) }
        if let bold = properties["b"] { look.bold = Self.isOn(bold) }
        if let italic = properties["i"] { look.italic = Self.isOn(italic) }
        if let line = properties["u"] { look.underline = line != "none" }
        if let strike = properties["strike"] { look.strike = strike != "noStrike" }
        if let baseline = properties["baseline"].flatMap(Double.init) { look.baseline = baseline / 1_000 }
        if let spacing = properties["spc"].flatMap(Double.init) { look.spacing = spacing / 100 }
        if let caps = properties["cap"] { look.caps = caps == "none" ? nil : caps }
        if let color = theme.color(in: properties.find("solidFill")) { look.color = color }
        else if let stop = properties.find("gradFill")?.find("gsLst")?.elements.first, let color = theme.color(in: stop) { look.color = color }
        if let highlight = theme.color(in: properties.find("highlight")) { look.highlight = highlight }
        if let font = theme.font(properties.find("latin")?["typeface"]) { look.latin = font }
        if let font = theme.font(properties.find("ea")?["typeface"]) { look.eastAsian = font }
        if properties.find("hlinkClick") != nil, let color = theme.color(MarkupElement("a:schemeClr", .drawing, [MarkupAttribute("val", "hlink")])) {
            look.color = color
            look.underline = true
        }
    }

    // MARK: - 段落的样子

    static func level(of paragraph: MarkupElement) -> Int { min(8, max(0, paragraph.find("pPr")?["lvl"].flatMap(Int.init) ?? 0)) }

    func paragraphLook(for shape: MarkupElement?, paragraph: MarkupElement) -> SlideParagraphLook {
        var look = SlideParagraphLook()
        let levels = levels(for: shape, level: Self.level(of: paragraph))
        for case let item? in [levels.defaults] + levels.own + [paragraph.find("pPr")] { apply(item, to: &look) }
        return look
    }

    private func apply(_ properties: MarkupElement, to look: inout SlideParagraphLook) {
        func points(_ name: String) -> Double? { properties[name].flatMap(Double.init).map { $0 / 12_700 } }
        if let align = properties["algn"] { look.align = align }
        if let left = points("marL") { look.left = left }
        if let indent = points("indent") { look.indent = indent }
        if let direction = properties["rtl"] { look.isRightToLeft = Self.isOn(direction) }
        func spacing(_ name: String) -> (points: Double?, lines: Double?)? {
            guard let holder = properties.find(name) else { return nil }
            return (holder.find("spcPts")?["val"].flatMap(Double.init).map { $0 / 100 }, holder.find("spcPct")?["val"].flatMap(Double.init).map { $0 / 100_000 })
        }
        if let value = spacing("lnSpc") {
            look.exactLine = value.points
            if let lines = value.lines { look.lines = lines }
        }
        if let value = spacing("spcBef") { (look.before, look.beforeLines) = (value.points ?? 0, value.lines ?? 0) }
        if let value = spacing("spcAft") { (look.after, look.afterLines) = (value.points ?? 0, value.lines ?? 0) }
        for element in properties.elements where element.namespace == .drawing {
            switch element.local {
            case "buNone": look.bullet = .none
            case "buChar": look.bullet = .character(Self.bullet(element["char"] ?? "•"))
            case "buAutoNum": look.bullet = .number(element["type"] ?? "arabicPeriod", element.integer("startAt", 1...32_767) ?? 1)
            case "buBlip": look.bullet = .picture
            case "buClr": look.bulletColor = theme.color(in: element)
            case "buClrTx": look.bulletColor = nil
            case "buSzPct": look.bulletScale = (element["val"].flatMap(Double.init) ?? 100_000) / 100_000
            default: break
            }
        }
    }

    /// 项目符号多半是 Wingdings 这类字体里的一个编码，换成普通的字。
    private static func bullet(_ character: String) -> String {
        switch character {
        case "§", "\u{F0A7}": "▪"
        case "ü", "\u{F0FC}": "✓"
        case "Ø", "\u{F0D8}": "➢"
        case "v", "\u{F076}": "❖"
        case "q", "\u{F071}": "❑"
        case "l", "\u{F06C}": "●"
        case "n", "\u{F06E}": "■"
        case "o": "○"
        default: character.unicodeScalars.contains { (0xF000...0xF0FF).contains($0.value) } ? "•" : character
        }
    }

    /// 自动编号的写法。
    static func numbered(_ type: String, _ value: Int) -> String {
        func letters(_ value: Int) -> String { value > 0 ? String(repeating: String(Unicode.Scalar(UInt8(97 + (value - 1) % 26))), count: (value - 1) / 26 + 1) : "" }
        func roman(_ value: Int) -> String {
            var rest = value, result = ""
            for (amount, sign) in [(1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"), (50, "l"), (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")] {
                while rest >= amount { result += sign; rest -= amount }
            }
            return result
        }
        func chinese(_ value: Int) -> String {
            let digits = Array("零一二三四五六七八九")
            guard (1...99).contains(value) else { return String(value) }
            return value < 10 ? String(digits[value]) : (value >= 20 ? String(digits[value / 10]) : "") + "十" + (value % 10 == 0 ? "" : String(digits[value % 10]))
        }
        let number = value < 4_000 ? value : 1
        let body = switch true {
        case type.hasPrefix("alphaLc"): letters(number)
        case type.hasPrefix("alphaUc"): letters(number).uppercased()
        case type.hasPrefix("romanLc"): roman(number)
        case type.hasPrefix("romanUc"): roman(number).uppercased()
        case type.hasPrefix("ea1Chs"), type.hasPrefix("ea1Cht"): chinese(value)
        case type.hasPrefix("circleNum") && (1...20).contains(value): String(Unicode.Scalar(0x2460 + UInt32(value) - 1)!)
        default: String(value)
        }
        if type.hasSuffix("ParenBoth") { return "(\(body))" }
        if type.hasSuffix("ParenR") { return body + ")" }
        if type.hasPrefix("ea1"), type.hasSuffix("Period") { return body + "、" }
        return type.hasSuffix("Plain") || type.hasPrefix("circle") ? body : body + "."
    }
}
