import Foundation
import SkyDocs
import SkyOPC
import SkyRichText

/// 把 PPT 画成网页：一页一张，从上往下排，备注在每页下面。形状按原来的位置和大小摆，字能直接改。
///
/// 结构：`section[data-x=页]` 里是 `div.slide[data-c=这一页的形状树]`，每个形状是 `div.shape[data-x=形状]`，
/// 里面的文本框是 `div.text[data-c=文本框]`，一段一个 `<p data-k>`，和 Word 那边一样，脚本才能共用。能写字的地方标着 `data-edit`。
/// 第几页由网页自己数（CSS counter），加删一页就不用把后面的都重画。
public struct SlidePage: EditablePage {
    let file: SlideFile
    /// 整份的壳：页的增减、换先后在这一层。
    static let deck = 0

    public init(_ file: SlideFile) { self.file = file }

    public func html() -> String { "<div class=\"deck\" data-c=\"\(Self.deck)\" style=\"--w:\(PageText.points(file.size.width));--h:\(PageText.points(file.size.height))\">" + slides(file.slides) + "</div>" }

    private func slides(_ slides: [SlideFile.Slide]) -> String { slides.map(slide).joined() }

    func slide(_ slide: SlideFile.Slide) -> String {
        guard let scene = SlideScene(file, part: slide.part), let tree = SlideScene.tree(scene.root) else { return "" }
        var html = "<section class=\"card\(slide.isHidden ? " hidden-slide" : "")\" data-x=\"\(slide.id)\">"
        html += "<div class=\"tag\"></div>"
        html += "<div class=\"frame\"><div class=\"stage\"><div class=\"slide\" style=\"\(background(scene))\">"
        html += under(scene)
        html += "<div class=\"shapes\" data-c=\"\(tree.id)\">" + SlideFile.shapes(in: tree).map { shape($0, scene: scene) }.joined() + "</div></div></div></div>"
        if let part = file.notes(of: slide.part), let body = file.notesBody(part), let notes = SlideScene(file, part: part) {
            html += "<div class=\"notes\"><div class=\"label\">\(PageText.escaped(String(localized: "Notes")))</div>"
                + "<div class=\"text\" data-edit data-c=\"\(body.id)\">" + paragraphs(of: body, shape: nil, scene: notes, plain: true) + "</div></div>"
        } else if file.lock == nil {
            html += "<button class=\"add\" data-act=\"notes\">\(PageText.escaped(String(localized: "Add notes")))</button>"
        }
        return html + "</section>"
    }

    // MARK: - 背景、版式上的东西

    private func background(_ scene: SlideScene) -> String {
        for (root, part) in [(scene.root, scene.part)] + [scene.layout, scene.master].compactMap({ $0 }).map({ ($0.root, $0.part) }) {
            guard let holder = root.find("cSld")?.find("bg") else { continue }
            if let properties = holder.find("bgPr"), let css = fill(properties, scene: scene, part: part) { return "background:\(css);" }
            if let reference = holder.find("bgRef"), let color = scene.theme.color(in: reference) { return "background:\(color.css);" }
        }
        return "background:#fff;"
    }

    /// 版式和母版上的图案、线条、标志：画在下面，点不中。占位符不画，页上有自己的。
    private func under(_ scene: SlideScene) -> String {
        func shows(_ root: MarkupElement?) -> Bool { root?["showMasterSp"].map(SlideScene.isOn) ?? true }
        var layers: [(part: String, root: MarkupElement)] = []
        if shows(scene.root), let layout = scene.layout {
            if shows(layout.root), let master = scene.master { layers.append(master) }
            layers.append(layout)
        }
        return layers.map { layer in
            guard let own = SlideScene(file, part: layer.part), let tree = SlideScene.tree(layer.root) else { return "" }
            return SlideFile.shapes(in: tree).filter { SlideFile.placeholder(of: $0) == nil }.map { shape($0, scene: own.themed(like: scene), isUnder: true) }.joined()
        }.joined()
    }

    // MARK: - 形状

