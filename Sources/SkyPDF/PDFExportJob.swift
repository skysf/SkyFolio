import CoreGraphics
import Foundation
import PDFKit

/// 一次导出。PDFDocument 是从原文件的字节新开的，随便改，不碰界面上那一份。
struct PDFExportJob {
    private let document: PDFDocument
    private let map: PDFPageMap
    /// 每一页要画上去的标注。空文字框不算。
    private let markups: [Int: [PDFMarkup]]
    /// 有标注落在原文件里已经不存在的页上：原 PDF 被别的程序换成了页数更少的一份。用户没选的页不算。
    let hasMissingPages: Bool
    /// 原文件登记的表单，和其中留在导出的页面上的栏。
    private let form: PDFFormTree
    private let fieldNames: Set<String>

    init(_ document: PDFDocument, markups: [PDFMarkup], pages: [Int]?) throws {
        self.document = document
        let all = 0..<document.pageCount, chosen = pages.map(Set.init)
        let map = try PDFPageMap(document, keeping: all.filter { chosen?.contains($0) ?? true })
        self.map = map
        let visible = markups.filter(\.isVisible), exported = Set(map.kept)
        self.markups = Dictionary(grouping: visible.filter { exported.contains($0.page) }, by: \.page)
        hasMissingPages = visible.contains { !all.contains($0.page) }
        let form = PDFFormTree(document), registered = form.fields
        self.form = form
        fieldNames = registered.isEmpty ? [] : Set(map.kept.flatMap { map.originals[$0].annotations }
            .filter { $0.type == "Widget" }.compactMap(\.fieldName).filter { registered[$0] != nil })
    }

    /// 什么都没加、也没挑页：原样交出原文件的字节，签名这些全都还在。
    var changesAnything: Bool { !markups.isEmpty || map.kept.count < map.originals.count }

    var hasForm: Bool { !fieldNames.isEmpty }

    struct Outcome {
        let data: Data
        /// 表单登记和原文件一致。没有表单也算。
        let keepsForm: Bool
    }

    /// 哪些页上有注释会挡住标注。
    func covering() throws -> [Int: PDFCoveringAnnotations] {
        try markups.reduce(into: [:]) { result, item in
            try Task.checkCancellation()
            let found = PDFCoveringAnnotations(on: map.originals[item.key], over: item.value)
            if !found.isEmpty { result[item.key] = found }
        }
    }

    func run(_ covering: [Int: PDFCoveringAnnotations]) throws -> Outcome {
        // 该是什么样全在动手之前按原文件算好，写完拿它核对；拿改完的内存去比，改错了也会一致。
        let outline = PDFExportOutline(document, map: map)
        let expected = try PDFExportCheck.Expectation(map: map, outline: outline)
        let redrawn = try redraw(covering)
        // 有遮挡的页，栏一改就画不出原来的样子了，所以现在就拿重画的页去比；写完以后再拿写出来的和重画的比。
        // 不把图留到最后：几千页都有遮挡时，光这些图就要一个多 GB。
        for (number, item) in covering {
            try Task.checkCancellation()
            try autoreleasepool {
                let added = markups[number] ?? []
                guard let page = redrawn[number], let expected = PDFExportCheck.Picture(map.originals[number], covering: item, markups: added),
                      PDFExportCheck.looksRight(page, expected: expected, markups: added) else { throw PDFExportError.verificationFailed }
            }
            item.clearFieldBackgrounds()
        }

        try redirectLinks(redrawn)
        outline.apply { destination, page, point in
            let page = redrawn[page] ?? map.originals[page]
            guard page !== destination.page || point != destination.point else { return destination }
            let moved = PDFDestination(page: page, at: point)
            moved.zoom = destination.zoom
            return moved
        }
        if document.outlineRoot?.numberOfChildren == 0 { document.outlineRoot = nil }
        try swapPages(redrawn, covering: covering)

        try Task.checkCancellation()
        guard let result = document.dataRepresentation() else { throw PDFExportError.writeFailed }
        try Task.checkCancellation()
        guard let exported = try? PDFSource.open(result), try expected.matches(exported) else { throw PDFExportError.verificationFailed }
        for (index, number) in map.kept.enumerated() {
            try Task.checkCancellation()
            guard let added = markups[number] else { continue }
            try autoreleasepool {
                let expected = covering[number] == nil ? PDFExportCheck.Picture(map.originals[number], markups: added)
                    : redrawn[number].flatMap { PDFExportCheck.Picture($0) }
                guard let page = exported.page(at: index), let expected, PDFExportCheck.looksRight(page, expected: expected, markups: added),
                      !PDFCoveringAnnotations.hidesMarkup(on: page, markups: added) else { throw PDFExportError.verificationFailed }
            }
        }
        guard hasForm else { return Outcome(data: result, keepsForm: true) }
        guard let registered = try registeringForm(in: result, expected: expected) else { return Outcome(data: result, keepsForm: false) }
        return Outcome(data: registered, keepsForm: true)
    }

