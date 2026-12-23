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
        let annotations = Self.visible(on: page)
        var found: Set<ObjectIdentifier> = []
        for markup in markups {
            // 一条一条地看不够：十二条白条，每条只盖住百分之八，合起来全盖住了。
            let canvas = PDFMarkupCanvas(markup, on: page), touching = annotations.filter(canvas.touches)
            // 便签和附件的图标很小，里面的内容却画不出来：标注大半被挡住了才动它们。
            let solid = touching.filter { !["Text", "FileAttachment", "Sound"].contains($0.type) }
            for (group, limit) in [(solid, 0.1), (touching, 0.5)] where canvas.hiddenShare(by: group) > limit {
                for annotation in group where canvas.hiddenShare(by: [annotation]) > 0 { found.insert(ObjectIdentifier(annotation)) }
            }
        }
        let covering = annotations.filter { found.contains(ObjectIdentifier($0)) }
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

    /// 追加时要改放到最上层的：被表单栏以外的注释挡住的，还有后来加的、压在它们上面的。后一种不跟着挪，
    /// 用户放在照片上的字就到照片底下去了。
    func raised(_ markups: [PDFMarkup]) -> [PDFMarkup] {
        let notes = Self.visible(on: page).filter { $0.type != "Widget" }
        return markups.reduce(into: []) { raised, markup in
            let canvas = PDFMarkupCanvas(markup, on: page)
            if raised.contains(where: { $0.frame.insetBy(dx: -4, dy: -4).intersects(markup.frame) }) || canvas.hiddenShare(by: notes.filter(canvas.touches)) > 0.1 {
                raised.append(markup)
            }
        }
    }

    /// 会显示出来、又可能挡住东西的注释。
    private static func visible(on page: PDFPage) -> [PDFAnnotation] {
        page.annotations.filter { $0.type != "Link" && $0.type != "Popup" && $0.shouldDisplay }
    }

    /// 去掉文件里带来的外观和底色，PDFKit 会照字段属性重新画一份透明底的。要在 draw 之后调。
    func clearFieldBackgrounds() { fields.forEach(Self.clearBackground) }

    static func clearBackground(of field: PDFAnnotation) {
        field.removeValue(forAnnotationKey: PDFAnnotationKey(rawValue: "/AP"))
        field.backgroundColor = nil
    }

    static func draw(_ annotation: PDFAnnotation, on page: PDFPage, in context: CGContext) {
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
}

/// 一项标注占的那一小块页面，用来量它有多少笔画被注释盖得看不出来。直接画出来比，不看注释的类型和透明度，
/// 混合方式（高亮是正片叠底）也照实算进去。
struct PDFMarkupCanvas {
    private let markup: PDFMarkup
    private let page: PDFPage
    private let geometry: PDFPageGeometry
    /// 在页面里的那一块，用户看到的坐标。整个在外面的是空的。
    private let area: CGRect

    init(_ markup: PDFMarkup, on page: PDFPage) {
        self.markup = markup
        self.page = page
        geometry = PDFPageGeometry(page)
        let area = markup.frame.intersection(CGRect(origin: .zero, size: geometry.size))
        let isUsable = !area.isEmpty && area.width.isFinite && area.height.isFinite && area.width < 1_000_000 && area.height < 1_000_000
        self.area = isUsable ? area : .null
    }

    func touches(_ annotation: PDFAnnotation) -> Bool { !area.isNull && geometry.shownRect(annotation.bounds).intersects(area) }

    /// 有没有笔画落在页面里。框搭着边、字却全在外面的，也是没有。
    var hasInk: Bool {
        guard !area.isNull else { return false }
        if CGRect(origin: .zero, size: geometry.size).contains(markup.frame) { return true }
        guard let blank = picture(markup: false, []), let inked = picture(markup: true, []) else { return true }
        return stride(from: 0, to: inked.count, by: 4).contains { Self.differs(inked, blank, $0) }
    }

    /// 笔画有多少被这几条注释合起来盖住，0 到 1：注释画上去以后，有没有标注都一个样的地方就是被盖住了。
    func hiddenShare(by annotations: [PDFAnnotation]) -> Double {
        guard !area.isNull, !annotations.isEmpty, let blank = picture(markup: false, []), let inked = picture(markup: true, []),
              let covered = picture(markup: false, annotations), let both = picture(markup: true, annotations) else { return 0 }
        var ink = 0, hidden = 0
        for index in stride(from: 0, to: inked.count, by: 4) where Self.differs(inked, blank, index) {
            ink += 1
            if !Self.differs(both, covered, index) { hidden += 1 }
        }
        return ink == 0 ? 0 : Double(hidden) / Double(ink)
    }

    private static func differs(_ one: [UInt8], _ other: [UInt8], _ index: Int) -> Bool {
        (index..<(index + 3)).contains { abs(Int(one[$0]) - Int(other[$0])) > 40 }
    }

    private func picture(markup shows: Bool, _ annotations: [PDFAnnotation]) -> [UInt8]? {
        let scale = min(1, 600 / max(area.width, area.height)), width = max(1, Int(area.width * scale)), height = max(1, Int(area.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        // 中灰的底：深的浅的标注都看得出来。
        context.setFillColor(CGColor(gray: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -area.minX, y: -area.minY)
        if shows { markup.draw(in: context) }
        for annotation in annotations { PDFCoveringAnnotations.draw(annotation, on: page, in: context) }
        return context.data.map { Array(UnsafeRawBufferPointer(start: $0, count: width * height * 4)) }
    }
}
