import CoreGraphics
import CoreText
import Foundation

/// 文字框怎么换行只有这一份算法：屏幕显示、草稿里的高度和导出都用它，看到的换行就是导出的换行。
public enum PDFTextLayout {
    /// 单位是点，按 100% 缩放。
    public static func height(of text: PDFMarkupText, width: CGFloat) -> CGFloat {
        ceil(text.fontSize * 1.3) // 契约占位：核心那一路实现。
    }

    /// 在左上角原点、y 向下的坐标里画。调用前由调用方设好缩放。
    public static func draw(_ text: PDFMarkupText, in frame: CGRect, context: CGContext) {
        // 契约占位：核心那一路实现。
    }
}
