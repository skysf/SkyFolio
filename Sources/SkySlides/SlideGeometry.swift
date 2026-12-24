import Foundation
import SkyOPC
import SkyRichText

/// 形状的轮廓画成 SVG 路径。常用的几十种照着画，别的画成外框：看得见有个东西，位置和大小对。
enum SlideGeometry {
    /// `isOpen`：线条，没有里面可填。
    static func path(_ properties: MarkupElement?, width w: Double, height h: Double) -> (path: String, isOpen: Bool) {
        if let custom = properties?.find("custGeom"), let path = custom.find("pathLst").flatMap({ self.custom($0, width: w, height: h) }) { return (path, false) }
        let preset = properties?.find("prstGeom")
        var adjust: [String: Double] = [:]
        for guide in preset?.find("avLst")?.elements ?? [] {
            if let name = guide["name"], let formula = guide["fmla"], formula.hasPrefix("val "), let value = Double(formula.dropFirst(4)) { adjust[name] = value / 100_000 }
        }
        func adj(_ name: String, _ fallback: Double) -> Double { min(1, max(-1, adjust[name] ?? adjust[name == "adj1" ? "adj" : name] ?? fallback)) }
        let short = min(w, h)
        func poly(_ points: [(Double, Double)]) -> String { "M" + points.map { "\(n($0.0)) \(n($0.1))" }.joined(separator: "L") + "Z" }
        func regular(_ sides: Int, turned: Double = -.pi / 2) -> String {
            poly((0..<sides).map { index in
                let angle = turned + Double(index) * 2 * .pi / Double(sides)
                return (w / 2 + w / 2 * cos(angle), h / 2 + h / 2 * sin(angle))
            })
        }
        func rounded(_ tl: Double, _ tr: Double, _ br: Double, _ bl: Double) -> String {
            "M\(n(tl)) 0H\(n(w - tr))A\(n(tr)) \(n(tr)) 0 0 1 \(n(w)) \(n(tr))V\(n(h - br))A\(n(br)) \(n(br)) 0 0 1 \(n(w - br)) \(n(h))H\(n(bl))A\(n(bl)) \(n(bl)) 0 0 1 0 \(n(h - bl))V\(n(tl))A\(n(tl)) \(n(tl)) 0 0 1 \(n(tl)) 0Z"
        }
        let name = preset?["prst"] ?? "rect"
        switch name {
        case "line", "straightConnector1": return ("M0 0L\(n(w)) \(n(h))", true)
        case let other where other.hasPrefix("bentConnector"): return ("M0 0H\(n(w / 2))V\(n(h))H\(n(w))", true)
        case let other where other.hasPrefix("curvedConnector"): return ("M0 0C\(n(w / 2)) 0 \(n(w / 2)) \(n(h)) \(n(w)) \(n(h))", true)
        case "ellipse", "flowChartConnector":
            return ("M0 \(n(h / 2))A\(n(w / 2)) \(n(h / 2)) 0 1 1 \(n(w)) \(n(h / 2))A\(n(w / 2)) \(n(h / 2)) 0 1 1 0 \(n(h / 2))Z", false)
        case "roundRect", "flowChartAlternateProcess": let r = short * min(0.5, max(0, adj("adj1", 0.16667))); return (rounded(r, r, r, r), false)
        case "round2SameRect": let r = short * min(0.5, max(0, adj("adj1", 0.16667))), b = short * min(0.5, max(0, adj("adj2", 0))); return (rounded(r, r, b, b), false)
        case "round1Rect": let r = short * min(0.5, max(0, adj("adj1", 0.16667))); return (rounded(0, r, 0, 0), false)
        case "round2DiagRect": let r = short * min(0.5, max(0, adj("adj1", 0.16667))); return (rounded(r, 0, r, 0), false)
        case "flowChartTerminator": return (rounded(short / 2, short / 2, short / 2, short / 2), false)
        case "triangle", "flowChartExtract": return (poly([(w * adj("adj1", 0.5), 0), (w, h), (0, h)]), false)
        case "flowChartMerge": return (poly([(0, 0), (w, 0), (w / 2, h)]), false)
        case "rtTriangle": return (poly([(0, 0), (w, h), (0, h)]), false)
        case "diamond", "flowChartDecision": return (poly([(w / 2, 0), (w, h / 2), (w / 2, h), (0, h / 2)]), false)
        case "parallelogram", "flowChartInputOutput": let d = min(w, short * adj("adj1", 0.25)); return (poly([(d, 0), (w, 0), (w - d, h), (0, h)]), false)
        case "trapezoid": let d = min(w / 2, short * adj("adj1", 0.25)); return (poly([(d, 0), (w - d, 0), (w, h), (0, h)]), false)
        case "homePlate", "flowChartOffpageConnector": let d = min(w, short * adj("adj1", 0.5)); return (poly([(0, 0), (w - d, 0), (w, h / 2), (w - d, h), (0, h)]), false)
        case "chevron": let d = min(w, short * adj("adj1", 0.5)); return (poly([(0, 0), (w - d, 0), (w, h / 2), (w - d, h), (0, h), (d, h / 2)]), false)
        case "hexagon": let d = min(w / 2, short * adj("adj1", 0.25)); return (poly([(d, 0), (w - d, 0), (w, h / 2), (w - d, h), (d, h), (0, h / 2)]), false)
        case "octagon": let d = short * adj("adj1", 0.29289); return (poly([(d, 0), (w - d, 0), (w, d), (w, h - d), (w - d, h), (d, h), (0, h - d), (0, d)]), false)
        case "pentagon": return (regular(5), false)
        case "heptagon": return (regular(7), false)
        case "decagon": return (regular(10), false)
        case "dodecagon": return (regular(12), false)
        case "plus", "mathPlus": let d = short * adj("adj1", 0.25); return (poly([(d, 0), (w - d, 0), (w - d, d), (w, d), (w, h - d), (w - d, h - d), (w - d, h), (d, h), (d, h - d), (0, h - d), (0, d), (d, d)]), false)
        case let star where star.hasPrefix("star"):
            guard let points = Int(star.dropFirst(4)), (4...32).contains(points) else { break }
            let inner = points == 5 ? 0.38196 : adj("adj1", 0.375) * 2
            return (poly((0..<(points * 2)).map { index in
                let angle = -Double.pi / 2 + Double(index) * .pi / Double(points), r = index.isMultiple(of: 2) ? 1 : min(1, max(0.05, inner))
                return (w / 2 + w / 2 * r * cos(angle), h / 2 + h / 2 * r * sin(angle))
            }), false)
        case "rightArrow", "leftArrow", "upArrow", "downArrow", "leftRightArrow", "upDownArrow":
            let isWide = name == "rightArrow" || name == "leftArrow" || name == "leftRightArrow"
            let long = isWide ? w : h, across = isWide ? h : w
            let shaft = across * (1 - min(1, max(0, adj("adj1", 0.5)))) / 2, head = min(long, short * max(0, adj("adj2", 0.5)))
            var points: [(Double, Double)]
            if name == "leftRightArrow" || name == "upDownArrow" {
                points = [(0, across / 2), (head, 0), (head, shaft), (long - head, shaft), (long - head, 0), (long, across / 2), (long - head, across), (long - head, across - shaft), (head, across - shaft), (head, across)]
            } else {
                points = [(0, shaft), (long - head, shaft), (long - head, 0), (long, across / 2), (long - head, across), (long - head, across - shaft), (0, across - shaft)]
                if name == "leftArrow" || name == "upArrow" { points = points.map { (long - $0.0, $0.1) } }
            }
            return (poly(isWide ? points : points.map { ($0.1, $0.0) }), false)
        case "wedgeRectCallout", "wedgeRoundRectCallout":
            let x = w / 2 + w * (adjust["adj1"] ?? -0.20833), y = h / 2 + h * (adjust["adj2"] ?? 0.625)
            return (poly([(0, 0), (w, 0), (w, h), (w * 0.42, h), (x, y), (w * 0.17, h), (0, h)]), false)
        case "snip1Rect": let d = short * adj("adj1", 0.16667); return (poly([(0, 0), (w - d, 0), (w, d), (w, h), (0, h)]), false)
        case "snip2SameRect": let d = short * adj("adj1", 0.16667); return (poly([(d, 0), (w - d, 0), (w, d), (w, h), (0, h), (0, d)]), false)
        case "donut":
            let d = short * adj("adj1", 0.25)
            func ring(_ rx: Double, _ ry: Double) -> String { "M\(n(w / 2 - rx)) \(n(h / 2))a\(n(rx)) \(n(ry)) 0 1 1 \(n(rx * 2)) 0a\(n(rx)) \(n(ry)) 0 1 1 \(n(-rx * 2)) 0Z" }
            return (ring(w / 2, h / 2) + ring(max(0, w / 2 - d), max(0, h / 2 - d)), false)
        case "leftBrace": return ("M\(n(w)) 0Q\(n(w / 2)) 0 \(n(w / 2)) \(n(min(h / 4, w / 2)))V\(n(h / 2 - min(h / 4, w / 2)))Q\(n(w / 2)) \(n(h / 2)) 0 \(n(h / 2))Q\(n(w / 2)) \(n(h / 2)) \(n(w / 2)) \(n(h / 2 + min(h / 4, w / 2)))V\(n(h - min(h / 4, w / 2)))Q\(n(w / 2)) \(n(h)) \(n(w)) \(n(h))", true)
        case "rightBrace": return ("M0 0Q\(n(w / 2)) 0 \(n(w / 2)) \(n(min(h / 4, w / 2)))V\(n(h / 2 - min(h / 4, w / 2)))Q\(n(w / 2)) \(n(h / 2)) \(n(w)) \(n(h / 2))Q\(n(w / 2)) \(n(h / 2)) \(n(w / 2)) \(n(h / 2 + min(h / 4, w / 2)))V\(n(h - min(h / 4, w / 2)))Q\(n(w / 2)) \(n(h)) 0 \(n(h))", true)
        default: break
        }
        return ("M0 0H\(n(w))V\(n(h))H0Z", false)
    }

