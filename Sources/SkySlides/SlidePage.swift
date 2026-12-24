import Foundation
import SkyDocs
import SkyOPC
import SkyRichText

/// 把 PPT 画成网页：一页一张，从上往下排，备注在每页下面。形状按原来的位置和大小摆，字能直接改。
///
/// 结构：`section[data-x=页]` 里是 `div.slide[data-c=这一页的形状树]`，每个形状是 `div.shape[data-x=形状]`，
/// 里面的文本框是 `div.text[data-c=文本框]`，一段一个 `<p data-k>`，和 Word 那边一样，脚本才能共用。
public struct SlidePage {
    let file: SlideFile
    /// 整份的壳：页的增减、换先后在这一层。
    static let deck = 0

    public init(_ file: SlideFile) { self.file = file }

    public func html() -> String { "<div class=\"deck\" data-c=\"\(Self.deck)\">" + slides(file.slides) + "</div>" }

    private func slides(_ slides: [SlideFile.Slide]) -> String { slides.map(slide).joined() }

    func slide(_ slide: SlideFile.Slide) -> String {
        guard let scene = SlideScene(file, part: slide.part), let tree = SlideScene.tree(scene.root) else { return "" }
        let number = (file.slides.firstIndex { $0.id == slide.id } ?? 0) + 1
        var html = "<section class=\"card\(slide.isHidden ? " hidden-slide" : "")\" data-x=\"\(slide.id)\">"
        html += "<div class=\"tag\" contenteditable=\"false\">\(number)</div>"
        html += "<div class=\"frame\"><div class=\"slide\" style=\"width:\(PageText.points(file.size.width));height:\(PageText.points(file.size.height));\(background(scene))\">"
        html += under(scene, number: number)
        html += "<div class=\"shapes\" data-c=\"\(tree.id)\">" + SlideFile.shapes(in: tree).map { shape($0, scene: scene, number: number) }.joined() + "</div></div></div>"
        if let part = file.notes(of: slide.part), let body = file.notesBody(part), let notes = SlideScene(file, part: part) {
            html += "<div class=\"notes\"><div class=\"label\" contenteditable=\"false\">\(PageText.escaped(String(localized: "Notes")))</div>"
                + "<div class=\"text\" data-c=\"\(body.id)\"\(editable)>" + paragraphs(of: body, shape: nil, scene: notes, scale: 1, plain: true) + "</div></div>"
        }
        return html + "</section>"
    }

    private var editable: String { file.lock == nil ? " contenteditable=\"true\"" : "" }

    // MARK: - 背景、版式上的东西

    private func background(_ scene: SlideScene) -> String {
        for (root, part) in [(scene.root, scene.part)] + [scene.layout, scene.master].compactMap({ $0 }).map({ ($0.root, $0.part) }) {
            guard let holder = root.child("cSld")?.child("bg") else { continue }
            if let properties = holder.child("bgPr"), let css = fill(properties, scene: scene, part: part) { return "background:\(css);" }
            if let reference = holder.child("bgRef"), let color = scene.theme.color(in: reference) { return "background:\(color.css);" }
        }
        return "background:#fff;"
    }

    /// 版式和母版上的图案、线条、标志：画在下面，点不中。占位符不画，页上有自己的。
    private func under(_ scene: SlideScene, number: Int) -> String {
        func shows(_ root: MarkupElement?) -> Bool { root?["showMasterSp"].map(SlideScene.isOn) ?? true }
        var layers: [(part: String, root: MarkupElement)] = []
        if shows(scene.root), let layout = scene.layout {
            if shows(layout.root), let master = scene.master { layers.append(master) }
            layers.append(layout)
        }
        return layers.map { layer in
            guard let own = SlideScene(file, part: layer.part), let tree = SlideScene.tree(layer.root) else { return "" }
            return SlideFile.shapes(in: tree).filter { SlideFile.placeholder(of: $0) == nil }.map { shape($0, scene: own.themed(like: scene), number: number, isUnder: true) }.joined()
        }.joined()
    }

    // MARK: - 形状

