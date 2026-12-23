import CoreGraphics
import Foundation

/// 用户加在 PDF 页面上的一项内容。原 PDF 永远不改，这些只存在本机草稿里，导出时才画进新文件。
/// 叫 Markup 是为了和两个已有的名字分开：PDFKit 的 PDFAnnotation（文件里自带的注释），
/// SkyDocs 的 DocumentAnnotation（Word 的脚注、批注）。
public struct PDFMarkup: Identifiable, Codable, Equatable, Sendable {
    public enum Content: Codable, Equatable, Sendable {
        case text(PDFMarkupText)
        /// 图片文件的原始字节（PNG、JPEG、HEIC 等），不重新压缩。
        case image(Data)
    }

    public let id: UUID
    /// 从 0 开始的页码。
    public var page: Int
    /// 坐标按用户看到的页面算：裁剪框、已经转正，原点在左上角，y 向下，单位是点。
    /// 屏幕显示直接乘缩放倍数，换成 PDF 自己的坐标只在导出时做一次（PDFPageGeometry）。
    /// 文字框的高度由内容和宽度算出（PDFTextLayout），这里存的是最近一次算出的值。
    public var frame: CGRect
    public var content: Content

    public init(id: UUID = UUID(), page: Int, frame: CGRect, content: Content) {
        self.id = id
        self.page = page
        self.frame = frame
        self.content = content
    }
}

public struct PDFMarkupText: Codable, Equatable, Sendable {
    public static let fontSizes: ClosedRange<CGFloat> = 8...120

    public var string: String
    public var fontSize: CGFloat
    public var color: PDFMarkupColor

    public init(string: String, fontSize: CGFloat = 18, color: PDFMarkupColor = .black) {
        self.string = string
        self.fontSize = fontSize
        self.color = color
    }
}

/// sRGB 分量。不存 NSColor、UIColor，草稿和导出在三端才是同一份。
public struct PDFMarkupColor: Codable, Equatable, Sendable {
    public static let black = PDFMarkupColor(red: 0, green: 0, blue: 0)

    public var red, green, blue, alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
}
