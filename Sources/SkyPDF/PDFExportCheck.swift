import CoreGraphics
import Foundation
import PDFKit

/// 导出的文件读回来以后和原来的比什么。比不上就不交给用户，所以只拦真的错：丢页、转错、链接跳错、内容或标注没画上。
enum PDFExportCheck {
    /// 一项要核对的东西：文字和页码要一样，坐标差 1 点以内算一样（大得离谱的坐标按万分之一）。不能先取整再比，595.25 这种尺寸
    /// 写一次差一丁点就会取到两边去，好好的文件反而导不出来。
    struct Fact: Equatable {
        let label: String
        let numbers: [CGFloat]

        static func == (one: Fact, other: Fact) -> Bool {
            one.label == other.label && one.numbers.count == other.numbers.count
                && zip(one.numbers, other.numbers).allSatisfy { abs($0 - $1) <= max(1, abs($0) / 10_000) }
        }
    }

    /// 导出的文件应该是什么样：每页的尺寸、链接和表单，再加目录。按原文件算，不看改过的内存。
    struct Expectation {
        private let pages: [[Fact]]
        private let outline: [Fact]

        init(map: PDFPageMap, outline: PDFExportOutline) throws {
            func target(_ page: Int, _ point: CGPoint) -> (label: String, numbers: [CGFloat]) { ("to \(map.newNumbers[page] ?? -1)", PDFExportCheck.numbers(point)) }
            pages = try map.kept.map { number in
                try Task.checkCancellation()
                let page = map.originals[number]
                return [PDFExportCheck.boxes(page)] + page.annotations.compactMap { annotation in
                    guard annotation.type == "Link", let destination = annotation.internalDestination else { return PDFExportCheck.fact(annotation, on: page) }
                    switch map.place(destination) {
                    case .outside: return PDFExportCheck.fact(annotation, on: page)
                    case .dropped: return nil
                    case .kept(let page, let point): return PDFExportCheck.fact(annotation, on: map.originals[number], target: target(page, point))
                    }
                }
            }
            var facts: [Fact] = []
            func walk(_ entries: [PDFExportOutline.Entry], depth: Int) {
                for entry in entries {
                    let place = entry.target.map { target($0.page, $0.point) } ?? ("", [])
                    facts.append(Fact(label: "\(depth) \(entry.label) \(place.0)", numbers: place.1))
                    walk(entry.children, depth: depth + 1)
                }
            }
            walk(outline.entries, depth: 0)
            self.outline = facts
        }

        func matches(_ document: PDFDocument) throws -> Bool {
            guard document.pageCount == pages.count, let map = try? PDFPageMap(document, keeping: Array(pages.indices)) else { return false }
            func target(_ destination: PDFDestination?) -> (label: String, numbers: [CGFloat]) {
                guard let destination, case .kept(let page, let point) = map.place(destination) else { return ("", []) }
                return ("to \(page)", PDFExportCheck.numbers(point))
            }
            for (page, expected) in zip(map.originals, pages) {
                try Task.checkCancellation()
                let facts = [PDFExportCheck.boxes(page)] + page.annotations.compactMap {
                    PDFExportCheck.fact($0, on: page, target: $0.type == "Link" ? target($0.internalDestination) : ("", []))
                }
                guard facts == expected else { return false }
            }
            var facts: [Fact] = []
            func walk(_ item: PDFOutline, depth: Int) {
                guard depth < PDFExportOutline.maximumDepth else { return }
                for child in (0..<item.numberOfChildren).compactMap(item.child(at:)) {
                    let place = target(child.destination)
                    facts.append(Fact(label: "\(depth) \(child.label ?? "") \(place.label)", numbers: place.numbers))
                    walk(child, depth: depth + 1)
                }
            }
            if let root = document.outlineRoot { walk(root, depth: 0) }
            return facts == outline
        }
    }

    /// 一页的尺寸和方向。PDFKit 写文件时会把 mediaBox 的原点挪到 (0, 0)，内容跟着挪，所以裁剪框比相对位置。
    private static func boxes(_ page: PDFPage) -> Fact {
        let media = page.bounds(for: .mediaBox), crop = page.bounds(for: .cropBox)
        return Fact(label: "\(page.rotation)", numbers: [media.width, media.height, crop.minX - media.minX, crop.minY - media.minY,
                                                         crop.width, crop.height])
    }

    private static func numbers(_ point: CGPoint) -> [CGFloat] { [point.x, point.y].filter { $0 != kPDFDestinationUnspecifiedValue } }