    func shape(_ element: MarkupElement, scene: SlideScene, number: Int, isUnder: Bool = false) -> String {
        let hidden = SlideFile.properties(of: element)?["hidden"].map(SlideScene.isOn) ?? false
        guard !hidden, let frame = scene.frame(of: element) else { return isUnder ? "" : "<div class=\"shape\" data-x=\"\(element.id)\" hidden></div>" }
        var style = "left:\(PageText.points(frame.x));top:\(PageText.points(frame.y));width:\(PageText.points(frame.width));height:\(PageText.points(frame.height));"
        if frame.rotation != 0 { style += "transform:rotate(\(PageText.number(frame.rotation))deg);" }
        let body: String
        var kind = ""
        switch element.local {
        case "pic": (body, kind) = (picture(element, frame: frame, scene: scene), " picture")
        case "graphicFrame": body = graphic(element, scene: scene)
        case "grpSp": body = group(element, frame: frame, scene: scene, number: number, isUnder: isUnder)
        default: body = outline(element, frame: frame, scene: scene) + text(element, scene: scene, number: number, isUnder: isUnder)
        }
        if element.local == "cxnSp" { kind = " line" }
        if isUnder { return "<div class=\"shape under\" style=\"\(style)\">\(body)</div>" }
        let name = SlideFile.properties(of: element)?["name"] ?? ""
        return "<div class=\"shape\(kind)\" data-x=\"\(element.id)\" title=\"\(PageText.escaped(name))\" style=\"\(style)\">\(body)</div>"
    }

    private func group(_ element: MarkupElement, frame: SlideFrame, scene: SlideScene, number: Int, isUnder: Bool) -> String {
        guard let transform = SlideScene.transform(of: element), let offset = transform.child("chOff"), let extent = transform.child("chExt") else { return "" }
        func points(_ element: MarkupElement, _ name: String) -> Double { (element[name].flatMap(Double.init) ?? 0) / 12_700 }
        let width = points(extent, "cx"), height = points(extent, "cy")
        let scaleX = width > 0 ? frame.width / width : 1, scaleY = height > 0 ? frame.height / height : 1
        // 组里的东西按组自己的坐标摆，整个缩放、平移过来。
        let style = "transform:scale(\(PageText.number(scaleX)),\(PageText.number(scaleY))) translate(\(PageText.points(-points(offset, "x"))),\(PageText.points(-points(offset, "y"))));"
        let inner = SlideFile.shapes(in: element).map { shape($0, scene: scene, number: number, isUnder: isUnder) }.joined()
        return "<div class=\"group\" data-c=\"\(element.id)\" style=\"\(style)\">\(inner)</div>"
    }