    /// 字能占的地方比外框小多少（上、右、下、左）：椭圆是里面接的那个方框，箭头要让开尖角。
    static func textInsets(_ properties: MarkupElement?, width w: Double, height h: Double) -> (Double, Double, Double, Double) {
        let preset = properties?.find("prstGeom")
        let guide = preset?.find("avLst")?.elements.first.flatMap { $0["fmla"] }.flatMap { $0.hasPrefix("val ") ? Double($0.dropFirst(4)) : nil }.map { min(1, max(0, $0 / 100_000)) }
        let short = min(w, h)
        switch preset?["prst"] {
        case "ellipse", "flowChartConnector", "wedgeEllipseCallout": return (h * 0.1464, w * 0.1464, h * 0.1464, w * 0.1464)
        case "diamond", "flowChartDecision": return (h / 4, w / 4, h / 4, w / 4)
        case "triangle", "flowChartExtract": return (h / 2, w / 4, 0, w / 4)
        case "roundRect": let inset = short * (guide ?? 0.16667) * 0.29289; return (inset, inset, inset, inset)
        case "chevron": let inset = min(w / 2.5, short * (guide ?? 0.5)); return (0, inset, 0, inset)
        case "homePlate": return (0, min(w, short * (guide ?? 0.5)) / 2, 0, 0)
        case "parallelogram", "hexagon": let inset = min(w / 3, short * (guide ?? 0.25) * 0.7); return (h * 0.08, inset, h * 0.08, inset)
        case "octagon": let inset = short * (guide ?? 0.29289) / 2; return (inset, inset, inset, inset)
        default: return (0, 0, 0, 0)
        }
    }