    func shape(_ element: MarkupElement, scene: SlideScene, isUnder: Bool = false) -> String {
        let hidden = SlideFile.properties(of: element)?["hidden"].map(SlideScene.isOn) ?? false
        guard !hidden, let frame = scene.frame(of: element) else { return isUnder ? "" : "<div class=\"shape\" data-x=\"\(element.id)\" hidden></div>" }
        var style = "left:\(PageText.points(frame.x));top:\(PageText.points(frame.y));width:\(PageText.points(frame.width));height:\(PageText.points(frame.height));"
        if frame.rotation != 0 { style += "transform:rotate(\(PageText.number(frame.rotation))deg);" }
        let body: String
        var kind = ""
        switch element.local {
        case "pic": (body, kind) = (picture(element, frame: frame, scene: scene), " picture")
        case "graphicFrame": body = graphic(element, scene: scene)
        case "grpSp": body = group(element, frame: frame, scene: scene, isUnder: isUnder)
        default: body = outline(element, frame: frame, scene: scene) + text(element, scene: scene, isUnder: isUnder)
        }
        if element.local == "cxnSp" { kind = " line" }
        if isUnder { return "<div class=\"shape under\" style=\"\(style)\">\(body)</div>" }
        let name = SlideFile.properties(of: element)?["name"] ?? ""
        return "<div class=\"shape\(kind)\" data-x=\"\(element.id)\" title=\"\(PageText.escaped(name))\" style=\"\(style)\">\(body)</div>"
    }

    private func group(_ element: MarkupElement, frame: SlideFrame, scene: SlideScene, isUnder: Bool) -> String {
        guard let transform = SlideScene.transform(of: element), let offset = transform.find("chOff"), let extent = transform.find("chExt") else { return "" }
        func points(_ element: MarkupElement, _ name: String) -> Double { (element[name].flatMap(Double.init) ?? 0) / 12_700 }
        let width = points(extent, "cx"), height = points(extent, "cy")
        let scaleX = width > 0 ? frame.width / width : 1, scaleY = height > 0 ? frame.height / height : 1
        // 组里的东西按组自己的坐标摆，整个缩放、平移过来。
        let style = "transform:scale(\(PageText.number(scaleX)),\(PageText.number(scaleY))) translate(\(PageText.points(-points(offset, "x"))),\(PageText.points(-points(offset, "y"))));"
        let inner = SlideFile.shapes(in: element).map { shape($0, scene: scene, isUnder: isUnder) }.joined()
        return "<div class=\"group\" data-c=\"\(element.id)\" style=\"\(style)\">\(inner)</div>"
    }

    /// 填充和边线，连同「套用第几号样式」。
    private func outline(_ element: MarkupElement, frame: SlideFrame, scene: SlideScene) -> String {
        let properties = element.find("spPr")
        let geometry = scene.inheritance(element).lazy.compactMap { $0.find("spPr") }.first { $0.find("prstGeom") != nil || $0.find("custGeom") != nil } ?? properties
        let style = element.find("style")
        let own = scene.inheritance(element).lazy.compactMap { $0.find("spPr") }.first { Self.fillElement($0) != nil }
        var paint = "none", definitions = ""
        if let own, let fill = Self.fillElement(own) {
            (paint, definitions) = svgFill(fill, id: element.id, scene: scene)
        } else if let reference = style?.find("fillRef"), reference["idx"] != "0", let color = scene.theme.color(in: reference) {
            paint = color.css
        }
        let line = scene.inheritance(element).lazy.compactMap { $0.find("spPr")?.find("ln") }.first
        let reference = style?.find("lnRef").flatMap { $0["idx"] == "0" ? nil : $0 }
        var stroke = ""
        let color = line?.find("noFill") != nil ? nil : scene.theme.color(in: line?.find("solidFill")) ?? (line?.find("solidFill") == nil ? scene.theme.color(in: reference) : nil)
        if let color {
            let width = max(0.25, (line?["w"].flatMap(Double.init) ?? 9_525) / 12_700)
            stroke = " stroke=\"\(color.css)\" stroke-width=\"\(PageText.number(width))\""
            switch line?.find("prstDash")?["val"] {
            case nil, "solid": break
            case let dash?: stroke += " stroke-dasharray=\"\(dash.lowercased().contains("dot") && !dash.lowercased().contains("dash") ? "\(PageText.number(width)) \(PageText.number(width * 2))" : "\(PageText.number(width * 4)) \(PageText.number(width * 3))")\""
            }
            for (end, name) in [("headEnd", "start"), ("tailEnd", "end")] where line?.find(end).map({ $0["type"] != "none" && $0["type"] != nil }) == true {
                definitions += "<marker id=\"m\(name)\(element.id)\" viewBox=\"0 0 10 10\" refX=\"8\" refY=\"5\" markerWidth=\"4\" markerHeight=\"4\" orient=\"auto-start-reverse\"><path d=\"M0 0L10 5L0 10Z\" fill=\"\(color.css)\"/></marker>"
                stroke += " marker-\(name)=\"url(#m\(name)\(element.id))\""
            }
        }
        guard paint != "none" || !stroke.isEmpty else { return "" }
        let (path, isOpen) = SlideGeometry.path(geometry, width: frame.width, height: frame.height)
        let flip = frame.flipsX || frame.flipsY ? " transform=\"scale(\(frame.flipsX ? -1 : 1) \(frame.flipsY ? -1 : 1)) translate(\(frame.flipsX ? PageText.number(-frame.width) : "0") \(frame.flipsY ? PageText.number(-frame.height) : "0"))\"" : ""
        return "<svg class=\"outline\" viewBox=\"0 0 \(PageText.number(max(0.01, frame.width))) \(PageText.number(max(0.01, frame.height)))\" preserveAspectRatio=\"none\">\(definitions)<path d=\"\(path)\"\(flip) fill=\"\(isOpen ? "none" : paint)\" fill-rule=\"evenodd\"\(stroke)/></svg>"
    }

