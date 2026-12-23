import CoreGraphics
import PDFKit

/// 会把标注遮住的注释。阅读器总把注释画在页面内容上面，标注导出后是页面内容；表单栏常有不透明的底色，
/// 用户在栏上加的字屏幕上看得见，导出后却整个不见了（2026-12-24 实测）。只处理真的遮得住的，透明的一概不动。
///
/// - 表单栏：底色和边框画进页面、垫在标注下面，栏本身换成透明底留在原处，值还在，也还能填。
/// - 文本注释（FreeText）和图章：照原样画进页面，不再是单独的注释。它们没有「透明底、内容照旧」这种状态。
struct PDFCoveringAnnotations {
    private let page: PDFPage
    private let fields: [PDFAnnotation]
    private let drawn: [PDFAnnotation]

    init(on page: PDFPage, over markups: [PDFMarkup]) {
        self.page = page
        let geometry = PDFPageGeometry(page)
        let covering = page.annotations.filter { annotation in
            guard ["Widget", "FreeText", "Stamp"].contains(annotation.type), annotation.shouldDisplay else { return false }
            // 只看页面以内：框再大，看得见的也只有这么大。
            let bounds = geometry.shownRect(annotation.bounds).intersection(CGRect(origin: .zero, size: geometry.size))
            let shared = markups.map { $0.frame.intersection(bounds) }.filter { !$0.isEmpty }
            return !shared.isEmpty && Self.isOpaque(annotation, on: page, in: bounds, at: shared)
        }
        fields = covering.filter { $0.type == "Widget" }
        drawn = covering.filter { $0.type != "Widget" }
    }

    var isEmpty: Bool { fields.isEmpty && drawn.isEmpty }

    /// 已经画进页面、不用再搬到新页上的。
    func replaces(_ annotation: PDFAnnotation) -> Bool { drawn.contains { $0 === annotation } }

    /// 画出标注下面该有的样子。坐标是用户看到的页面（左上角原点、y 向下）。栏里的值不画：栏还在，它自己会显示。
    func draw(in context: CGContext) {
        for annotation in fields + drawn { Self.draw(annotation, on: page, in: context) }
    }

    /// 去掉文件里带来的外观和底色，PDFKit 会照字段属性重新画一份透明底的。要在 draw 之后调。
    func clearFieldBackgrounds() {
        for field in fields {
            field.removeValue(forAnnotationKey: PDFAnnotationKey(rawValue: "/AP"))
            field.backgroundColor = nil
        }
    }

    private static func draw(_ annotation: PDFAnnotation, on page: PDFPage, in context: CGContext) {
        let value = annotation.widgetStringValue, state = annotation.buttonWidgetState
        let isButton = annotation.type == "Widget" && annotation.widgetFieldType == .button
        let isFilled = annotation.type == "Widget" && !isButton && value?.isEmpty == false
        if isButton { annotation.buttonWidgetState = .offState }
        if isFilled { annotation.widgetStringValue = "" }
        defer {
            if isButton { annotation.buttonWidgetState = state }
            if isFilled { annotation.widgetStringValue = value }
        }
        context.saveGState()
        defer { context.restoreGState() }
        // PDFKit 画注释时自己会按裁剪框和旋转摆正，只差把 y 轴翻回去。
        context.translateBy(x: 0, y: PDFPageGeometry(page).size.height)
        context.scaleBy(x: 1, y: -1)
        annotation.draw(with: .cropBox, in: context)
    }

    /// 单独画出来，看它和标注重叠的地方有多少是不透明的。只有边框的栏重叠处大多是空的，不算。
    private static func isOpaque(_ annotation: PDFAnnotation, on page: PDFPage, in bounds: CGRect, at areas: [CGRect]) -> Bool {
        // 坏文件里的框可能大到超出 Int，先查范围再换成整数，不然 App 直接崩溃。
        guard bounds.width.isFinite, bounds.height.isFinite, (0...5_000).contains(bounds.width), (0...5_000).contains(bounds.height) else { return false }
        let width = max(1, Int(bounds.width.rounded(.up))), height = max(1, Int(bounds.height.rounded(.up)))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.translateBy(x: -bounds.minX, y: CGFloat(height) + bounds.minY)
        context.scaleBy(x: 1, y: -1)
        draw(annotation, on: page, in: context)
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        var opaque = 0, total = 0
        for area in areas {
            let local = area.offsetBy(dx: -bounds.minX, dy: -bounds.minY).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard !local.isEmpty else { continue }
            for y in Int(local.minY)..<Int(local.maxY) {
                for x in Int(local.minX)..<Int(local.maxX) {
                    total += 1
                    if pixels[(y * width + x) * 4 + 3] > 128 { opaque += 1 }
                }
            }
        }
        return opaque * 4 > total
    }
}
