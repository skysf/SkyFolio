import CoreGraphics
import Foundation
import PDFKit

/// 导出的文件读回来以后和原来的比什么。比不上就不交给用户，所以只拦真的错：丢页、转错、链接跳错、内容或标注没画上。
package enum PDFExportCheck {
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
        guard let actual = Picture(page, like: expected, annotations: annotations) else { return false }
        let whole = CGRect(origin: .zero, size: PDFPageGeometry(page).size)
        return ([whole] + markups.map(\.frame)).allSatisfy { expected.matches(actual, in: $0) }
    }

    /// 没加标注的页还是原来的样子。PDFKit 照着重写一遍，本来就该一样，所以看得比 looksRight 严：浅灰的扫描图丢了也要看得出来，
    /// 不能只数深色的点。按「差了多少墨」算，留的余地比见过的最大差别多一半：系统自带的 PDF 重写了 3,680 页，
    /// 没有一块差到 2,100（2026-12-24 实测；一个全黑的点是 255）。图小一点就够，几千页也不会太久。
    package static func keepsPicture(_ page: PDFPage, original: PDFPage) -> Bool {
        guard let old = Picture(original, side: 400), let new = Picture(page, like: old) else { return false }
        return old.keeps(new)
    }

    /// 页面内容的灰度图，长边 800 像素。注释不画，只画垫在标注下面的那些底色。
    struct Picture {
        private let width, height: Int, scale: CGFloat
        private let pixels: [UInt8]

        /// like 是要和它比的那张：照它的大小画。页面尺寸写进文件时会少几位小数，各算各的可能差出一行像素。
        init?(_ page: PDFPage, like other: Picture? = nil, side: CGFloat = 800, annotations: Bool = false, covering: PDFCoveringAnnotations? = nil,
              markups: [PDFMarkup] = []) {
            guard let content = page.pageRef else { return nil }
            let geometry = PDFPageGeometry(page)
            scale = other?.scale ?? side / max(geometry.size.width, geometry.size.height, 1)
            width = other?.width ?? max(1, Int(geometry.size.width * scale))
            height = other?.height ?? max(1, Int(geometry.size.height * scale))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
            // 写明怎么缩小图片，和直接画标注时一样（PDFMarkupImage）。不写就听图自己的，PDFKit 重写时会给每张图加上「要平滑」。
            // 要用 .high：它取一片的平均；.low 只挑几个点，一黑一白的细纹缩小以后全是乱跳的黑白点（2026-12-24 实测）。
            context.interpolationQuality = .high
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

        /// 两边以这个点为中心的 5 × 5 一片，平均差多少。细密的花纹缩小以后，一个一个点看可能全不一样，一片一片看是一样的；
        /// 真的少了东西，平均也会变。
        private func localDifference(_ mine: UnsafeBufferPointer<UInt8>, _ theirs: UnsafeBufferPointer<UInt8>, _ x: Int, _ y: Int) -> Int {
            var difference = 0, count = 0
            for row in max(0, y - 2)...min(height - 1, y + 2) {
                for index in (row * width + max(0, x - 2))...(row * width + min(width - 1, x + 2)) {
                    difference += Int(mine[index]) - Int(theirs[index])
                    count += 1
                }
            }
            return abs(difference) / count
        }

        /// 分成 40 像素见方的小块，每一块单独看：整页一起算的话，满页的字里少一个小徽标看不出来。
        func keeps(_ other: Picture) -> Bool {
            guard width == other.width, height == other.height else { return false }
            /// 一边的每个点，到另一边旁边一个像素以内找最接近的，差多少加起来；和这一块一共有多少墨。
            func difference(_ mine: UnsafeBufferPointer<UInt8>, _ theirs: UnsafeBufferPointer<UInt8>, _ rows: Range<Int>, _ columns: Range<Int>) -> (off: Int, ink: Int) {
                var off = 0, ink = 0
                for y in rows {
                    for x in columns {
                        let value = Int(mine[y * width + x])
                        ink += 255 - value
                        var least = abs(value - Int(theirs[y * width + x]))
                        guard least > 2 else { continue }
                        least = min(least, localDifference(mine, theirs, x, y))
                        for row in max(0, y - 1)...min(height - 1, y + 1) {
                            for column in max(0, x - 1)...min(width - 1, x + 1) { least = min(least, abs(value - Int(theirs[row * width + column]))) }
                        }
                        off += least
                    }
                }
                return (off, ink)
            }
            return pixels.withUnsafeBufferPointer { mine in
                other.pixels.withUnsafeBufferPointer { theirs in
                    for top in stride(from: 0, to: height, by: 40) {
                        for left in stride(from: 0, to: width, by: 40) {
                            let rows = top..<min(height, top + 40), columns = left..<min(width, left + 40)
                            // 两边都看：少了东西和多了东西都不行。
                            let lost = difference(mine, theirs, rows, columns), added = difference(theirs, mine, rows, columns)
                            if max(lost.off, added.off) > 3_000 + max(lost.ink, added.ink) / 10 { return false }
                        }
                    }
                    return true
                }
            }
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
                            let isNear = (-1...1).contains { dy in (-1...1).contains { dx in close(index, x + dx, y + dy) } }
                            if !isNear, localDifference(mine, theirs, x, y) > 24 { different += 1 }
                        }
                    }
                }
            }
            // 真丢了内容，差别和墨迹一样多；三分之一以内都不是丢东西。
            return different <= 20 + inked / 3
        }
    }
}