    private static func fillElement(_ holder: MarkupElement) -> MarkupElement? {
        holder.elements.first { $0.namespace == .drawing && ["noFill", "solidFill", "gradFill", "blipFill", "pattFill", "grpFill"].contains($0.local) }
    }

    private func stops(_ fill: MarkupElement, scene: SlideScene) -> [(Double, SlideColor)] {
        (fill.find("gsLst")?.elements ?? []).compactMap { stop in scene.theme.color(in: stop).map { ((stop["pos"].flatMap(Double.init) ?? 0) / 1_000, $0) } }.sorted { $0.0 < $1.0 }
    }

    private func svgFill(_ fill: MarkupElement, id: Int, scene: SlideScene) -> (String, String) {
        switch fill.local {
        case "solidFill": return (scene.theme.color(in: fill)?.css ?? "none", "")
        case "pattFill": return (scene.theme.color(in: fill.find("fgClr"))?.css ?? "none", "")
        case "gradFill":
            let stops = stops(fill, scene: scene)
            guard !stops.isEmpty else { return ("none", "") }
            let angle = (fill.find("lin")?["ang"].flatMap(Double.init) ?? 0) / 60_000 * .pi / 180
            let (x, y) = (cos(angle) / 2, sin(angle) / 2)
            let marks = stops.map { "<stop offset=\"\(PageText.number($0.0))%\" stop-color=\"\($0.1.css)\"/>" }.joined()
            let name = "g\(id)"
            if fill.find("path") != nil { return ("url(#\(name))", "<defs><radialGradient id=\"\(name)\">\(marks)</radialGradient></defs>") }
            return ("url(#\(name))", "<defs><linearGradient id=\"\(name)\" x1=\"\(PageText.number(0.5 - x))\" y1=\"\(PageText.number(0.5 - y))\" x2=\"\(PageText.number(0.5 + x))\" y2=\"\(PageText.number(0.5 + y))\">\(marks)</linearGradient></defs>")
        case "blipFill":
            guard let picture = fill.find("blip")?.attribute("embed", .relationships) else { return ("none", "") }
            let name = "p\(id)"
            return ("url(#\(name))", "<defs><pattern id=\"\(name)\" width=\"1\" height=\"1\" patternContentUnits=\"objectBoundingBox\"><image href=\"\(PageText.imageSource(picture, part: scene.part))\" width=\"1\" height=\"1\" preserveAspectRatio=\"none\"/></pattern></defs>")
        default: return ("none", "")
        }
    }

    /// 背景用的 CSS。
    private func fill(_ holder: MarkupElement, scene: SlideScene, part: String) -> String? {
        guard let fill = Self.fillElement(holder) else { return nil }
        switch fill.local {
        case "solidFill": return scene.theme.color(in: fill)?.css
        case "gradFill":
            let stops = stops(fill, scene: scene)
            guard let first = stops.first else { return nil }
            let list = (stops.count == 1 ? stops + [first] : stops).map { "\($0.1.css) \(PageText.number($0.0))%" }.joined(separator: ",")
            if fill.find("path") != nil { return "radial-gradient(\(list))" }
            return "linear-gradient(\(PageText.number((fill.find("lin")?["ang"].flatMap(Double.init) ?? 0) / 60_000 + 90))deg,\(list))"
        case "blipFill":
            guard let picture = fill.find("blip")?.attribute("embed", .relationships) else { return nil }
            return "url('\(PageText.imageSource(picture, part: part))') center/100% 100% no-repeat"
        default: return nil
        }
    }

