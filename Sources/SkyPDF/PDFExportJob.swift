import CoreGraphics
import Foundation
import PDFKit

/// 一次导出，三条路，前一条走不通才走后一条：
/// 1. 导出全部页：在原文件后面追加标注（PDFPageAppender），原来的内容一个字节不动。
/// 2. 只导出几页，或者原文件读不懂：先让 PDFKit 去掉没选的页、重写一份，什么都不加，再在它后面追加标注。
/// 3. 重写的那份也追加不了（加密的）：把加标注的页重画一遍，换进去。
///
/// 第 2 条比第 3 条好在：加上去的字不用再让 PDFKit 抄一遍（全角标点、泰文声调会丢），原来的注释也不用压进页面。
/// PDFDocument 是从原文件的字节新开的，随便改，不碰界面上那一份。
struct PDFExportJob {
    private let source: Data
    private let document: PDFDocument
    private let map: PDFPageMap
    /// 每一页要画上去的标注。空文字框不算。
    private let markups: [Int: [PDFMarkup]]
    /// 有标注画不上去：它那一页在原文件里已经没有了，或者整个在页面外面（原 PDF 被别的程序换成了页数更少、页面更小的一份）。
    /// 用户没选的页不算。
    let hasMissingPages: Bool
    /// 原文件登记的表单，和其中留在导出的页面上的栏。
    private let form: PDFFormTree
    private let fieldNames: Set<String>
    /// 按钮分在几页上、其中有的没导出的那些字段（单选组常这样）→ 留下的按钮里选中的是哪个，没有就是空。
    private let splitChoices: [String: [String]]
    /// 导出的页面上有没有带名字的栏。
    private let hasFields: Bool

    init(_ source: Data, markups: [PDFMarkup], pages: [Int]?) throws {
        let document = try PDFSource.open(source)
        self.source = source
        self.document = document
        let all = 0..<document.pageCount, chosen = pages.map(Set.init)
        let map = try PDFPageMap(document, keeping: all.filter { chosen?.contains($0) ?? true })
        self.map = map
        let visible = Dictionary(grouping: markups.filter(\.isVisible), by: \.page), exported = Set(map.kept)
        var placed: [Int: [PDFMarkup]] = [:], isMissing = visible.keys.contains { !all.contains($0) }
        for (number, items) in visible where exported.contains(number) {
            let inside = items.filter { PDFMarkupCanvas($0, on: map.originals[number]).hasInk }
            // 画了也看不见的不要画：字会悄悄留在文字层里。
            if inside.count < items.count { isMissing = true }
            if !inside.isEmpty { placed[number] = inside }
        }
        self.markups = placed
        hasMissingPages = isMissing

        let form = PDFFormTree(document), registered = form.fields
        self.form = form
        func widgets(_ numbers: [Int]) throws -> [PDFAnnotation] {
            try numbers.flatMap { number in
                if number % 64 == 0 { try Task.checkCancellation() }
                return map.originals[number].annotations.filter { $0.type == "Widget" && $0.fieldName != nil }
            }
        }
        // 没登记过的栏也会带着值，挑页导出时一样要看。
        let hasForm = !registered.isEmpty || form.isTruncated, leavesPages = map.kept.count < map.originals.count
        let kept = hasForm || leavesPages ? try widgets(map.kept) : []
        hasFields = !kept.isEmpty
        fieldNames = Set(kept.compactMap(\.fieldName)).filter { registered[$0] != nil }
        let left = leavesPages && hasFields ? try widgets(map.originals.indices.filter { map.newNumbers[$0] == nil }) : []
        let split = Set(left.filter { $0.widgetFieldType == .button }.compactMap(\.fieldName)).intersection(kept.compactMap(\.fieldName))
        splitChoices = Dictionary(uniqueKeysWithValues: split.map { name in
            (name, kept.filter { $0.fieldName == name && $0.buttonWidgetState == .onState }.prefix(1).map(\.buttonWidgetStateString))
        })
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
           let (data, isReadable) = try PDFPageAppender(source: source, document: document, pages: map.originals, markups: markups).run() {
            // 签过名的那部分字节还在，但签名管不到后来加的，阅读器会说签名以后又改过。
            return Outcome(data: data, losses: Set((PDFExportLosses.hasSignature(document) ? [.signature] : []) + (isReadable ? [] : [.text])))
        }
        return try trimmed() ?? rewrite()
    }

    /// 先去掉没选的页，再追加标注。没有标注、追加不了，或者 PDFKit 重写的那份核对不上，返回 nil。
    private func trimmed() throws -> Outcome? {
        guard !markups.isEmpty else { return nil }
        let plain: Outcome
        do { plain = try PDFExportJob(source, markups: [], pages: map.kept).run() } catch PDFExportError.verificationFailed { return nil }
        let document = try PDFSource.open(plain.data), pages = (0..<document.pageCount).compactMap(document.page(at:))
        let moved = Dictionary(uniqueKeysWithValues: markups.compactMap { number, items in map.newNumbers[number].map { ($0, items) } })
        do {
            guard let (data, isReadable) = try PDFPageAppender(source: plain.data, document: document, pages: pages, markups: moved).run() else { return nil }
            return Outcome(data: data, losses: plain.losses.union(isReadable ? [] : [.text]))
        } catch PDFExportError.renderFailed(let page) {
            // 页码说的是去掉以后的第几页，用户认的是原来的。
            throw PDFExportError.renderFailed(page: map.kept[page - 1] + 1)
        }
    }

