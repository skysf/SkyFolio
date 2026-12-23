import CoreGraphics
import PDFKit

/// 导出的页最后看起来的样子：连所有注释一起画。标注单独画对了不算数，几条注释合起来、别的标注挪了先后，都能把它盖住。
/// 两条路写完都拿它看一遍。
package struct PDFFinalPicture {
    private let scale: CGFloat
    private let width, height: Int
    private var pixels: [UInt8]

    /// 一页连注释一起画，长边 800 像素。like 是要和它比的那张，照它的大小画。
    init?(_ page: PDFPage, like other: PDFFinalPicture? = nil) {
        let size = PDFPageGeometry(page).size
        scale = other?.scale ?? 800 / max(size.width, size.height, 1)
        width = other?.width ?? max(1, Int(size.width * scale))
        height = other?.height ?? max(1, Int(size.height * scale))
        pixels = [UInt8](repeating: 255, count: width * height * 4)
        guard draw({ context in
            // PDFKit 自己按裁剪框和旋转摆正，只差把 y 轴翻回去。
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            page.draw(with: .cropBox, to: context)
        }) else { return nil }
    }

    /// 在现在的样子上接着画，用的是用户看到的坐标。
    private mutating func draw(_ body: (CGContext) -> Void) -> Bool {
        let width = width, height = height, scale = scale
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            // 见 PDFExportCheck.Picture：两边缩小图片的办法要一样。
            context.interpolationQuality = .high
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            body(context)
            return true
        }
    }

    /// 每一项标注都看得见，先后也对。original 是原来的页，result 是导出的页。
    /// 该是什么样：原来的页连注释一起，上面按先后画标注，就是用户在屏幕上看到的。拿掉一项，画面变了多少，就是这一项的分量；
    /// 导出的页里要有其中的大部分。
    package static func shows(_ markups: [PDFMarkup], on result: PDFPage, original: PDFPage) -> Bool {
        guard let base = PDFFinalPicture(original), let actual = PDFFinalPicture(result, like: base) else { return false }
        var expected = base
        guard expected.draw({ context in for markup in markups { markup.draw(in: context) } }) else { return false }
        return markups.indices.allSatisfy { index in
            var without = base
            let area = markups[index].frame, others = markups.indices.filter { $0 != index && markups[$0].frame.insetBy(dx: -4, dy: -4).intersects(area) }
            guard without.draw({ context in
                context.clip(to: area)
                for other in others { markups[other].draw(in: context) }
            }) else { return false }
            return actual.shows(expected, ratherThan: without, in: area)
        }
    }

    /// 从「没有它」到「有它」，画面往哪边变、变多少，导出的页走了几成。按 4 × 4 的小块比平均值：小字的边缘差半个像素、
    /// 细密的花纹缩小以后黑白点挪了位置，平均下来都一样；颜色和底色差得再少，也是同一个比例。
    private func shows(_ expected: PDFFinalPicture, ratherThan without: PDFFinalPicture, in area: CGRect) -> Bool {
        let region = area.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !region.isNull, !region.isEmpty else { return true }
        let rows = Int(region.minY)..<Int(region.maxY), columns = Int(region.minX)..<Int(region.maxX)
        var whole = 0.0, reached = 0.0, change = 0
        for top in stride(from: rows.lowerBound, to: rows.upperBound, by: 4) {
            for left in stride(from: columns.lowerBound, to: columns.upperBound, by: 4) {
                let block = (top..<min(top + 4, rows.upperBound), left..<min(left + 4, columns.upperBound))
                let before = without.sum(block.0, block.1), after = expected.sum(block.0, block.1), now = sum(block.0, block.1)
                for color in 0..<3 {
                    let wanted = after[color] - before[color], got = now[color] - before[color]
                    whole += Double(wanted * wanted)
                    reached += Double(wanted * got)
                    change += abs(wanted)
                }
            }
        }
        // 变得太少的，屏幕上也看不出来，没法比。栏里的字和勾画在标注上面，小图标允许盖住一半，都会压住一些。
        return change < 600 || reached >= whole * 0.35
    }

    /// 一小块里三种颜色各自加起来。
    private func sum(_ rows: Range<Int>, _ columns: Range<Int>) -> SIMD4<Int> {
        var total = SIMD4<Int>(repeating: 0)
        for y in rows {
            for x in columns {
                let index = (y * width + x) * 4
                total[0] += Int(pixels[index])
                total[1] += Int(pixels[index + 1])
                total[2] += Int(pixels[index + 2])
            }
        }
        return total
    }
}