    /// 补好表单登记，重新打开核对。补不成或对不上就返回 nil。
    private func registeringForm(in result: Data, expected: PDFExportCheck.Expectation) throws -> Data? {
        try Task.checkCancellation()
        var form: CGPDFDictionaryRef?, redrawsAll: CGPDFBoolean = 0
        if let catalog = document.documentRef?.catalog, CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form {
            CGPDFDictionaryGetBoolean(form, "NeedAppearances", &redrawsAll)
        }
        // 原来的登记没看完，就没法保证补得全。
        guard !self.form.isTruncated, let reader = PDFObjectReader(result) else { return nil }
        var update = PDFUpdate(reader)
        guard PDFFormRepair.register(in: &update, original: self.form, names: fieldNames, needsAppearances: redrawsAll != 0), let registered = update.written(),
              let reopened = try? PDFSource.open(registered), try expected.matches(reopened) else { return nil }
        let fields = PDFFormTree(reopened).fields
        return fieldNames.allSatisfy { fields[$0].map(PDFExportCheck.plain) == self.form.fields[$0].map(PDFExportCheck.plain) } ? registered : nil
    }

    private func redirectLinks(_ redrawn: [Int: PDFPage]) throws {
        for number in map.kept {
            try Task.checkCancellation()
            let page = map.originals[number]
            for annotation in page.annotations {
                guard let destination = annotation.internalDestination else { continue }
                switch map.place(destination) {
                case .outside: break
                case .kept(let target, let point):
                    guard redrawn[target] != nil || point != destination.point else { break }
                    let moved = PDFDestination(page: redrawn[target] ?? map.originals[target], at: point)
                    moved.zoom = destination.zoom
                    annotation.action = PDFActionGoTo(destination: moved)
                // 点了没反应的链接不留；按钮还可能有别的用处，只去掉跳转。
                case .dropped: if annotation.type == "Link" { page.removeAnnotation(annotation) } else { annotation.action = nil }
                }
            }
        }
    }

    private func swapPages(_ redrawn: [Int: PDFPage], covering: [Int: PDFCoveringAnnotations]) throws {
        for number in map.originals.indices.reversed() {
            if number % 64 == 0 { try Task.checkCancellation() }
            guard map.newNumbers[number] != nil else { document.removePage(at: number); continue }
            guard let replacement = redrawn[number] else { continue }
            let page = map.originals[number]
            document.removePage(at: number)
            document.insert(replacement, at: number)
            // 换好页才搬注释。旧页还在文档里就摘表单栏的话，PDFKit 会把它从文件的表单登记（AcroForm）里划掉，
            // 再加到新页上也补不回来：栏还看得见，别的阅读器却不当它是表单（2026-12-24 实测）。
            for annotation in page.annotations where covering[number]?.replaces(annotation) != true {
                page.removeAnnotation(annotation)
                replacement.addAnnotation(annotation)
            }
        }
    }

