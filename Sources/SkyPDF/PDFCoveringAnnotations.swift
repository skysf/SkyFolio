import CoreGraphics
import PDFKit

/// 会把标注遮住的注释。阅读器总把注释画在页面内容上面，标注导出后是页面内容；表单栏、方框、图章常有不透明的底色，
/// 用户在上面加的字屏幕上看得见，导出后却整个不见了（2026-12-24 实测：Square、Circle、Line、Ink 和自带外观的水印都会）。
/// 只处理真的遮得住的，透明的、正片叠底的高亮一概不动。
///
/// - 表单栏：底色和边框画进页面、垫在标注下面，栏本身换成透明底留在原处，值还在，也还能填。
/// - 别的注释：照原样画进页面，不再是单独的注释。它们没有「透明底、内容照旧」这种状态；作者、日期和批注内容会丢，
///   所以导出前要告诉用户（PDFExportLoss.annotations）。
struct PDFCoveringAnnotations {
    private let page: PDFPage
    /// 压住标注的表单栏。
    let fields: [PDFAnnotation]
    private let drawn: [PDFAnnotation]

    init(on page: PDFPage, over markups: [PDFMarkup]) {
        self.page = page
        let covering = page.annotations.filter { annotation in
            // 便签和附件的图标很小，里面的内容却画不出来：标注大半被它挡住了才动它。
            let limit = ["Text", "FileAttachment", "Sound"].contains(annotation.type) ? 0.5 : 0.1
            return Self.hiddenShare(of: markups, by: annotation, on: page) > limit
        }
        fields = covering.filter { $0.type == "Widget" }
        drawn = covering.filter { $0.type != "Widget" }
    }

    var isEmpty: Bool { fields.isEmpty && drawn.isEmpty }
    /// 有注释要变成页面的一部分。
    var flattens: Bool { !drawn.isEmpty }

    /// 已经画进页面、不用再搬到新页上的。
    func replaces(_ annotation: PDFAnnotation) -> Bool { drawn.contains { $0 === annotation } }

    /// 画出标注下面该有的样子。坐标是用户看到的页面（左上角原点、y 向下）。栏里的值不画：栏还在，它自己会显示。
    func draw(in context: CGContext) {
        for annotation in fields + drawn { Self.draw(annotation, on: page, in: context) }
    }

    /// 只留表单栏的那一份。追加标注时别的注释留在原处，挡住的标注改放到最上面。
    var onlyFields: PDFCoveringAnnotations { PDFCoveringAnnotations(page: page, fields: fields, drawn: []) }

    private init(page: PDFPage, fields: [PDFAnnotation], drawn: [PDFAnnotation]) {
        self.page = page
        self.fields = fields
        self.drawn = drawn
    }

    /// 被表单栏以外的注释挡住的那几项。
    func markupsBehindNotes(_ markups: [PDFMarkup]) -> [PDFMarkup] {
        markups.filter { markup in page.annotations.contains { $0.type != "Widget" && Self.hiddenShare(of: [markup], by: $0, on: page) > 0.1 } }
    }

    /// 去掉文件里带来的外观和底色，PDFKit 会照字段属性重新画一份透明底的。要在 draw 之后调。
    func clearFieldBackgrounds() { fields.forEach(Self.clearBackground) }

    static func clearBackground(of field: PDFAnnotation) {
        field.removeValue(forAnnotationKey: PDFAnnotationKey(rawValue: "/AP"))
        field.backgroundColor = nil
    }

    /// 导出以后还有没有哪一项标注几乎全被注释挡住。核对重画的页时不画注释，这一条单独看。
    /// 栏里的值本来就画在标注上面，压住几笔不算。
    static func hidesMarkup(on page: PDFPage, markups: [PDFMarkup]) -> Bool {
        page.annotations.contains { annotation in markups.contains { hiddenShare(of: [$0], by: annotation, on: page) > 0.9 } }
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

    /// 标注的笔画有多少被这个注释盖得看不出来，0 到 1。直接画出来比：注释画上去以后，有没有标注都一个样的地方就是被盖住了。
    /// 不看注释的类型和透明度，混合方式（高亮是正片叠底）也照实算进去。
    private static func hiddenShare(of markups: [PDFMarkup], by annotation: PDFAnnotation, on page: PDFPage) -> Double {
        guard annotation.type != "Link", annotation.type != "Popup", annotation.shouldDisplay else { return 0 }
        let geometry = PDFPageGeometry(page), paper = CGRect(origin: .zero, size: geometry.size)
        // 坏文件里的框可能大到超出 Int，先裁到页面以内、查过范围，再换成整数。
        let bounds = geometry.shownRect(annotation.bounds).intersection(paper)
        let touched = markups.filter { $0.frame.intersects(bounds) }
        let area = touched.reduce(CGRect.null) { $0.union($1.frame.intersection(paper)) }
        guard !touched.isEmpty, !area.isEmpty, area.width.isFinite, area.height.isFinite, area.width < 1_000_000, area.height < 1_000_000 else { return 0 }
        let scale = min(1, 600 / max(area.width, area.height)), width = max(1, Int(area.width * scale)), height = max(1, Int(area.height * scale))
        func picture(markups: Bool, annotation covers: Bool) -> [UInt8]? {
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            // 中灰的底：深的浅的标注都看得出来。
            context.setFillColor(CGColor(gray: 0.6, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: -area.minX, y: -area.minY)
            if markups { for markup in touched { markup.draw(in: context) } }
            if covers { draw(annotation, on: page, in: context) }
            return context.data.map { Array(UnsafeRawBufferPointer(start: $0, count: width * height * 4)) }
        }
        guard let blank = picture(markups: false, annotation: false), let inked = picture(markups: true, annotation: false),
              let covered = picture(markups: false, annotation: true), let both = picture(markups: true, annotation: true) else { return 0 }
        func differs(_ one: [UInt8], _ other: [UInt8], _ index: Int) -> Bool {
            (index..<(index + 3)).contains { abs(Int(one[$0]) - Int(other[$0])) > 40 }
        }
        var ink = 0, hidden = 0
        for index in stride(from: 0, to: inked.count, by: 4) where differs(inked, blank, index) {
            ink += 1
            if !differs(both, covered, index) { hidden += 1 }
        }
        return ink == 0 ? 0 : Double(hidden) / Double(ink)
    }
}