    /// 只记链接和表单栏，别的注释不核对。
    private static func fact(_ annotation: PDFAnnotation, on page: PDFPage, target: (label: String, numbers: [CGFloat]) = ("", [])) -> Fact? {
        let origin = page.bounds(for: .mediaBox).origin, bounds = annotation.bounds
        let place = [bounds.minX - origin.x, bounds.minY - origin.y, bounds.width, bounds.height]
        switch annotation.type {
        case "Link": return Fact(label: "link \(annotation.url?.absoluteString ?? "") \(target.label)", numbers: place + target.numbers)
        case "Widget":
            // 按钮看勾没勾，不看值：只能点的按钮本来没有值，PDFKit 写一遍就变成 Off，没有丢东西。
            let value = annotation.widgetFieldType == .button ? "\(annotation.buttonWidgetState.rawValue)" : annotation.widgetStringValue ?? ""
            return Fact(label: "field \(annotation.fieldName ?? "") \(value)", numbers: place)
        default: return nil
        }
    }

    /// 同一个值的几种写法算一样：按钮没勾可以写 Off 也可以不写，换行有三种。
    static func plain(_ field: PDFFormField) -> PDFFormField {
        var field = field
        field.values = field.values.map { $0.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") }
        if field.type == "Btn", field.values == ["Off"] { field.values = [] }
        return field
    }

    /// 重画过的页：原内容加标注直接画成像素，和导出的页比。整页比一次，每一项标注的范围再单独比一次，
    /// 不然满页的字里少了一小块，按整页的比例看不出来。
    /// annotations 是两边都连注释一起画。
    static func looksRight(_ page: PDFPage, expected: Picture, markups: [PDFMarkup], annotations: Bool = false) -> Bool {
        guard let actual = Picture(page, annotations: annotations) else { return false }
        let whole = CGRect(origin: .zero, size: PDFPageGeometry(page).size)
        return ([whole] + markups.map(\.frame)).allSatisfy { expected.matches(actual, in: $0) }
    }

    /// 页面内容的灰度图，长边 800 像素。注释不画，只画垫在标注下面的那些底色。
    struct Picture {
        private let width, height: Int, scale: CGFloat
        private let pixels: [UInt8]

        init?(_ page: PDFPage, annotations: Bool = false, covering: PDFCoveringAnnotations? = nil, markups: [PDFMarkup] = []) {
            guard let content = page.pageRef else { return nil }
            let geometry = PDFPageGeometry(page)
            scale = 800 / max(geometry.size.width, geometry.size.height, 1)
            width = max(1, Int(geometry.size.width * scale))
            height = max(1, Int(geometry.size.height * scale))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // 换成用户看到的坐标：左上角原点、y 向下。
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            context.saveGState()
            if annotations {
                // PDFKit 自己按裁剪框和旋转摆正，只差把 y 轴翻回去。
                context.translateBy(x: 0, y: geometry.size.height)
                context.scaleBy(x: 1, y: -1)
                page.draw(with: .cropBox, to: context)
            } else {
                context.concatenate(geometry.toPage.inverted())
                context.drawPDFPage(content)
            }
            context.restoreGState()
            covering?.draw(in: context)
            for markup in markups { markup.draw(in: context) }
            guard let data = context.data else { return nil }
            pixels = Array(UnsafeRawBufferPointer(start: data, count: width * height))
        }

        func matches(_ other: Picture, in region: CGRect) -> Bool {
            guard width == other.width, height == other.height else { return false }
            let area = region.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
                .intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard !area.isEmpty else { return true }
            var different = 0, inked = 0
            pixels.withUnsafeBufferPointer { mine in
                other.pixels.withUnsafeBufferPointer { theirs in
                    func close(_ index: Int, _ x: Int, _ y: Int) -> Bool {
                        x >= 0 && y >= 0 && x < width && y < height && abs(Int(mine[index]) - Int(theirs[y * width + x])) <= 64
                    }
                    for y in Int(area.minY)..<Int(area.maxY) {
                        for index in (y * width + Int(area.minX))..<(y * width + Int(area.maxX)) {
                            let one = mine[index], two = theirs[index]
                            if one < 192 || two < 192 { inked += 1 }
                            // 绝大多数像素两边一样，先放过去。
                            if one == two || (one > two ? one - two : two - one) <= 64 { continue }
                            // 小字直接画和存进 PDF 再画，边缘会差半个像素：旁边一个像素以内有相近的就算对上。
                            let x = index - y * width
                            if !(-1...1).contains(where: { dy in (-1...1).contains { dx in close(index, x + dx, y + dy) } }) { different += 1 }
                        }
                    }
                }
            }
            // 真丢了内容，差别和墨迹一样多；三分之一以内都不是丢东西。
            return different <= 20 + inked / 3
        }
    }
}
