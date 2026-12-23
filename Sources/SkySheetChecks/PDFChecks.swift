import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import SkyDocs
import SkyPDF
import SkySheetMCPKit

/// PDF（方案 docs/plans/2026-12-23-pdf.md 第五节）。位置一律看像素：用 Core Graphics 自己的「按旋转和裁剪框摆正」
/// 画出导出的页，不用 SkyPDF 的换算，两边算错了同一处也看得出来。
@MainActor
func pdfChecks() {
    pdfFileChecks()
    pdfLimitChecks()
    pdfAppendChecks()
    pdfExportChecks()
    pdfFallbackChecks()
    pdfMarkupChecks()
    pdfFormChecks()
    pdfTextChecks()
    pdfDraftChecks()
    group("pdf: page ranges") {
        checkEqual(PDFPageRanges.parse("1-3, 5, 8", pageCount: 9), [0, 1, 2, 4, 7])
        checkEqual(PDFPageRanges.parse("5，1—2、2；3", pageCount: 5), [0, 1, 2, 4], "Chinese punctuation, overlaps")
        for bad in ["", " ", "0", "4", "3-1", "1,", "1-2-3", "a", "-2", "1-"] {
            checkEqual(PDFPageRanges.parse(bad, pageCount: 3), nil, bad)
        }
    }
    group("pdf: model texts mention PDF") {
        check(MCPInstructions.text.contains("PDF"), "instructions")
        for tool in [MCPToolName.openFile, .describeDocument, .readDocument, .findInDocument, .show] {
            check(tool.definition.description.contains("PDF") || tool.definition.description.contains(".pdf"), tool.rawValue)
        }
    }
}

// MARK: - 走的是哪条路

/// 从导出的文件里看得出来：在原文件后面追加的，开头和原文件一样；先去掉没选的页再追加的，开头是 PDFKit 写的，
/// 但追加的页面对象里有标注那一层的名字；重画的，或者没有标注只挑页的，都没有那个名字。
enum ExportRoute {
    case appended, trimmed, rewritten

    init(_ result: Data, from source: Data) {
        self = result.starts(with: source) ? .appended : result.range(of: Data("/SkyFolioMarkup ".utf8)) != nil ? .trimmed : .rewritten
    }
}

/// 同一份样例怎么走到三条路上：导出全部页；只导出第一页；加密的（打得开，但是读不了结构，追加不了）。
enum ExportWay: String, CaseIterable {
    case whole, onePage = "one page", locked

    var pages: [Int]? { self == .onePage ? [0] : nil }
    var route: ExportRoute { switch self { case .whole: .appended; case .onePage: .trimmed; case .locked: .rewritten } }

    /// 加密由 PDFKit 做，不用密码就能打开，不许打印和复制。连「拆分合并」也不许的，PDFKit 不让换页，加了标注就导不出来。
    func source(_ pdf: Data) -> Data {
        guard self == .locked else { return pdf }
        let options: [PDFDocumentWriteOption: Any] = [.ownerPasswordOption: "quay", .accessPermissionsOption: PDFAccessPermissions.allowsDocumentChanges.rawValue]
        return PDFDocument(data: pdf)?.dataRepresentation(options: options) ?? Data()
    }
}

// MARK: - 画出来看

/// 一页在用户眼里的样子，一个点一个像素：自检是调试版，像素再多就慢了。
struct ShownPicture {
    static let scale = 1
    let width, height: Int
    private let pixels: [UInt8]