    private func picture(_ element: MarkupElement, frame: SlideFrame, scene: SlideScene) -> String {
        let holder = element.find("blipFill")
        guard let picture = holder?.find("blip")?.attribute("embed", .relationships) else { return box(String(localized: "Picture")) }
        let description = SlideFile.properties(of: element)?["descr"] ?? ""
        // 裁剪：只露出中间那一块，图放大以后往回挪。
        let crop = holder?.find("srcRect")
        func part(_ name: String) -> Double { min(0.95, max(-5, (crop?[name].flatMap(Double.init) ?? 0) / 100_000)) }
        let (left, top, right, bottom) = (part("l"), part("t"), part("r"), part("b"))
        let width = 1 / max(0.05, 1 - left - right), height = 1 / max(0.05, 1 - top - bottom)
        var border = ""
        var style = "width:\(PageText.number(width * 100))%;height:\(PageText.number(height * 100))%;left:\(PageText.number(-left * width * 100))%;top:\(PageText.number(-top * height * 100))%;"
        if frame.flipsX || frame.flipsY { style += "transform:scale(\(frame.flipsX ? -1 : 1),\(frame.flipsY ? -1 : 1));" }
        // 照片常带一圈边。
        let line = element.find("spPr")?.find("ln")
        if let color = scene.theme.color(in: line?.find("solidFill")) {
            let width = PageText.points(max(0.5, Double(line?.integer("w", 0...20_116_800) ?? 9_525) / 12_700))
            border = "<div class=\"crop\" style=\"border:\(width) solid \(color.css);box-sizing:border-box\"></div>"
        }
        let radius = element.find("spPr")?.find("prstGeom")?["prst"].map { $0 == "ellipse" ? "border-radius:50%;" : $0 == "roundRect" ? "border-radius:8%;" : "" } ?? ""
        return "<div class=\"crop\" style=\"\(radius)\"><img src=\"\(PageText.imageSource(picture, part: scene.part))\" alt=\"\(PageText.escaped(description))\" draggable=\"false\" loading=\"lazy\" style=\"\(style)\"></div>" + border
    }

    private func box(_ label: String) -> String { "<div class=\"box\">\(PageText.escaped(label))</div>" }

    private func graphic(_ element: MarkupElement, scene: SlideScene) -> String {
        guard let data = element.find("graphic")?.elements.first ?? element.elements.first(where: { $0.local == "graphic" })?.elements.first else { return box(String(localized: "Object")) }
        if let table = data.elements.first(where: { $0.namespace == .drawing && $0.local == "tbl" }) { return self.table(table, shape: element, scene: scene) }
        let kind = data["uri"] ?? ""
        return box(kind.hasSuffix("/chart") ? String(localized: "Chart") : kind.hasSuffix("/diagram") ? String(localized: "SmartArt") : String(localized: "Object"))
    }

    // MARK: - 表格