    /// 重画所有加了标注的页。一起画进同一份 PDF，这些页共用的字体和图片才只存一份；一页一份的话，
    /// 158 页的手册画 100 页会从 0.7 MB 变成 7.5 MB（2026-12-23 实测）。
    private func redraw(_ covering: [Int: PDFCoveringAnnotations]) throws -> [Int: PDFPage] {
        let numbers = markups.keys.sorted()
        guard let first = numbers.first else { return [:] }
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw PDFExportError.renderFailed(page: first + 1)
        }
        for number in numbers {
            try Task.checkCancellation()
            guard let content = map.originals[number].pageRef else { throw PDFExportError.renderFailed(page: number + 1) }
            let boxes: [(CFString, CGPDFBox)] = [
                (kCGPDFContextMediaBox, .mediaBox), (kCGPDFContextCropBox, .cropBox), (kCGPDFContextBleedBox, .bleedBox),
                (kCGPDFContextTrimBox, .trimBox), (kCGPDFContextArtBox, .artBox)
            ]
            context.beginPDFPage(Dictionary(uniqueKeysWithValues: boxes.map { key, box in
                var rect = content.getBoxRect(box)
                return (key, Data(bytes: &rect, count: MemoryLayout<CGRect>.size))
            }) as CFDictionary)
            // 只画页面内容：不带旋转（下面设回去），也不带注释（原来的对象搬过去，压住的除外）。
            context.saveGState()
            context.drawPDFPage(content)
            context.restoreGState()
            context.concatenate(PDFPageGeometry(map.originals[number]).toPage)
            covering[number]?.draw(in: context)
            for var markup in markups[number] ?? [] {
                if case .image(let data) = markup.content {
                    guard let safe = PDFMarkupImage.forExport(data) else { throw PDFExportError.renderFailed(page: number + 1) }
                    markup.content = .image(safe)
                }
                guard markup.draw(in: context) else { throw PDFExportError.renderFailed(page: number + 1) }
            }
            context.endPDFPage()
        }
        context.closePDF()
        guard let drawn = PDFDocument(data: data as Data), drawn.pageCount == numbers.count else {
            throw PDFExportError.renderFailed(page: first + 1)
        }
        var pages: [Int: PDFPage] = [:]
        for (index, number) in numbers.enumerated() {
            guard let page = drawn.page(at: index) else { throw PDFExportError.renderFailed(page: number + 1) }
            page.rotation = map.originals[number].rotation
            pages[number] = page
        }
        return pages
    }
}

/// 原文件的页和导出文件的页怎么对应，链接和目录的目标该挪到哪。
struct PDFPageMap {
    let originals: [PDFPage]
    /// 要导出的页，原文件里的页码，升序。
    let kept: [Int]
    /// 原页码 → 新页码，没导出的没有。
    let newNumbers: [Int: Int]
    private let numbers: [ObjectIdentifier: Int]

    enum Place {
        /// 原页码，和导出以后页面上的点。
        case kept(Int, CGPoint)
        /// 指向没有导出的页。
        case dropped
        /// 原来就没有指到这份文件的哪一页。
        case outside
    }

    init(_ document: PDFDocument, keeping kept: [Int]) throws {
        guard !kept.isEmpty else { throw PDFExportError.noPages }
        var originals: [PDFPage] = []
        for index in 0..<document.pageCount {
            if index % 64 == 0 { try Task.checkCancellation() }
            guard let page = document.page(at: index) else { throw PDFSourceError.unreadable }
            originals.append(page)
        }
        self.originals = originals
        self.kept = kept
        newNumbers = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($0.element, $0.offset) })
        numbers = Dictionary(originals.enumerated().map { (ObjectIdentifier($0.element), $0.offset) }, uniquingKeysWith: { first, _ in first })
    }

    /// PDFKit 写文件时把 mediaBox 的原点挪到 (0, 0)，内容和注释的框都跟着挪，只有目标点不挪（2026-12-24 实测），
    /// 不在这里减掉原点，点链接就会跳偏。
    func place(_ destination: PDFDestination) -> Place {
        guard let page = destination.page.flatMap({ numbers[ObjectIdentifier($0)] }) else { return .outside }
        guard newNumbers[page] != nil else { return .dropped }
        let origin = originals[page].bounds(for: .mediaBox).origin, point = destination.point, unset = kPDFDestinationUnspecifiedValue
        return .kept(page, CGPoint(x: point.x == unset ? unset : point.x - origin.x, y: point.y == unset ? unset : point.y - origin.y))
    }
}

extension PDFAnnotation {
    /// 链接和按钮跳到这份文件里的哪儿。
    var internalDestination: PDFDestination? { destination ?? (action as? PDFActionGoTo)?.destination }
}
