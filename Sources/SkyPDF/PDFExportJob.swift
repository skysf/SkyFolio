import CoreGraphics
import Foundation
import PDFKit

/// 一次导出。能在原文件后面追加就追加（PDFPageAppender），做不了的才让 PDFKit 重写整份文件。
/// PDFDocument 是从原文件的字节新开的，随便改，不碰界面上那一份。
struct PDFExportJob {
    private let source: Data
    private let document: PDFDocument
    private let map: PDFPageMap
    /// 每一页要画上去的标注。空文字框不算。
    private let markups: [Int: [PDFMarkup]]
    /// 有标注落在原文件里已经不存在的页上：原 PDF 被别的程序换成了页数更少的一份。用户没选的页不算。
    let hasMissingPages: Bool
    /// 原文件登记的表单，和其中留在导出的页面上的栏。
    private let form: PDFFormTree
    private let fieldNames: Set<String>

    init(_ source: Data, markups: [PDFMarkup], pages: [Int]?) throws {
        let document = try PDFSource.open(source)
        self.source = source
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

    struct Outcome {
        let data: Data
        /// 实际走的那条路保不住的东西。
        let losses: Set<PDFExportLoss>
    }

    func run() throws -> Outcome {
        if map.kept.count == map.originals.count,
           let data = try PDFPageAppender(source: source, document: document, pages: map.originals, markups: markups).run() {
            // 签过名的那部分字节还在，但签名管不到后来加的，阅读器会说签名以后又改过。
            return Outcome(data: data, losses: PDFExportLosses.hasSignature(document) ? [.signature] : [])
        }
        return try rewrite()
    }

    /// 让 PDFKit 重写整份文件：加标注的页重画内容，再把注释、链接、目录搬过去，最后在它写的文件后面补几处它写不对的。
    private func rewrite() throws -> Outcome {
        guard hasReadableInfo else { throw PDFExportError.writeFailed }
        var losses = PDFExportLosses.find(in: document)
        let covering = try covering()
        if covering.values.contains(where: \.flattens) { losses.insert(.annotations) }
        let before = try map.kept.map { number in
            try Task.checkCancellation()
            return autoreleasepool { map.originals[number].string ?? "" }
        }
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
        let (data, unfixed) = try mending(result, expected: expected, texts: before)
        return Outcome(data: data, losses: losses.union(unfixed))
    }

    /// 文件信息里有键名不是合法的 UTF-8 时，PDFKit 写文件会抛 Objective-C 异常，Swift 接不住，App 直接退出
    /// （2026-12-24 用弄坏的文件试出来的）。所以写之前先看一遍。
    private var hasReadableInfo: Bool {
        guard let info = document.documentRef?.info else { return true }
        var isReadable = true
        CGPDFDictionaryApplyBlock(info, { key, _, _ in
            isReadable = isReadable && String(validatingCString: key) != nil
            return isReadable
        }, nil)
        return isReadable
    }

    /// PDFKit 写不对的两样，在它写的文件后面补上：表单登记，和把部首当成汉字的文字对照表。补完重新打开核对，
    /// 对不上就退回没补的那份，并说出是哪一样没补成。
    private func mending(_ result: Data, expected: PDFExportCheck.Expectation, texts: [String]) throws -> (Data, Set<PDFExportLoss>) {
        try Task.checkCancellation()
        var form: CGPDFDictionaryRef?, redrawsAll: CGPDFBoolean = 0
        if let catalog = document.documentRef?.catalog, CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form {
            CGPDFDictionaryGetBoolean(form, "NeedAppearances", &redrawsAll)
        }
        let needsForm = !fieldNames.isEmpty, reader = PDFObjectReader(result)
        /// 原来的文字里就有部首的（比如字典），不去动它。
        let fixesText = !texts.contains { $0.unicodeScalars.contains { 0x2E80...0x2FDF ~= $0.value } }
        func mended(form includesForm: Bool) throws -> Data? {
            guard let reader else { return nil }
            var update = PDFUpdate(reader)
            if includesForm {
                // 原来的登记没看完，就没法保证补得全。
                guard !self.form.isTruncated,
                      PDFFormRepair.register(in: &update, original: self.form, names: fieldNames, needsAppearances: redrawsAll != 0) else { return nil }
            }
            if fixesText {
                for (map, font) in PDFTextMap.fonts(in: reader) {
                    if let plain = reader.decoded(map).flatMap({ PDFTextMap.plain($0, font: font.name) }) { update.set(map, stream: plain) }
                }
            }
            guard !update.isEmpty else { return result }
            guard let data = try update.written(), let reopened = try? PDFSource.open(data), try expected.matches(reopened) else { return nil }
            guard includesForm else { return data }
            let fields = PDFFormTree(reopened).fields
            return fieldNames.allSatisfy { fields[$0].map(PDFExportCheck.plain) == self.form.fields[$0].map(PDFExportCheck.plain) } ? data : nil
        }
        var losses: Set<PDFExportLoss> = []
        let data: Data
        if needsForm, let both = try mended(form: true) { data = both } else {
            if needsForm { losses.insert(.forms) }
            data = try mended(form: false) ?? result
        }
        if try !keepsText(data, texts: texts, fixed: fixesText) { losses.insert(.text) }
        return (data, losses)
    }

    /// 导出的每一页，原来的字都还搜得到，也没有多出部首来。
    private func keepsText(_ data: Data, texts: [String], fixed: Bool) throws -> Bool {
        guard let exported = try? PDFSource.open(data) else { return false }
        for (index, text) in texts.enumerated() where !text.isEmpty {
            try Task.checkCancellation()
            let isWhole = autoreleasepool { () -> Bool in
                let after = exported.page(at: index)?.string ?? "", before = PDFTextLayer.counts(text), total = before.values.reduce(0, +)
                if fixed, after.unicodeScalars.contains(where: { 0x2E80...0x2FDF ~= $0.value }) { return false }
                return total == 0 || PDFTextLayer.missing(before, in: PDFTextLayer.counts(after)) <= max(2, total / 100)
            }
            guard isWhole else { return false }
        }
        return true
    }

    /// 哪些页上有注释会挡住标注。
    private func covering() throws -> [Int: PDFCoveringAnnotations] {
        try markups.reduce(into: [:]) { result, item in
            try Task.checkCancellation()
            let found = PDFCoveringAnnotations(on: map.originals[item.key], over: item.value)
            if !found.isEmpty { result[item.key] = found }
        }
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
            for markup in markups[number] ?? [] {
                guard try markup.drawForExport(in: context) else { throw PDFExportError.renderFailed(page: number + 1) }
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
