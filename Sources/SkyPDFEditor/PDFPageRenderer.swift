import CoreGraphics
import Foundation
import ImageIO
import PDFKit

/// 页面图片的一块。整页按屏幕像素画，放大以后切成小块，只画看得见的：
/// 一张 A0 图纸放大到 400% 整页要几个 GB，切开以后内存只和屏幕大小有关。
struct PDFTile: Hashable, Sendable {
    /// 单块最多这么多像素见方（16 MB）。普通页面在常用缩放下只有一到四块，不用把同一页反复画很多遍。
    static let side: CGFloat = 2048

    let page: Int
    /// 每个点多少像素。
    let scale: CGFloat
    /// 在页面里的位置，单位是像素。
    let pixels: CGRect

    /// 在页面里的位置，单位是点。
    var frame: CGRect {
        CGRect(x: pixels.minX / scale, y: pixels.minY / scale, width: pixels.width / scale, height: pixels.height / scale)
    }

    /// 整页一张小图：缩略图，也垫在清晰的瓦片下面，滚得快、刚放大时先看它。
    static func whole(_ page: Int, size: CGSize) -> PDFTile {
        let scale = 640 / max(size.width, size.height, 1)
        return PDFTile(page: page, scale: scale, pixels: CGRect(x: 0, y: 0, width: max(1, (size.width * scale).rounded(.up)),
                                                                height: max(1, (size.height * scale).rounded(.up))))
    }

    static func covering(_ area: CGRect, of page: Int, size: CGSize, scale: CGFloat) -> [PDFTile] {
        let full = CGSize(width: max(1, (size.width * scale).rounded(.up)), height: max(1, (size.height * scale).rounded(.up)))
        func range(_ low: CGFloat, _ high: CGFloat, _ length: CGFloat) -> ClosedRange<Int> {
            let last = max(0, Int((length / side).rounded(.up)) - 1)
            let first = min(last, max(0, Int(low * scale / side)))
            return first...max(first, min(last, Int(high * scale / side)))
        }
        return range(area.minY, area.maxY, full.height).flatMap { row in
            range(area.minX, area.maxX, full.width).map { column in
                let x = CGFloat(column) * side, y = CGFloat(row) * side
                return PDFTile(page: page, scale: scale,
                               pixels: CGRect(x: x, y: y, width: min(side, full.width - x), height: min(side, full.height - y)))
            }
        }
    }
}

/// 按内存大小设上限的图片缓存。NSCache 自己线程安全，系统内存吃紧时也会清它。
final class PDFRasterCache<Key: Hashable>: @unchecked Sendable {
    private final class Name: NSObject {
        let key: Key
        init(_ key: Key) { self.key = key }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? Name)?.key == key }
    }
    private final class Raster { let image: CGImage; init(_ image: CGImage) { self.image = image } }
    private let images = NSCache<Name, Raster>()

    init(megabytes: Int) { images.totalCostLimit = megabytes * 1024 * 1024 }

    subscript(key: Key) -> CGImage? {
        get { images.object(forKey: Name(key))?.image }
        set {
            guard let newValue else { return images.removeObject(forKey: Name(key)) }
            images.setObject(Raster(newValue), forKey: Name(key), cost: newValue.bytesPerRow * newValue.height)
        }
    }
}

/// 在后台把页面画成图片，一次一张。滚过去的页面还没轮到就取消，不会排成长队。
actor PDFPageRenderer {
    /// PDFKit 没说 PDFDocument 能跨线程用。会话在主线程上建好、读完页面大小以后就不再碰它，
    /// 之后只有这个 actor 用，同一时刻只有一个线程。
    struct Source: @unchecked Sendable { let document: PDFDocument }

    private let source: Source
    private let pageSizes: [CGSize]
    #if os(iOS)
    private nonisolated let sharp = PDFRasterCache<PDFTile>(megabytes: 96)
    #else
    private nonisolated let sharp = PDFRasterCache<PDFTile>(megabytes: 192)
    #endif
    /// 小图单独放：一页一两 MB，和大块混在一起的话，放大看几眼缩略图就全被挤掉。
    private nonisolated let small = PDFRasterCache<Int>(megabytes: 48)

    init(source: Source, pageSizes: [CGSize]) {
        self.source = source
        self.pageSizes = pageSizes
    }

    nonisolated func cached(_ tile: PDFTile) -> CGImage? { sharp[tile] }
    nonisolated func cachedPage(_ page: Int) -> CGImage? { small[page] }

    func image(_ tile: PDFTile) -> CGImage? {
        if let ready = sharp[tile] { return ready }
        guard let image = draw(tile) else { return nil }
        sharp[tile] = image
        return image
    }

    func page(_ page: Int) -> CGImage? {
        if let ready = small[page] { return ready }
        guard let image = draw(.whole(page, size: pageSizes[page])) else { return nil }
        small[page] = image
        return image
    }

    private func draw(_ tile: PDFTile) -> CGImage? {
        guard !Task.isCancelled, let page = source.document.page(at: tile.page) else { return nil }
        return autoreleasepool {
            guard let context = CGContext(data: nil, width: Int(tile.pixels.width), height: Int(tile.pixels.height), bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return nil }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(origin: .zero, size: tile.pixels.size))
            // 位图的原点在左下角，瓦片的位置从左上角算。
            context.translateBy(x: -tile.pixels.minX, y: tile.pixels.maxY - pageSizes[tile.page].height * tile.scale)
            context.scaleBy(x: tile.scale, y: tile.scale)
            context.interpolationQuality = .high
            page.draw(with: .cropBox, to: context)
            return context.makeImage()
        }
    }
}

/// 标注里的图片。显示用缩小过的一份：手机拍的一张照片整张解开要几十 MB。
actor PDFImageCache {
    /// 同一个 id 的图片内容不会变，可以放心按 id 存。
    private nonisolated let images = PDFRasterCache<UUID>(megabytes: 64)

    nonisolated func cached(_ id: UUID) -> CGImage? { images[id] }

    func image(_ id: UUID, data: Data) -> CGImage? {
        if let ready = images[id] { return ready }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048,
                                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        images[id] = image
        return image
    }

    /// 按拍摄方向转正以后的像素大小。读不出来就不是图片。
    nonisolated static func pixelSize(_ data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? CGFloat, let height = info[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else { return nil }
        let turned = (info[kCGImagePropertyOrientation] as? Int ?? 1) > 4
        return turned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }
}
