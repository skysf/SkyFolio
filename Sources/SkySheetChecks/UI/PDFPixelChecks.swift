import AppKit
import PDFKit
import SkyPDF
import SkyPDFEditor

/// 屏幕上看到的和导出后的一致：同一份标注，一边从离屏窗口里拍，一边把导出的 PDF 重新画出来，
/// 逐行比文字的位置和宽度（也就是换行），再比图片四角的颜色。页面有旋转、有裁剪框、大小不一。
@MainActor
func pdfPixelChecks() async {
    Checks.currentGroup = "pdf: the canvas matches the exported page"
    do {
        let source = try PDFSamples.turned()
        guard let original = PDFDocument(data: source) else { return fail("sample does not open") }
        // 洋红只有标注用，和页面自己的黑字分得开。
        let ink = PDFMarkupColor(red: 1, green: 0, blue: 1)
        let words = "The quick harbor pilot boards at 06:45, unless fog holds her off the northern breakwater again."
        let mixed = "潮汐表每天更新两次，靠泊前请先核对。Berth 12 仍在维修，改停 Berth 9。\n第二段 second paragraph"
        var markups: [PDFMarkup] = []
        for page in 0..<original.pageCount {
            markups.append(PDFMarkupGeometry.fitted(PDFMarkup(page: page, frame: CGRect(x: 40.5, y: 60.25, width: 170, height: 0),
                                                              content: .text(PDFMarkupText(string: words, fontSize: 17, color: ink)))))
            markups.append(PDFMarkupGeometry.fitted(PDFMarkup(page: page, frame: CGRect(x: 230, y: 220, width: 150, height: 0),
                                                              content: .text(PDFMarkupText(string: mixed, fontSize: 13, color: ink)))))
            // 每页一个拍摄方向：手机照片常常是躺着存、靠方向标记转正的。
            markups.append(PDFMarkup(page: page, frame: CGRect(x: 60, y: 330, width: 120, height: 60),
                                     content: .image(try PDFSamples.image(width: page % 2 == 0 ? 400 : 200, height: page % 2 == 0 ? 200 : 400,
                                                                          orientation: page % 2 == 0 ? 1 : 6))))
        }
        guard let exported = PDFDocument(data: try PDFExporter.export(source, markups: markups)) else { return fail("the export does not open") }
        checkEqual(exported.pageCount, original.pageCount)

        let session = try PDFEditSession(bytes: source, markups: markups, undoManager: nil)
        checkEqual(session.markups, markups, "sample markups are all on their pages")
        let stage = PDFStage(session, size: NSSize(width: 1100, height: 1000))
        await stage.settle()
        for zoom in [CGFloat(1), 1.5625] {
            stage.canvas.actualSize()
            if zoom > 1 { stage.canvas.zoomIn(); stage.canvas.zoomIn() }
            for page in session.pageSizes.indices {
                session.page = page
                await stage.settleDrawn()
                guard let screen = stage.picture(ofPage: page), let paper = exported.page(at: page).flatMap({ Raster(page: $0, scale: screen.scale) }) else {
                    fail("page \(page + 1) could not be drawn")
                    continue
                }
                let name = "page \(page + 1) at \(Int(zoom * 100))%"
                for markup in markups where markup.page == page {
                    switch markup.content {
                    case .text:
                        let shown = screen.lines(in: markup.frame), printed = paper.lines(in: markup.frame)
                        check(shown.count > 2, "\(name): the text wraps (\(shown.count) lines)")
                        checkEqual(shown.count, printed.count, "\(name): same line breaks")
                        // 差一个点以内：两边的字体描边、对齐到像素的方式不同。
                        for (index, pair) in zip(shown, printed).enumerated() {
                            let off = max(abs(pair.0.minX - pair.1.minX), abs(pair.0.maxX - pair.1.maxX), abs(pair.0.minY - pair.1.minY), abs(pair.0.maxY - pair.1.maxY))
                            check(off <= 1.01, "\(name): line \(index + 1) is \(off) pt off, screen \(pair.0) export \(pair.1)")
                        }
                    case .image:
                        for corner in [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.9, y: 0.1), CGPoint(x: 0.1, y: 0.9), CGPoint(x: 0.9, y: 0.9)] {
                            let point = CGPoint(x: markup.frame.minX + markup.frame.width * corner.x, y: markup.frame.minY + markup.frame.height * corner.y)
                            let shown = screen.color(at: point), printed = paper.color(at: point)
                            check(zip(shown, printed).allSatisfy { abs($0 - $1) < 24 }, "\(name): image corner \(corner) is \(shown) on screen, \(printed) in the export")
                        }
                    }
                }
            }
        }
        // 不加标注时，画布上的页面就是原来那一页：旋转和裁剪框都对。
        let bare = try PDFEditSession(bytes: source, undoManager: nil)
        let bareStage = PDFStage(bare, size: NSSize(width: 1100, height: 1000))
        await bareStage.settle()
        bareStage.canvas.actualSize()
        for page in bare.pageSizes.indices {
            bare.page = page
            await bareStage.settleDrawn()
            guard let screen = bareStage.picture(ofPage: page), let paper = original.page(at: page).flatMap({ Raster(page: $0, scale: screen.scale) }) else {
                fail("page \(page + 1) could not be drawn")
                continue
            }
            let whole = CGRect(origin: .zero, size: bare.pageSizes[page]).insetBy(dx: 2, dy: 2)
            check(paper.ink(in: whole) > 0.004, "page \(page + 1) has something to compare")
            let difference = screen.difference(from: paper, in: whole)
            check(difference < 0.004, "page \(page + 1) looks like the original (\(difference) of the pixels differ)")
        }
    } catch { fail("unexpected error: \(error)") }
}

