import Foundation
import ImageIO
import SkyDocs
import UniformTypeIdentifiers

/// 用户挑的图片放进文档之前：Word、PowerPoint 认得的照原字节，HEIC、WebP 这些转成 JPEG 或 PNG。
public enum EditorPicture {
    public static func data(contentsOf url: URL) -> Data? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return (try? DocumentBytes.read(url, limit: 64 * 1024 * 1024)).flatMap(prepared)
    }

    public static func prepared(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = (CGImageSourceGetType(source) as String?).flatMap({ UTType($0) }) else { return nil }
        if [UTType.png, .jpeg, .gif, .bmp, .tiff].contains(type) { return data }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 4_096]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, (isOpaque ? UTType.jpeg : .png).identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