    private func table(_ table: MarkupElement, shape: MarkupElement, scene: SlideScene) -> String {
        let columns = (table.find("tblGrid")?.elements ?? []).map { max(0, $0["w"].flatMap(Double.init) ?? 0) }
        let total = max(1, columns.reduce(0, +))
        let properties = table.find("tblPr")
        func isOn(_ name: String) -> Bool { properties?[name].map(SlideScene.isOn) ?? false }
        let accent = scene.theme.color(MarkupElement("a:schemeClr", .drawing, [MarkupAttribute("val", "accent1")]))
        var html = "<table><colgroup>" + columns.map { "<col style=\"width:\(PageText.number($0 / total * 100))%\">" }.joined() + "</colgroup><tbody>"
        let rows = table.elements.filter { $0.local == "tr" }
        for (index, row) in rows.enumerated() {
            let height = (row["h"].flatMap(Double.init) ?? 0) / 12_700
            html += "<tr style=\"height:\(PageText.points(height))\">"
            for cell in row.elements where cell.local == "tc" {
                if ["hMerge", "vMerge"].contains(where: { cell[$0].map(SlideScene.isOn) ?? false }) { continue }
                let own = cell.find("tcPr")
                var css = ""
                func margin(_ name: String, _ fallback: Double) -> String { PageText.points(own?[name].flatMap(Double.init).map { $0 / 12_700 } ?? fallback) }
                css += "padding:\(margin("marT", 3.6)) \(margin("marR", 7.2)) \(margin("marB", 3.6)) \(margin("marL", 7.2));"
                css += "vertical-align:\(own?["anchor"] == "ctr" ? "middle" : own?["anchor"] == "b" ? "bottom" : "top");"
                // 表格样式只照大意：表头用强调色，隔行浅色；格子自己写了颜色的听自己的。
                var isDark = false
                if let color = own.flatMap(Self.fillElement).flatMap({ scene.theme.color(in: $0) }) { css += "background:\(color.css);" }
                else if own?.find("noFill") == nil, properties?.find("tableStyleId") != nil, let accent {
                    if index == 0, isOn("firstRow") { css += "background:\(accent.css);"; isDark = true }
                    else if isOn("bandRow"), (index - (isOn("firstRow") ? 1 : 0)).isMultiple(of: 2) {
                        var light = accent
                        light.alpha = 0.18
                        css += "background:\(light.css);"
                    }
                }
                for (name, edge) in [("lnL", "left"), ("lnR", "right"), ("lnT", "top"), ("lnB", "bottom")] {
                    guard let line = own?.find(name) else { css += "border-\(edge):0.5pt solid rgba(128,128,128,.45);"; continue }
                    let color = scene.theme.color(in: line.find("solidFill"))
                    css += "border-\(edge):\(color.map { "\(PageText.points(max(0.5, (line["w"].flatMap(Double.init) ?? 12_700) / 12_700))) solid \($0.css)" } ?? "0");"
                }
                if isDark { css += "--on:#fff;color:#fff;" }
                let spans = ["gridSpan": "colspan", "rowSpan": "rowspan"].compactMap { name, html in cell[name].flatMap(Int.init).flatMap { $0 > 1 ? " \(html)=\"\(min(100, $0))\"" : nil } }.joined()
                let body = cell.find("txBody")
                html += "<td\(spans) style=\"\(css)\">" + (body.map { "<div class=\"text cell\" data-edit data-c=\"\($0.id)\">" + paragraphs(of: $0, shape: nil, scene: scene, isDark: isDark) + "</div>" } ?? "") + "</td>"
            }
            html += "</tr>"
        }
        return html + "</tbody></table>"
    }

    // MARK: - 文字

