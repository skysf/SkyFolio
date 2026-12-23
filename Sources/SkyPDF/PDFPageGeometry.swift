import CoreGraphics
import PDFKit

/// 用户看到的页面（裁剪框、已经转正、左上角原点、y 向下）和 PDF 页面坐标之间的换算，只有这一份。
/// 裁剪框和旋转都以 PDFKit 的说法为准，它也是界面显示页面用的那一套：
/// 裁剪框超出 mediaBox 时取交集，/Rotate 写成 -90、450 时换成 270、90。
public struct PDFPageGeometry: Equatable, Sendable {
    /// 用户看到的页面多大，单位是点。标注的 frame 就在 (0, 0) 到这个尺寸之间。
    public let size: CGSize
    /// 用户看到的坐标 → PDF 页面坐标。
    public let toPage: CGAffineTransform

    public init(_ page: PDFPage) {
        let crop = page.bounds(for: .cropBox)
        let turned = page.rotation % 180 != 0
        size = turned ? CGSize(width: crop.height, height: crop.width) : crop.size
        // transform(for:) 给的是「页面坐标 → 转正以后、左下角原点」；先翻 y 轴，再反着走回去。
        toPage = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height)
            .concatenating(page.transform(for: .cropBox).inverted())
    }

    public func pageRect(_ shown: CGRect) -> CGRect { shown.applying(toPage) }
    public func shownRect(_ page: CGRect) -> CGRect { page.applying(toPage.inverted()) }
}
