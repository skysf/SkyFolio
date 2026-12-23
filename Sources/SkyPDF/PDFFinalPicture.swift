import CoreGraphics
import PDFKit

/// 导出的页最后看起来的样子：连所有注释一起画。标注单独画对了不算数，几条注释合起来、别的标注挪了先后，都能把它盖住。
/// 两条路写完都拿它看一遍。
struct PDFFinalPicture {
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
            // 见 PDFExportCheck.Picture：不写明的话，PDFKit 重写过的图缩小以后不一样。
            context.interpolationQuality = .low
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            body(context)
            return true
        }
    }

    /// 每一项标注都看得见，先后也对。original 是原来的页，result 是导出的页。
    /// 该是什么样：原来的页连注释一起，上面按先后画标注，就是用户在屏幕上看到的。拿掉一项，变了的那些像素就是这一项露出来的
    /// 部分；导出的页在这些地方要更像「有它」，而不是「没有它」。
    static func shows(_ markups: [PDFMarkup], on result: PDFPage, original: PDFPage) -> Bool {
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

    private func shows(_ expected: PDFFinalPicture, ratherThan without: PDFFinalPicture, in area: CGRect) -> Bool {
        let paper = CGRect(x: 0, y: 0, width: width, height: height)
        let region = area.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.intersection(paper)
        guard !region.isNull, !region.isEmpty else { return true }
        var ink = 0, missing = 0
        for y in Int(region.minY)..<Int(region.maxY) {
            for x in Int(region.minX)..<Int(region.maxX) {
                let index = (y * width + x) * 4, change = Self.distance(expected.pixels, index, without.pixels, index)
                guard change > 90 else { continue }
                ink += 1
                let off = Self.distance(pixels, index, expected.pixels, index)
                if off <= Self.distance(pixels, index, without.pixels, index) { continue }
                // 小字存进 PDF 再画，边缘会差半个像素：旁边有这一项的颜色、而没有它时没有，也算。
                if !hasNeighbor(x, y, like: expected, index, unlike: without) { missing += 1 }
            }
        }
        // 栏里的字和勾画在标注上面，小图标允许盖住一半，都会压住一些。
        return ink < 12 || Double(missing) <= Double(ink) * 0.7
    }

    private func hasNeighbor(_ x: Int, _ y: Int, like expected: PDFFinalPicture, _ index: Int, unlike without: PDFFinalPicture) -> Bool {
        for dy in -1...1 {
            for dx in -1...1 {
                let column = x + dx, row = y + dy
                guard column >= 0, row >= 0, column < width, row < height else { continue }
                let there = (row * width + column) * 4
                if Self.distance(pixels, there, expected.pixels, index) <= 96, Self.distance(without.pixels, there, expected.pixels, index) > 96 { return true }
            }
        }
        return false
    }

    /// 两个像素差多少，三种颜色加起来。
    private static func distance(_ one: [UInt8], _ a: Int, _ other: [UInt8], _ b: Int) -> Int {
        abs(Int(one[a]) - Int(other[b])) + abs(Int(one[a + 1]) - Int(other[b + 1])) + abs(Int(one[a + 2]) - Int(other[b + 2]))
    }
}