    private func text(_ element: MarkupElement, scene: SlideScene, isUnder: Bool) -> String {
        guard let body = element.find("txBody") else { return "" }
        let chain = scene.inheritance(element).compactMap { $0.find("txBody")?.find("bodyPr") }
        func value(_ name: String) -> String? { chain.lazy.compactMap { $0[name] }.first }
        let geometry = scene.inheritance(element).lazy.compactMap { $0.find("spPr") }.first { $0.find("prstGeom") != nil || $0.find("custGeom") != nil }
        let edges = scene.frame(of: element).map { SlideGeometry.textInsets(geometry, width: $0.width, height: $0.height) } ?? (0, 0, 0, 0)
        func inset(_ name: String, _ fallback: Double, _ edge: Double) -> String { PageText.points((value(name).flatMap(Double.init).map { $0 / 12_700 } ?? fallback) + edge) }
        var css = "padding:\(inset("tIns", 3.6, edges.0)) \(inset("rIns", 7.2, edges.1)) \(inset("bIns", 3.6, edges.2)) \(inset("lIns", 7.2, edges.3));"
        switch value("anchor") {
        case "ctr": css += "justify-content:center;"
        case "b": css += "justify-content:flex-end;"
        default: break
        }
        if value("anchorCtr").map(SlideScene.isOn) == true { css += "align-items:center;" }
        if let direction = value("vert"), direction != "horz" { css += "writing-mode:\(direction == "vert270" ? "vertical-lr" : "vertical-rl");" }
        // 占位符空着的时候显示一句提示，网页看着字数开关。
        let hint = SlideFile.placeholder(of: element).map { " data-hint=\"\(PageText.escaped(Self.hint($0.type)))\"" } ?? ""
        return "<div class=\"text\(value("wrap") == "none" ? " nowrap" : "")\"\(isUnder ? "" : " data-edit data-c=\"\(body.id)\"" + hint) style=\"\(css)\">"
            + paragraphs(of: body, shape: element, scene: scene, fit: fit(of: element, scene: scene)) + "</div>"
    }

    /// 「溢出时缩小文字」：字缩到几成、行距减多少，PowerPoint 算好了存在文件里。
    struct Fit: Equatable {
        var scale = 1.0, tighter = 0.0
    }

    func fit(of shape: MarkupElement, scene: SlideScene) -> Fit {
        // 自己说了怎么办的（不缩、撑大外框）就不看上一层的。
        let body = scene.inheritance(shape).lazy.compactMap { $0.find("txBody")?.find("bodyPr") }.first { $0.elements.contains { $0.local.hasSuffix("Autofit") } }
        guard let fit = body?.find("normAutofit") else { return Fit() }
        return Fit(scale: Double(fit.integer("fontScale", 10_000...100_000) ?? 100_000) / 100_000, tighter: Double(fit.integer("lnSpcReduction", 0...60_000) ?? 0) / 100_000)
    }

    private static func hint(_ type: String) -> String {
        switch type {
        case "title", "ctrTitle": String(localized: "Title")
        case "subTitle": String(localized: "Subtitle")
        case "dt", "ftr", "sldNum": ""
        default: String(localized: "Text")
        }
    }

    static func paragraphs(in body: MarkupElement) -> [MarkupElement] { body.elements.filter(SlideFile.isParagraph) }

    func paragraphs(of body: MarkupElement, shape: MarkupElement?, scene: SlideScene, fit: Fit = Fit(), plain: Bool = false, isDark: Bool = false) -> String {
        let markers = Self.markers(in: body, shape: shape, scene: scene)
        return Self.paragraphs(in: body).map { paragraph($0, marker: markers[$0.id], shape: shape, scene: scene, fit: fit, plain: plain, isDark: isDark) }.joined()
    }

    /// 每段前面的符号或编号。编号按级别数，隔着别的写法就从头来。
    static func markers(in body: MarkupElement, shape: MarkupElement?, scene: SlideScene) -> [Int: String] {
        var counts: [Int: (type: String, value: Int)] = [:]
        var result: [Int: String] = [:]
        for paragraph in paragraphs(in: body) {
            let level = SlideScene.level(of: paragraph)
            counts = counts.filter { $0.key <= level }
            let isEmpty = paragraph.elements.allSatisfy { ["pPr", "endParaRPr"].contains($0.local) }
            switch scene.paragraphLook(for: shape, paragraph: paragraph).bullet {
            case .none: counts[level] = nil
            case .picture: if !isEmpty { result[paragraph.id] = "•" }
            case .character(let character):
                counts[level] = nil
                if !isEmpty { result[paragraph.id] = character }
            case .number(let type, let start):
                // 空段落不占号，和 PowerPoint 一样。
                guard !isEmpty else { continue }
                let value = counts[level].flatMap { $0.type == type ? $0.value + 1 : nil } ?? start
                counts[level] = (type, value)
                result[paragraph.id] = SlideScene.numbered(type, value)
            }
        }
        return result
    }

    func paragraph(_ element: MarkupElement, marker: String?, shape: MarkupElement?, scene: SlideScene, fit: Fit, plain: Bool, isDark: Bool) -> String {
        let scale = fit.scale
        guard let names = SlideNames(scene.root) else { return "" }
        let content = SlideParagraph(element, names: names)
        let level = SlideScene.level(of: element)
        var base = scene.base(for: shape, level: level)
        if plain { base.size = 12; base.color = nil }
        if isDark { base.color = SlideColor(red: 1, green: 1, blue: 1) }
        let look = scene.paragraphLook(for: shape, paragraph: element)
        let first = content.items.first { $0.kind == .text }.map { scene.look(base, run: $0.look) } ?? scene.look(base, run: content.end)
        var css = Self.css(base, over: nil, scale: scale)
        let line = 1.2 * max(0.5, look.lines - fit.tighter)
        css += look.exactLine.map { "line-height:\(PageText.points($0 * scale));" } ?? "line-height:\(PageText.number(line));"
        css += "margin:\(PageText.points((look.before + look.beforeLines * first.size * 1.2) * scale)) 0 \(PageText.points((look.after + look.afterLines * first.size * 1.2) * scale)) \(PageText.points(look.left));"
        if look.indent != 0 { css += "text-indent:\(PageText.points(look.indent));" }
        switch look.align {
        case "ctr": css += "text-align:center;"
        case "r": css += "text-align:right;"
        case "just", "dist", "justLow", "thaiDist": css += "text-align:justify;"
        default: css += "text-align:left;"
        }
        var attributes = "data-k=\"\(element.id)\""
        if let marker { attributes += " data-m=\"\(PageText.escaped(marker))\"" }
        if look.bullet != .none {
            css += "--hang:\(PageText.points(max(0, -look.indent)));--mark:\(first.bold ? 700 : 400);--mark-color:\((look.bulletColor ?? first.color)?.css ?? "inherit");--mark-size:\(PageText.points(first.size * scale * look.bulletScale));"
        }
        if look.isRightToLeft { attributes += " dir=\"rtl\"" }
        var html = ""
        var open: (css: String, link: String?, text: String)?
        func close() {
            guard let run = open else { return }
            let link = run.link.map { " class=\"link\" title=\"\(PageText.escaped($0))\"" } ?? ""
            html += "<span data-r\(link)\(run.css.isEmpty ? "" : " style=\"\(run.css)\"")>\(PageText.escaped(run.text))</span>"
            open = nil
        }
        for item in content.items where item.length > 0 {
            if item.kind == .object {
                close()
                let isNumber = item.origin?.local == "fld" && item.origin?["type"] == "slidenum"
                html += "<span data-a contenteditable=\"false\"\(isNumber ? " class=\"number\"" : "") style=\"\(Self.css(scene.look(base, run: item.look), over: base, scale: scale))\">"
                    + (isNumber ? "" : PageText.escaped(item.origin?.find("t")?.text ?? String(localized: "Equation"))) + "</span>"
                continue
            }
            let run = Self.css(scene.look(base, run: item.look), over: base, scale: scale)
            let link = item.look?.find("hlinkClick").flatMap { $0.attribute("id", .relationships) }.flatMap { id in file.draft.relationships(of: scene.part).first { $0.id == id && $0.isExternal }?.target }
            if open?.css == run, open?.link == link { open?.text += item.text } else {
                close()
                open = (run, link, item.text)
            }
        }
        close()
        if content.length == 0 { html = "<span data-r style=\"\(Self.css(scene.look(base, run: content.end), over: base, scale: scale))\"><br></span>" }
        else if content.text.hasSuffix("\n") { html += "<br>" }
        return "<p \(attributes) style=\"\(css)\">\(html)</p>"
    }

    static func css(_ look: SlideTextLook, over base: SlideTextLook?, scale: Double) -> String {
        var css = ""
        let plain = base ?? SlideTextLook()
        if base == nil || look.latin != plain.latin || look.eastAsian != plain.eastAsian { css += "font-family:\(PageFonts.family([look.latin, look.eastAsian].compactMap { $0 }));" }
        let isShifted = look.baseline != 0
        if base == nil || look.size != plain.size || isShifted { css += "font-size:\(PageText.points(look.size * scale * (isShifted ? 0.66 : 1)));" }
        if look.bold != plain.bold { css += "font-weight:\(look.bold ? 700 : 400);" }
        if look.italic != plain.italic { css += "font-style:\(look.italic ? "italic" : "normal");" }
        if base == nil || look.color != plain.color, let color = look.color { css += "color:\(color.css);" }
        if isShifted { css += "vertical-align:\(look.baseline > 0 ? "super" : "sub");line-height:0;" }
        let lines = [look.underline ? "underline" : nil, look.strike ? "line-through" : nil].compactMap { $0 }
        if !lines.isEmpty { css += "text-decoration:\(lines.joined(separator: " "));" }
        if let highlight = look.highlight { css += "background:\(highlight.css);" }
        if look.caps != plain.caps { css += look.caps == "small" ? "font-variant-caps:small-caps;" : "text-transform:\(look.caps == "all" ? "uppercase" : "none");" }
        if look.spacing != plain.spacing { css += "letter-spacing:\(PageText.points(look.spacing));" }
        return css
    }
}