/// 一页的位图，按页面坐标（左上角原点，点）取像素。
struct Raster {
    let scale: CGFloat
    private let width: Int, height: Int
    private var bytes: [UInt8]

    init?(_ image: CGImage, scale: CGFloat) {
        self.scale = scale
        (width, height) = (image.width, image.height)
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        let size = CGSize(width: width, height: height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = Self.context(buffer.baseAddress, size) else { return false }
            context.draw(image, in: CGRect(origin: .zero, size: size))
            return true
        }
        guard drawn else { return nil }
    }

    init?(page: PDFPage, scale: CGFloat) {
        let size = PDFPageGeometry(page).size
        guard let context = Self.context(nil, CGSize(width: size.width * scale, height: size.height * scale)) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { return nil }
        self.init(image, scale: scale)
    }

    private static func context(_ data: UnsafeMutableRawPointer?, _ size: CGSize) -> CGContext? {
        CGContext(data: data, width: Int(size.width.rounded()), height: Int(size.height.rounded()), bitsPerComponent: 8,
                  bytesPerRow: Int(size.width.rounded()) * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private func pixel(_ x: Int, _ y: Int) -> [Int] {
        guard x >= 0, y >= 0, x < width, y < height else { return [255, 255, 255] }
        let index = (y * width + x) * 4
        return [Int(bytes[index]), Int(bytes[index + 1]), Int(bytes[index + 2])]
    }

    func color(at point: CGPoint) -> [Int] { pixel(Int(point.x * scale), Int(point.y * scale)) }

    /// 洋红字的每一行占的位置（点）。行与行之间有空白就分开。
    func lines(in frame: CGRect) -> [CGRect] {
        let area = frame.insetBy(dx: -8, dy: -4)
        let columns = Int(area.minX * scale)..<Int(area.maxX * scale), rows = Int(area.minY * scale)..<Int(area.maxY * scale)
        var lines: [CGRect] = []
        var open: (top: Int, left: Int, right: Int)?
        for row in rows {
            let inked = columns.filter { x in
                let color = pixel(x, row)
                return color[1] * 2 < min(color[0], color[2])
            }
            if let first = inked.first, let last = inked.last {
                open = open.map { ($0.top, min($0.left, first), max($0.right, last)) } ?? (row, first, last)
            } else if let line = open {
                lines.append(CGRect(x: CGFloat(line.left) / scale, y: CGFloat(line.top) / scale,
                                    width: CGFloat(line.right - line.left) / scale, height: CGFloat(row - line.top) / scale))
                open = nil
            }
        }
        // 「i」的点、「：」这类会把一行切成几条薄片，和相邻的并回去。
        return lines.reduce(into: []) { merged, line in
            if let last = merged.last, line.minY - last.maxY < 1.5 || last.height < 3 { merged[merged.count - 1] = last.union(line) }
            else { merged.append(line) }
        }
    }

    /// 深色像素的比例。
    func ink(in area: CGRect) -> Double {
        var dark = 0, total = 0
        for y in Int(area.minY * scale)..<Int(area.maxY * scale) {
            for x in Int(area.minX * scale)..<Int(area.maxX * scale) {
                total += 1
                if pixel(x, y).reduce(0, +) < 380 { dark += 1 }
            }
        }
        return Double(dark) / Double(max(total, 1))
    }

    func difference(from other: Raster, in area: CGRect) -> Double {
        var different = 0, total = 0
        for y in Int(area.minY * scale)..<Int(area.maxY * scale) {
            for x in Int(area.minX * scale)..<Int(area.maxX * scale) {
                total += 1
                if zip(pixel(x, y), other.pixel(x, y)).contains(where: { abs($0 - $1) > 90 }) { different += 1 }
            }
        }
        return Double(different) / Double(max(total, 1))
    }
}
