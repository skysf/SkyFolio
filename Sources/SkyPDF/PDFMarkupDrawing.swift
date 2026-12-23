import CoreGraphics
import Foundation
import ImageIO

/// 用户加的图片，按 EXIF 方向摆正。像素不重画，方向只放进坐标变换里：JPEG 进 PDF 时还是原来那份压缩数据。
public struct PDFMarkupImage {
    private let image: CGImage
    private let orientation: CGImagePropertyOrientation
    /// 摆正以后的像素尺寸，算宽高比用它。
    public let size: CGSize

    public init?(_ data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let raw = properties?[kCGImagePropertyOrientation] as? UInt32
        self.image = image
        orientation = raw.flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        let sideways: Set<CGImagePropertyOrientation> = [.left, .leftMirrored, .right, .rightMirrored]
        size = sideways.contains(orientation) ? CGSize(width: image.height, height: image.width)
            : CGSize(width: image.width, height: image.height)
    }

    /// 在左上角原点、y 向下的坐标里画，铺满 frame。
    public func draw(in frame: CGRect, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        // 先换成左下角原点的单位方格，再按 EXIF 方向转或翻。
        context.translateBy(x: frame.minX, y: frame.maxY)
        context.scaleBy(x: frame.width, y: -frame.height)
        context.concatenate(turn)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// 导出前换成适合放进 PDF 的字节，方向照样带着。解不开、或者去不掉拍摄地点时返回 nil，不能把带地点的原图交出去。
    ///
    /// - JPEG 会连同 EXIF 整份嵌进 PDF。拍摄地点、相机这些不该跟着导出的文件发给别人，所以去掉；像素不重新压缩，
    ///   这一步做不成才重新编码。
    /// - PDF 里没有 HEIC 这种压缩，系统会改成无损存：一张 3.6 MB 的照片让文件大 18 MB，换成高质量 JPEG 是 4 MB（2026-12-24 实测）。
    /// - PNG 这类系统只取像素，照片信息本来就进不去，原样返回；带透明的 HEIC 也是。
    static func forExport(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source) as String?,
              let photo = PDFMarkupImage(data) else { return nil }
        if type == "public.jpeg" { return photo.withoutDetails(source) ?? photo.encodedAsJPEG() }
        guard ["public.heic", "public.heif", "public.heics", "public.avif", "public.jpeg-2000"].contains(type),
              [.none, .noneSkipFirst, .noneSkipLast].contains(photo.image.alphaInfo) else { return data }
        return photo.encodedAsJPEG() ?? data
    }

    /// 照片信息整个换成只有方向的一份，像素照抄。系统另有「只去掉位置」的选项，但方向会跟着丢；两个选项一起给，位置又留下了。
    private func withoutDetails(_ source: CGImageSource) -> Data? {
        let output = NSMutableData(), details = CGImageMetadataCreateMutable()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil),
              CGImageMetadataSetValueMatchingImageProperty(details, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFOrientation,
                                                           orientation.rawValue as CFNumber),
              CGImageDestinationCopyImageSource(destination, source, [
                  kCGImageDestinationMetadata: details, kCGImageDestinationMergeMetadata: false
              ] as CFDictionary, nil) else { return nil }
        // 说做成了也看一眼。
        guard let copy = CGImageSourceCreateWithData(output as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(copy, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyGPSDictionary] == nil else { return nil }
        return output as Data
    }

    private func encodedAsJPEG() -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: orientation.rawValue, kCGImageDestinationLossyCompressionQuality: 0.9
        ] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// 单位方格里，存着的图转到该有的样子。
    private var turn: CGAffineTransform {
        switch orientation {
        case .up: .identity
        case .upMirrored: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 1, ty: 0)
        case .down: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 1, ty: 1)
        case .downMirrored: CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1)
        case .leftMirrored: CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 1, ty: 1)
        case .right: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1)
        case .rightMirrored: CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .left: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1, ty: 0)
        }
    }
}

extension PDFMarkup {
    /// 在用户看到的页面坐标里（左上角原点、y 向下、单位是点）画这一项，屏幕和导出同一段代码。图片解不开时返回 false。
    @discardableResult
    public func draw(in context: CGContext) -> Bool {
        switch content {
        case .text(let text): PDFTextLayout.draw(text, in: frame, context: context)
        case .image(let data):
            guard let image = PDFMarkupImage(data) else { return false }
            image.draw(in: frame, context: context)
        }
        return true
    }

    /// 空文字框画不出东西，导出时当它不存在，那一页就能原样保留。
    var isVisible: Bool {
        guard case .text(let text) = content else { return true }
        return !text.string.allSatisfy(\.isWhitespace)
    }
}
