import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 一张要放进文件的图：Office 认得的格式照原字节放进去，别的（HEIC、WebP）由界面那边先转好。
public struct RichPicture: Sendable {
    public let data: Data
    public let type: String
    public let pathExtension: String
    /// EMU（一英寸 914400）。
    public let width: Int
    public let height: Int

    public init?(_ data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let identifier = CGImageSourceGetType(source) as String?,
              let kind = [UTType.png: ("image/png", "png"), .jpeg: ("image/jpeg", "jpeg"), .gif: ("image/gif", "gif"),
                          .bmp: ("image/bmp", "bmp"), .tiff: ("image/tiff", "tiff")][UTType(identifier) ?? .data],
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int, let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...1_000_000).contains(pixelWidth), (1...1_000_000).contains(pixelHeight) else { return nil }
        self.data = data
        (type, pathExtension) = kind
        let dpi = min(1_200, max(72, properties[kCGImagePropertyDPIWidth] as? Double ?? 96))
        // 手机拍的照片像素是躺着存的，另记着要转多少。
        let isTurned = (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let size = (Int(Double(pixelWidth) / dpi * 914_400), Int(Double(pixelHeight) / dpi * 914_400))
        (width, height) = isTurned ? (size.1, size.0) : size
    }

    /// 缩到放得下，不放大。
    public func fitted(width limit: Int, height heightLimit: Int = .max) -> (width: Int, height: Int) {
        let scale = min(1, Double(limit) / Double(width), Double(heightLimit) / Double(height))
        return (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
    }
}
