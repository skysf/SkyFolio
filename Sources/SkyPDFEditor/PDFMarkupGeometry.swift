import CoreGraphics
import Foundation
import SkyPDF

/// 拖动、缩放、放置标注时的几何规则。和界面分开：手势、按钮和键盘走同一份，自检也直接测它。
/// 单位都是页面上的点，原点在左上角（见 PDFMarkup.frame）。
public enum PDFMarkupGeometry {
    public static let minimumImageSide: CGFloat = 16
    public static let minimumTextWidth: CGFloat = 40

    /// 按文字内容和宽度重算高度。图片原样返回。
    public static func fitted(_ markup: PDFMarkup) -> PDFMarkup {
        guard case .text(let text) = markup.content else { return markup }
        var fitted = markup
        fitted.frame.size.height = PDFTextLayout.height(of: text, width: markup.frame.width)
        return fitted
    }

    /// 放得下的整个留在页面里；比页面还大的，两边都要盖住页面。两种情况都不会被拖到看不见的地方找不回来。
    public static func clamped(_ markup: PDFMarkup, in page: CGSize) -> PDFMarkup {
        func clamp(_ value: CGFloat, _ length: CGFloat, _ limit: CGFloat) -> CGFloat {
            guard value.isFinite else { return 0 }
            return min(max(value, min(0, limit - length)), max(0, limit - length))
        }
        var result = markup
        result.frame.origin.x = clamp(markup.frame.minX, markup.frame.width, page.width)
        result.frame.origin.y = clamp(markup.frame.minY, markup.frame.height, page.height)
        return result
    }

    public static func moved(_ markup: PDFMarkup, by translation: CGSize, in page: CGSize) -> PDFMarkup {
        var result = markup
        result.frame.origin.x += translation.width
        result.frame.origin.y += translation.height
        return clamped(result, in: page)
    }

    /// 图片拉右下角，等比；文字拉右边，只改宽度，高度跟着换行走。左上角不动，右边不超出页面。
    public static func resized(_ markup: PDFMarkup, by translation: CGSize, in page: CGSize) -> PDFMarkup {
        var result = markup
        let frame = markup.frame
        switch markup.content {
        case .text(let text):
            let most = max(minimumTextWidth, page.width - frame.minX)
            // 一个字都放不下的宽度没有意义，还会让高度突然变得很大。
            let least = min(most, max(minimumTextWidth, text.fontSize * 1.5))
            result.frame.size.width = min(most, max(least, frame.width + translation.width))
            result = fitted(result)
        case .image:
            guard frame.width > 0, frame.height > 0 else { return markup }
            // 沿着对角线方向的位移算倍数：横着拉、竖着拉、斜着拉都跟手。
            let growth = (translation.width * frame.width + translation.height * frame.height)
                / (frame.width * frame.width + frame.height * frame.height)
            let most = min((page.width - frame.minX) / frame.width, (page.height - frame.minY) / frame.height)
            let least = min(1, minimumImageSide / min(frame.width, frame.height))
            let scale = max(least, min(max(most, least), 1 + growth))
            result.frame.size = CGSize(width: frame.width * scale, height: frame.height * scale)
        }
        return clamped(result, in: page)
    }

    /// 新图片多大：一个像素一个点，太大就缩到放得进页面的八成、宽不过 280 点。
    static func imageSize(pixels: CGSize, page: CGSize) -> CGSize {
        let scale = min(1, 280 / pixels.width, page.width * 0.8 / pixels.width, page.height * 0.8 / pixels.height)
        return CGSize(width: pixels.width * scale, height: pixels.height * scale)
    }
}