    /// 自己画的轮廓。坐标是它自己那块画布上的，换算到形状大小；用公式算的坐标不认，整个退回外框。
    private static func custom(_ list: MarkupElement, width: Double, height: Double) -> String? {
        var result = ""
        for path in list.elements where path.local == "path" {
            let w = path["w"].flatMap(Double.init) ?? 0, h = path["h"].flatMap(Double.init) ?? 0
            let sx = w > 0 ? width / w : 1 / 12_700, sy = h > 0 ? height / h : 1 / 12_700
            var last = (x: 0.0, y: 0.0)
            func points(_ element: MarkupElement) -> [(Double, Double)]? {
                var result: [(Double, Double)] = []
                for point in element.elements where point.local == "pt" {
                    guard let x = point["x"].flatMap(Double.init), let y = point["y"].flatMap(Double.init) else { return nil }
                    result.append((x * sx, y * sy))
                }
                return result
            }
            for step in path.elements {
                guard step.local != "close" else { result += "Z"; continue }
                if step.local == "arcTo" {
                    guard let rx = step["wR"].flatMap(Double.init), let ry = step["hR"].flatMap(Double.init), let start = step["stAng"].flatMap(Double.init),
                          let sweep = step["swAng"].flatMap(Double.init) else { return nil }
                    let from = start / 60_000 * .pi / 180, to = from + sweep / 60_000 * .pi / 180
                    let end = (x: last.x + (cos(to) - cos(from)) * rx * sx, y: last.y + (sin(to) - sin(from)) * ry * sy)
                    result += "A\(n(rx * sx)) \(n(ry * sy)) 0 \(abs(sweep) > 10_800_000 ? 1 : 0) \(sweep > 0 ? 1 : 0) \(n(end.x)) \(n(end.y))"
                    last = end
                    continue
                }
                guard let points = points(step), let end = points.last else { return nil }
                let letter = ["moveTo": "M", "lnTo": "L", "cubicBezTo": "C", "quadBezTo": "Q"][step.local]
                guard let letter else { return nil }
                result += letter + points.map { "\(n($0.0)) \(n($0.1))" }.joined(separator: " ")
                last = (end.0, end.1)
            }
        }
        return result.isEmpty ? nil : result
    }

    private static func n(_ value: Double) -> String { PageText.number(value) }
}