    init?(size: CGSize, draw: (CGContext) -> Void) {
        width = Int(size.width) * Self.scale
        height = Int(size.height) * Self.scale
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(Self.scale), y: CGFloat(Self.scale))
        draw(context)
        guard let data = context.data else { return nil }
        pixels = Array(UnsafeRawBufferPointer(start: data, count: width * height * 4))
    }

    /// 裁剪框和旋转由系统的 getDrawingTransform 摆正。
    init?(_ page: PDFPage) {
        guard let content = page.pageRef else { return nil }
        let size = Self.size(content)
        self.init(size: size) { context in
            context.concatenate(content.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(content)
        }
    }

    static func size(_ content: CGPDFPage) -> CGSize {
        let crop = content.getBoxRect(.cropBox).intersection(content.getBoxRect(.mediaBox))
        return content.rotationAngle % 180 == 0 ? crop.size : CGSize(width: crop.height, height: crop.width)
    }

    /// 左上角原点、单位是点。
    func color(_ x: CGFloat, _ y: CGFloat) -> [Int] {
        let index = (Int(y * CGFloat(Self.scale)) * width + Int(x * CGFloat(Self.scale))) * 4
        return pixels[index..<(index + 3)].map(Int.init)
    }

    func isClose(_ x: CGFloat, _ y: CGFloat, _ expected: [Int]) -> Bool {
        zip(color(x, y), expected).allSatisfy { abs($0 - $1) <= 48 }
    }

    func count(in area: CGRect, where matches: (Int, Int, Int) -> Bool) -> Int {
        var count = 0
        for y in Int(area.minY)..<Int(area.maxY) {
            for x in Int(area.minX)..<Int(area.maxX) {
                let shade = color(CGFloat(x), CGFloat(y))
                if matches(shade[0], shade[1], shade[2]) { count += 1 }
            }
        }
        return count
    }

    /// 某种颜色的墨迹占的范围，左上角原点、单位是点。
    func bounds(where matches: (Int, Int, Int) -> Bool) -> CGRect {
        var left = width, right = -1, top = height, bottom = -1
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                guard matches(Int(pixels[index]), Int(pixels[index + 1]), Int(pixels[index + 2])) else { continue }
                left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y)
            }
        }
        let scale = CGFloat(Self.scale)
        return right < 0 ? .null : CGRect(x: CGFloat(left) / scale, y: CGFloat(top) / scale,
                                          width: CGFloat(right - left + 1) / scale, height: CGFloat(bottom - top + 1) / scale)
    }

    /// 两张图有多少像素对不上。字的边缘差半个像素很正常，所以在对面上下左右一个像素以内找得到相近的颜色就算对上；
    /// 真的少了、多了或挪了位置，还是会数出来。
    func differences(from other: ShownPicture, outside hole: CGRect = .null) -> Int {
        guard width == other.width, height == other.height else { return .max }
        let scale = CGFloat(Self.scale)
        func close(_ index: Int, _ x: Int, _ y: Int, in theirs: ShownPicture) -> Bool {
            guard x >= 0, y >= 0, x < width, y < height else { return false }
            let there = (y * width + x) * 4
            return (0..<3).allSatisfy { abs(Int(pixels[index + $0]) - Int(theirs.pixels[there + $0])) <= 64 }
        }
        var count = 0
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                // 绝大多数像素两边一样，先放过去：自检是调试版，逐个细看太慢。
                if pixels[index] == other.pixels[index], pixels[index + 1] == other.pixels[index + 1], pixels[index + 2] == other.pixels[index + 2] { continue }
                if hole.contains(CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)) { continue }
                if close(index, x, y, in: other) { continue }
                if !(-1...1).contains(where: { dy in (-1...1).contains { dx in close(index, x + dx, y + dy, in: other) } }) { count += 1 }
            }
        }
        return count
    }
}

/// 四个角四种颜色的图：左上红、右上绿、左下蓝，右下按参数是黄色或透明。能看出转错、翻错和丢透明。
/// turned 是要写进 EXIF 的方向；像素按那个方向反着存，摆正以后总是上面说的样子。
func cornerImage(type: String, orientation: UInt32 = 1, transparent: Bool = false, width: Int = 80, height: Int = 40) -> Data {
    let red = [255, 0, 0, 255], green = [0, 200, 0, 255], blue = [0, 0, 255, 255], last = transparent ? [0, 0, 0, 0] : [255, 220, 0, 255]
    let sideways = orientation >= 5
    let columns = sideways ? height : width, rows = sideways ? width : height
    var pixels: [UInt8] = []
    for row in 0..<rows {
        for column in 0..<columns {
            // EXIF 的定义：存着的第 0 行、第 0 列分别是看到的哪条边。
            let u = Double(column) / Double(columns), v = Double(row) / Double(rows)
            let (x, y): (Double, Double) = switch orientation {
            case 2: (1 - u, v)
            case 3: (1 - u, 1 - v)
            case 4: (u, 1 - v)
            case 5: (v, u)
            case 6: (1 - v, u)
            case 7: (1 - v, 1 - u)
            case 8: (v, 1 - u)
            default: (u, v)
            }
            let color = y < 0.5 ? (x < 0.5 ? red : green) : (x < 0.5 ? blue : last)
            pixels += color.map(UInt8.init)
        }
    }
    let image = CGImage(width: columns, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: columns * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                        provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation, kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
    CGImageDestinationFinalize(destination)
    return output as Data
}