    /// 让 PDFKit 重写整份文件：加标注的页重画内容，再把注释、链接、目录搬过去，最后在它写的文件后面补几处它写不对的。
    private func rewrite() throws -> Outcome {
        // 不许「拆分合并」的文件，PDFKit 不让换页也不让去掉页，写出来还是原样。要说清楚是文件不许，不能说成对不上。
        guard document.allowsDocumentAssembly else { throw PDFExportError.restricted }
        guard hasReadableInfo else { throw PDFExportError.writeFailed }
        var losses = PDFExportLosses.find(in: document)
        if try PDFSharedContent.isCutOff(in: map) { losses.insert(.leftOutContent) }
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
        settleChoices(covering)
        try swapPages(redrawn, covering: covering)

        try Task.checkCancellation()
        guard let result = document.dataRepresentation() else { throw PDFExportError.writeFailed }
        try Task.checkCancellation()
        guard let exported = try? PDFSource.open(result), try expected.matches(exported), try looksRight(exported, covering, redrawn) else {
            throw PDFExportError.verificationFailed
        }
        if try PDFExportLosses.hasLostFeatures(document, map: map, exported: exported) { losses.insert(.features) }
        let (data, unfixed) = try mending(result, expected: expected, texts: before)
        return Outcome(data: data, losses: losses.union(unfixed))
    }

    /// 每一页都画出来和原来的比。没加标注的页也要：PDFKit 每一页都重写，图丢了、画错了，尺寸和文字上看不出来，扫描的页更是如此。
    /// 原来的样子另开一份来画，手上这份的注释已经搬动过了。
    private func looksRight(_ exported: PDFDocument, _ covering: [Int: PDFCoveringAnnotations], _ redrawn: [Int: PDFPage]) throws -> Bool {
        let original = try PDFSource.open(source)
        for (index, number) in map.kept.enumerated() {
            try Task.checkCancellation()
            let isRight = autoreleasepool { () -> Bool in
                guard let page = exported.page(at: index), let old = original.page(at: number) else { return false }
                guard let added = markups[number] else { return PDFExportCheck.keepsPicture(page, original: old) }
                let expected = covering[number] == nil ? PDFExportCheck.Picture(old, markups: added) : redrawn[number].flatMap { PDFExportCheck.Picture($0) }
                guard let expected else { return false }
                return PDFExportCheck.looksRight(page, expected: expected, markups: added) && PDFFinalPicture.shows(added, on: page, original: old)
            }
            guard isRight else { return false }
        }
        return true
    }

    /// 按钮的值和留下的按钮对上：选中的那个在没导出的页上，值就清掉，不能让人从登记里看出那一页选了什么。
    /// 要在写文件之前做，写完再改的话，旧的那一版还在文件里。画过的按钮也要对一遍，画的时候临时改过它的状态。
    private func settleChoices(_ covering: [Int: PDFCoveringAnnotations]) {
        let drawn = Set(covering.values.flatMap(\.fields).filter { $0.widgetFieldType == .button }.compactMap(\.fieldName))
        guard !splitChoices.isEmpty || !drawn.isEmpty else { return }
        var groups: [String: [PDFAnnotation]] = [:]
        for annotation in map.kept.flatMap({ map.originals[$0].annotations }) where annotation.type == "Widget" && annotation.widgetFieldType == .button {
            guard let name = annotation.fieldName, splitChoices[name] != nil || drawn.contains(name) else { continue }
            groups[name, default: []].append(annotation)
        }
        for buttons in groups.values {
            if let chosen = buttons.first(where: { $0.buttonWidgetState == .onState }) { chosen.buttonWidgetState = .onState } else {
                for button in buttons { button.buttonWidgetState = .offState }
            }
        }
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
        var registry: CGPDFDictionaryRef?, redrawsAll: CGPDFBoolean = 0
        if let catalog = document.documentRef?.catalog, CGPDFDictionaryGetDictionary(catalog, "AcroForm", &registry), let registry {
            CGPDFDictionaryGetBoolean(registry, "NeedAppearances", &redrawsAll)
        }
        // 登记没看完的，栏在不在登记里说不准，也当成要补。
        let needsForm = !fieldNames.isEmpty || (form.isTruncated && hasFields), reader = PDFObjectReader(result)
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
                    guard let old = reader.decoded(map), let fixed = PDFTextMap.fixed(old, font: font.name), fixed != old else { continue }
                    update.set(map, stream: fixed)
                }
            }
            guard !update.isEmpty else { return result }
            guard let data = try update.written(), let reopened = try? PDFSource.open(data), try expected.matches(reopened) else { return nil }
            guard includesForm else { return data }
            let fields = PDFFormTree(reopened).fields
            return fieldNames.allSatisfy { name in
                var wanted = self.form.fields[name]
                if let choice = splitChoices[name] { wanted?.values = choice }
                return fields[name].map(PDFExportCheck.plain) == wanted.map(PDFExportCheck.plain)
            } ? data : nil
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

    /// 导出的每一页，原来的字都还搜得到，加上去的也搜得到，也没有多出部首来。扫描的页原来没有字，加上去的更要看。
    private func keepsText(_ data: Data, texts: [String], fixed: Bool) throws -> Bool {
        guard let exported = try? PDFSource.open(data) else { return false }
        for (index, text) in texts.enumerated() {
            try Task.checkCancellation()
            let added = markups[map.kept[index]] ?? []
            guard !text.isEmpty || !added.isEmpty else { continue }
            let isWhole = autoreleasepool { () -> Bool in
                let string = exported.page(at: index)?.string ?? "", after = PDFTextLayer.counts(string), before = PDFTextLayer.counts(text), total = before.values.reduce(0, +)
                if fixed, string.unicodeScalars.contains(where: { 0x2E80...0x2FDF ~= $0.value }) { return false }
                guard total == 0 || PDFTextLayer.missing(before, in: after) <= max(2, total / 100) else { return false }
                return PDFTextLayer.isSearchable(added, in: string, before: text, size: PDFPageGeometry(map.originals[map.kept[index]]).size)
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
