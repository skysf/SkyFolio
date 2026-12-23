import CoreGraphics
import Foundation
import PDFKit

/// 导出的文件读回来以后和原来的比什么。比不上就不交给用户，所以只拦真的错：丢页、转错、链接跳错、内容或标注没画上。
enum PDFExportCheck {
    /// 一项要核对的东西：文字和页码要一样，坐标差 1 点以内算一样。不能先取整再比，595.25 这种尺寸
    /// 写一次差一丁点就会取到两边去，好好的文件反而导不出来。
    struct Fact: Equatable {
        let label: String
        let numbers: [CGFloat]

        static func == (one: Fact, other: Fact) -> Bool {
            one.label == other.label && one.numbers.count == other.numbers.count
                && zip(one.numbers, other.numbers).allSatisfy { abs($0 - $1) <= 1 }
        }
    }

    /// 一页的尺寸和方向。PDFKit 写文件时会把 mediaBox 的原点挪到 (0, 0)，内容跟着挪，所以裁剪框比相对位置。
    static func boxes(_ page: PDFPage) -> Fact {
        let media = page.bounds(for: .mediaBox), crop = page.bounds(for: .cropBox)
        return Fact(label: "\(page.rotation)", numbers: [media.width, media.height, crop.minX - media.minX, crop.minY - media.minY,
                                                         crop.width, crop.height])
    }

    /// 每一页的链接和表单，再加目录：写之前内存里的，和写完读回来的，应该一样。
    static func structure(_ document: PDFDocument) -> [[Fact]] {
        var numbers: [ObjectIdentifier: Int] = [:]
        let all = (0..<document.pageCount).compactMap(document.page(at:))
        for (number, page) in all.enumerated() { numbers[ObjectIdentifier(page)] = number }
        func target(_ destination: PDFDestination?) -> String {
            destination?.page.flatMap { numbers[ObjectIdentifier($0)] }.map { "to \($0)" } ?? ""
        }
        /// 目标点在内存里已经减过原点（Job 的 redirect），这里不用再减。
        func point(_ destination: PDFDestination?) -> [CGFloat] {
            destination.map { [$0.point.x, $0.point.y].filter { $0 != kPDFDestinationUnspecifiedValue } } ?? []
        }
        var facts = all.map { page in
            let origin = page.bounds(for: .mediaBox).origin
            return page.annotations.compactMap { annotation -> Fact? in
                let place = [annotation.bounds.minX - origin.x, annotation.bounds.minY - origin.y, annotation.bounds.width, annotation.bounds.height]
                switch annotation.type {
                case "Link":
                    let destination = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination
                    return Fact(label: "link \(annotation.url?.absoluteString ?? "") \(target(destination))", numbers: place + point(destination))
                case "Widget":
                    let value = annotation.widgetStringValue ?? ""
                    return Fact(label: "field \(annotation.fieldName ?? "") \(value) \(annotation.buttonWidgetState.rawValue)", numbers: place)
                default: return nil
                }
            }
        }
        var outline: [Fact] = []
        func walk(_ item: PDFOutline, depth: Int) {
            for child in (0..<item.numberOfChildren).compactMap(item.child(at:)) {
                outline.append(Fact(label: "\(depth) \(child.label ?? "") \(target(child.destination))", numbers: point(child.destination)))
                walk(child, depth: depth + 1)
            }
        }
        if let root = document.outlineRoot { walk(root, depth: 0) }
        facts.append(outline)
        return facts
    }

    /// 重画过的页：原内容加标注直接画成像素，和导出的页比。整页比一次，每一项标注的范围再单独比一次，
    /// 不然满页的字里少了一小块，按整页的比例看不出来。
    static func looksRight(_ page: PDFPage, original: PDFPage, markups: [PDFMarkup]) -> Bool {
        guard let expected = Picture(original, markups: markups), let actual = Picture(page, markups: []) else { return false }
        let whole = CGRect(origin: .zero, size: PDFPageGeometry(original).size)
        return ([whole] + markups.map(\.frame)).allSatisfy { expected.matches(actual, in: $0) }
    }

    /// 页面内容的灰度图，长边 800 像素，不含注释。
    private struct Picture {
        let width, height: Int, scale: CGFloat
        let pixels: [UInt8]

        init?(_ page: PDFPage, markups: [PDFMarkup]) {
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
            context.concatenate(geometry.toPage.inverted())
            context.drawPDFPage(content)
            context.restoreGState()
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
            for y in Int(area.minY)..<Int(area.maxY) {
                for index in (y * width + Int(area.minX))..<(y * width + Int(area.maxX)) {
                    let mine = Int(pixels[index]), theirs = Int(other.pixels[index])
                    if min(mine, theirs) < 192 { inked += 1 }
                    if abs(mine - theirs) > 64 { different += 1 }
                }
            }
            return different <= 20 + inked / 10
        }
    }
}