    /// 填充和边线，连同「套用第几号样式」。
    private func outline(_ element: MarkupElement, frame: SlideFrame, scene: SlideScene) -> String {
        let properties = element.child("spPr")
        let geometry = scene.inheritance(element).lazy.compactMap { $0.child("spPr") }.first { $0.child("prstGeom") != nil || $0.child("custGeom") != nil } ?? properties
        let style = element.child("style")
        let own = scene.inheritance(element).lazy.compactMap { $0.child("spPr") }.first { Self.fillElement($0) != nil }
        var paint = "none", definitions = ""
        if let own, let fill = Self.fillElement(own) {
            (paint, definitions) = svgFill(fill, id: element.id, scene: scene)
        } else if let reference = style?.child("fillRef"), reference["idx"] != "0", let color = scene.theme.color(in: reference) {
            paint = color.css
        }
        let line = scene.inheritance(element).lazy.compactMap { $0.child("spPr")?.child("ln") }.first
        let reference = style?.child("lnRef").flatMap { $0["idx"] == "0" ? nil : $0 }
        var stroke = ""
        let color = line?.child("noFill") != nil ? nil : scene.theme.color(in: line?.child("solidFill")) ?? (line?.child("solidFill") == nil ? scene.theme.color(in: reference) : nil)
        if let color {
            let width = max(0.25, (line?["w"].flatMap(Double.init) ?? 9_525) / 12_700)
            stroke = " stroke=\"\(color.css)\" stroke-width=\"\(PageText.number(width))\""
            switch line?.child("prstDash")?["val"] {
            case nil, "solid": break
            case let dash?: stroke += " stroke-dasharray=\"\(dash.lowercased().contains("dot") && !dash.lowercased().contains("dash") ? "\(PageText.number(width)) \(PageText.number(width * 2))" : "\(PageText.number(width * 4)) \(PageText.number(width * 3))")\""
            }
            for (end, name) in [("headEnd", "start"), ("tailEnd", "end")] where line?.child(end).map({ $0["type"] != "none" && $0["type"] != nil }) == true {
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
        (fill.child("gsLst")?.elements ?? []).compactMap { stop in scene.theme.color(in: stop).map { ((stop["pos"].flatMap(Double.init) ?? 0) / 1_000, $0) } }.sorted { $0.0 < $1.0 }
    }

    private func svgFill(_ fill: MarkupElement, id: Int, scene: SlideScene) -> (String, String) {
        switch fill.local {
        case "solidFill": return (scene.theme.color(in: fill)?.css ?? "none", "")
        case "pattFill": return (scene.theme.color(in: fill.child("fgClr"))?.css ?? "none", "")
        case "gradFill":
            let stops = stops(fill, scene: scene)
            guard !stops.isEmpty else { return ("none", "") }
            let angle = (fill.child("lin")?["ang"].flatMap(Double.init) ?? 0) / 60_000 * .pi / 180
            let (x, y) = (cos(angle) / 2, sin(angle) / 2)
            let marks = stops.map { "<stop offset=\"\(PageText.number($0.0))%\" stop-color=\"\($0.1.css)\"/>" }.joined()
            let name = "g\(id)"
            if fill.child("path") != nil { return ("url(#\(name))", "<defs><radialGradient id=\"\(name)\">\(marks)</radialGradient></defs>") }
            return ("url(#\(name))", "<defs><linearGradient id=\"\(name)\" x1=\"\(PageText.number(0.5 - x))\" y1=\"\(PageText.number(0.5 - y))\" x2=\"\(PageText.number(0.5 + x))\" y2=\"\(PageText.number(0.5 + y))\">\(marks)</linearGradient></defs>")
        case "blipFill":
            guard let picture = fill.child("blip")?.attribute("embed", .relationships) else { return ("none", "") }
            let name = "p\(id)"
            return ("url(#\(name))", "<defs><pattern id=\"\(name)\" width=\"1\" height=\"1\" patternContentUnits=\"objectBoundingBox\"><image href=\"\(source(picture, part: scene.part))\" width=\"1\" height=\"1\" preserveAspectRatio=\"none\"/></pattern></defs>")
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
            if fill.child("path") != nil { return "radial-gradient(\(list))" }
            return "linear-gradient(\(PageText.number((fill.child("lin")?["ang"].flatMap(Double.init) ?? 0) / 60_000 + 90))deg,\(list))"
        case "blipFill":
            guard let picture = fill.child("blip")?.attribute("embed", .relationships) else { return nil }
            return "url('\(source(picture, part: part))') center/100% 100% no-repeat"
        default: return nil
        }
    }

    private func source(_ relationship: String, part: String) -> String {
        "skyfolio-part://part/\(Data(part.utf8).map { String(format: "%02x", $0) }.joined())/\(PageText.escaped(relationship))"
    }

    private func picture(_ element: MarkupElement, frame: SlideFrame, scene: SlideScene) -> String {
        let holder = element.child("blipFill")
        guard let picture = holder?.child("blip")?.attribute("embed", .relationships) else { return box(String(localized: "Picture")) }
        let description = SlideFile.properties(of: element)?["descr"] ?? ""
        // 裁剪：只露出中间那一块，图放大以后往回挪。
        let crop = holder?.child("srcRect")
        func part(_ name: String) -> Double { min(0.95, max(-5, (crop?[name].flatMap(Double.init) ?? 0) / 100_000)) }
        let (left, top, right, bottom) = (part("l"), part("t"), part("r"), part("b"))
        let width = 1 / max(0.05, 1 - left - right), height = 1 / max(0.05, 1 - top - bottom)
        var style = "width:\(PageText.number(width * 100))%;height:\(PageText.number(height * 100))%;left:\(PageText.number(-left * width * 100))%;top:\(PageText.number(-top * height * 100))%;"
        if frame.flipsX || frame.flipsY { style += "transform:scale(\(frame.flipsX ? -1 : 1),\(frame.flipsY ? -1 : 1));" }
        let radius = element.child("spPr")?.child("prstGeom")?["prst"].map { $0 == "ellipse" ? "border-radius:50%;" : $0 == "roundRect" ? "border-radius:8%;" : "" } ?? ""
        return "<div class=\"crop\" style=\"\(radius)\"><img src=\"\(source(picture, part: scene.part))\" alt=\"\(PageText.escaped(description))\" draggable=\"false\" loading=\"lazy\" style=\"\(style)\"></div>"
    }

    private func box(_ label: String) -> String { "<div class=\"box\">\(PageText.escaped(label))</div>" }

    private func graphic(_ element: MarkupElement, scene: SlideScene) -> String {
        guard let data = element.child("graphic")?.elements.first ?? element.elements.first(where: { $0.local == "graphic" })?.elements.first else { return box(String(localized: "Object")) }
        if let table = data.elements.first(where: { $0.namespace == .drawing && $0.local == "tbl" }) { return self.table(table, shape: element, scene: scene) }
        let kind = data["uri"] ?? ""
        return box(kind.hasSuffix("/chart") ? String(localized: "Chart") : kind.hasSuffix("/diagram") ? String(localized: "SmartArt") : String(localized: "Object"))
    }

    // MARK: - 表格

    private func table(_ table: MarkupElement, shape: MarkupElement, scene: SlideScene) -> String {
        let columns = (table.child("tblGrid")?.elements ?? []).map { max(0, $0["w"].flatMap(Double.init) ?? 0) }
        let total = max(1, columns.reduce(0, +))
        let properties = table.child("tblPr")
        func isOn(_ name: String) -> Bool { properties?[name].map(SlideScene.isOn) ?? false }
        let accent = scene.theme.color(MarkupElement("a:schemeClr", .drawing, [MarkupAttribute("val", "accent1")]))
        var html = "<table><colgroup>" + columns.map { "<col style=\"width:\(PageText.number($0 / total * 100))%\">" }.joined() + "</colgroup><tbody>"
        let rows = table.elements.filter { $0.local == "tr" }
        for (index, row) in rows.enumerated() {
            let height = (row["h"].flatMap(Double.init) ?? 0) / 12_700
            html += "<tr style=\"height:\(PageText.points(height))\">"
            for cell in row.elements where cell.local == "tc" {
                if ["hMerge", "vMerge"].contains(where: { cell[$0].map(SlideScene.isOn) ?? false }) { continue }
                let own = cell.child("tcPr")
                var css = ""
                func margin(_ name: String, _ fallback: Double) -> String { PageText.points(own?[name].flatMap(Double.init).map { $0 / 12_700 } ?? fallback) }
                css += "padding:\(margin("marT", 3.6)) \(margin("marR", 7.2)) \(margin("marB", 3.6)) \(margin("marL", 7.2));"
                css += "vertical-align:\(own?["anchor"] == "ctr" ? "middle" : own?["anchor"] == "b" ? "bottom" : "top");"
                // 表格样式只照大意：表头用强调色，隔行浅色；格子自己写了颜色的听自己的。
                var isDark = false
                if let color = own.flatMap(Self.fillElement).flatMap({ scene.theme.color(in: $0) }) { css += "background:\(color.css);" }
                else if own?.child("noFill") == nil, properties?.child("tableStyleId") != nil, let accent {
                    if index == 0, isOn("firstRow") { css += "background:\(accent.css);"; isDark = true }
                    else if isOn("bandRow"), (index - (isOn("firstRow") ? 1 : 0)).isMultiple(of: 2) {
                        var light = accent
                        light.alpha = 0.18
                        css += "background:\(light.css);"
                    }
                }
                for (name, edge) in [("lnL", "left"), ("lnR", "right"), ("lnT", "top"), ("lnB", "bottom")] {
                    guard let line = own?.child(name) else { css += "border-\(edge):0.5pt solid rgba(128,128,128,.45);"; continue }
                    let color = scene.theme.color(in: line.child("solidFill"))
                    css += "border-\(edge):\(color.map { "\(PageText.points(max(0.5, (line["w"].flatMap(Double.init) ?? 12_700) / 12_700))) solid \($0.css)" } ?? "0");"
                }
                if isDark { css += "--on:#fff;color:#fff;" }
                let spans = ["gridSpan": "colspan", "rowSpan": "rowspan"].compactMap { name, html in cell[name].flatMap(Int.init).flatMap { $0 > 1 ? " \(html)=\"\(min(100, $0))\"" : nil } }.joined()
                let body = cell.child("txBody")
                html += "<td\(spans) style=\"\(css)\">" + (body.map { "<div class=\"text cell\" data-c=\"\($0.id)\"\(editable)>" + paragraphs(of: $0, shape: nil, scene: scene, scale: 1, isDark: isDark) + "</div>" } ?? "") + "</td>"
            }
            html += "</tr>"
        }
        return html + "</tbody></table>"
    }

    // MARK: - 文字

    private func text(_ element: MarkupElement, scene: SlideScene, number: Int, isUnder: Bool) -> String {
        guard let body = element.child("txBody") else { return "" }
        let chain = scene.inheritance(element).compactMap { $0.child("txBody")?.child("bodyPr") }
        func value(_ name: String) -> String? { chain.lazy.compactMap { $0[name] }.first }
        func inset(_ name: String, _ fallback: Double) -> String { PageText.points(value(name).flatMap(Double.init).map { $0 / 12_700 } ?? fallback) }
        var css = "padding:\(inset("tIns", 3.6)) \(inset("rIns", 7.2)) \(inset("bIns", 3.6)) \(inset("lIns", 7.2));"
        switch value("anchor") {
        case "ctr": css += "justify-content:center;"
        case "b": css += "justify-content:flex-end;"
        default: break
        }
        if value("anchorCtr").map(SlideScene.isOn) == true { css += "align-items:center;" }
        if value("wrap") == "none" { css += "white-space:nowrap;width:max-content;min-width:100%;" }
        if let direction = value("vert"), direction != "horz" { css += "writing-mode:\(direction == "vert270" ? "vertical-lr" : "vertical-rl");" }
        let fit = chain.lazy.compactMap { $0.child("normAutofit") }.first
        let scale = min(1, max(0.1, (fit?["fontScale"].flatMap(Double.init) ?? 100_000) / 100_000))
        let isEmpty = SlideFile.placeholder(of: element) != nil && !isUnder && Self.paragraphs(in: body).allSatisfy { $0.elements.allSatisfy { ["pPr", "endParaRPr"].contains($0.local) } }
        let hint = isEmpty ? " data-hint=\"\(PageText.escaped(Self.hint(SlideFile.placeholder(of: element)?.type ?? "")))\"" : ""
        return "<div class=\"text\"\(isUnder ? "" : " data-c=\"\(body.id)\"" + editable + hint) style=\"\(css)\">"
            + paragraphs(of: body, shape: element, scene: scene, scale: scale, number: number) + "</div>"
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

    func paragraphs(of body: MarkupElement, shape: MarkupElement?, scene: SlideScene, scale: Double, number: Int = 0, plain: Bool = false, isDark: Bool = false) -> String {
        let markers = Self.markers(in: body, shape: shape, scene: scene)
        return Self.paragraphs(in: body).map { paragraph($0, marker: markers[$0.id], shape: shape, scene: scene, scale: scale, number: number, plain: plain, isDark: isDark) }.joined()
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

    private func paragraph(_ element: MarkupElement, marker: String?, shape: MarkupElement?, scene: SlideScene, scale: Double, number: Int, plain: Bool, isDark: Bool) -> String {
        guard let names = SlideNames(scene.root) else { return "" }
        let content = SlideParagraph(element, names: names)
        let level = SlideScene.level(of: element)
        var base = scene.base(for: shape, level: level)
        if plain { base.size = 12; base.color = nil }
        if isDark { base.color = SlideColor(red: 1, green: 1, blue: 1) }
        let look = scene.paragraphLook(for: shape, paragraph: element)
        let first = content.items.first { $0.kind == .text }.map { scene.look(base, run: $0.look) } ?? scene.look(base, run: content.end)
        var css = Self.css(base, over: nil, scale: scale)
        let line = 1.2 * look.lines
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
        if let marker {
            attributes += " data-m=\"\(PageText.escaped(marker))\""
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
                html += "<span data-a contenteditable=\"false\" style=\"\(Self.css(scene.look(base, run: item.look), over: base, scale: scale))\">\(PageText.escaped(Self.shown(item.origin, number: number)))</span>"
                continue
            }
            let run = Self.css(scene.look(base, run: item.look), over: base, scale: scale)
            let link = item.look?.child("hlinkClick").flatMap { $0.attribute("id", .relationships) }.flatMap { id in file.draft.relationships(of: scene.part).first { $0.id == id && $0.isExternal }?.target }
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

    /// 域显示成什么：页码是现在的第几页，别的用文件里存着的字。
    private static func shown(_ field: MarkupElement?, number: Int) -> String {
        guard let field else { return "□" }
        if field.local == "fld", field["type"] == "slidenum", number > 0 { return String(number) }
        return field.child("t")?.text ?? String(localized: "Equation")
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

extension SlideScene {
    /// 画版式、母版上的东西时，颜色按正在看的这一页的配色来。
    func themed(like other: SlideScene) -> SlideScene { SlideScene(copying: self, theme: other.theme) }

    private init(copying other: SlideScene, theme: SlideTheme) {
        file = other.file
        part = other.part
        root = other.root
        layout = other.layout
        master = other.master
        self.theme = theme
        defaults = other.defaults
    }
}
