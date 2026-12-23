import CoreGraphics
import Foundation
import PDFKit

/// 导出时保不住的东西，导出前告诉用户。
public enum PDFExportLoss: String, CaseIterable, Sendable {
    /// 数字签名：内容一变就失效。
    case signature
    /// 夹带在 PDF 里的附件文件：PDFKit 写新文件时不带。
    case attachments
}

public enum PDFExportError: Error, LocalizedError, Equatable {
    case noPages, renderFailed(page: Int), verificationFailed, writeFailed, wouldReplaceSource

    public var errorDescription: String? {
        switch self {
        case .noPages: String(localized: "There are no pages to export.")
        case .renderFailed(let page): String(localized: "SkyFolio couldn’t export page \(page).")
        case .verificationFailed: String(localized: "The exported PDF didn’t match the original, so nothing was saved.")
        case .writeFailed: String(localized: "SkyFolio couldn’t save the exported PDF.")
        case .wouldReplaceSource: String(localized: "Choose a different name. SkyFolio doesn’t replace the original PDF.")
        }
    }
}

/// 把标注画进一份新 PDF。没加标注的页由 PDFKit 照搬；加了标注的页重画页面内容，再把链接、表单、旋转和目录指向搬过去
/// （做法和实测见 docs/plans/2026-12-23-pdf.md 第三节）。放在后台调；外面的 Task 取消时抛 CancellationError。
public enum PDFExporter {
    /// pages 是从 0 开始的页码，nil 表示全部；导出的页总是按原来的先后排。返回的是读回来核对过的 PDF 字节。
    /// 指到没导出的页的链接和目录项会去掉，不留点了没反应、或者跳错页的。
    public static func export(_ source: Data, markups: [PDFMarkup], pages: [Int]? = nil) throws -> Data {
        let document = try PDFSource.open(source)
        let job = try Job(document, markups: markups, pages: pages)
        guard job.changesAnything else { return source }
        return try job.run()
    }

    public static func losses(exporting source: Data, markups: [PDFMarkup], pages: [Int]? = nil) throws -> [PDFExportLoss] {
        let document = try PDFSource.open(source)
        guard try Job(document, markups: markups, pages: pages).changesAnything else { return [] }
        return PDFExportLosses.find(in: document)
    }

    /// 写到 target 会不会盖掉原 PDF。保存面板先问它，`write` 再用同一段判断兜底。
    public static func isSource(_ target: URL, source: URL) -> Bool { PDFFileIdentity.isSame(target, source) }

    /// 写导出的文件，目标就是原 PDF 时拒绝。
    public static func write(_ pdf: Data, to destination: URL, source: URL) throws {
        guard !isSource(destination, source: source) else { throw PDFExportError.wouldReplaceSource }
        do { try pdf.write(to: destination, options: .atomic) } catch { throw PDFExportError.writeFailed }
    }
}

/// 一次导出。PDFDocument 是从原文件的字节新开的，随便改，不碰界面上那一份。
private struct Job {
    let document: PDFDocument
    /// 要导出的页，原文件里的页码。
    let kept: [Int]
    /// 每一页要画上去的标注。空文字框不算，页码超出原文件的也画不了。
    let markups: [Int: [PDFMarkup]]
    private let originals: [PDFPage]

    init(_ document: PDFDocument, markups: [PDFMarkup], pages: [Int]?) throws {
        self.document = document
        let all = 0..<document.pageCount
        kept = pages.map { Set($0).filter(all.contains).sorted() } ?? Array(all)
        guard !kept.isEmpty else { throw PDFExportError.noPages }
        originals = all.compactMap(document.page(at:))
        guard originals.count == all.count else { throw PDFSourceError.unreadable }
        let exported = Set(kept)
        self.markups = Dictionary(grouping: markups.filter { exported.contains($0.page) && $0.isVisible }, by: \.page)
    }

    /// 什么都没加、也没挑页：原样交出原文件的字节，签名这些全都还在。
    var changesAnything: Bool { !markups.isEmpty || kept.count < originals.count }

    func run() throws -> Data {
        // 换页、搬注释之前先记下来，写完用原来的样子去核对。
        let boxes = kept.map { PDFExportCheck.boxes(originals[$0]) }
        let numbers = Dictionary(originals.enumerated().map { (ObjectIdentifier($0.element), $0.offset) }, uniquingKeysWith: { first, _ in first })
        let newNumbers = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($0.element, $0.offset) })
        let covering = markups.reduce(into: [:]) { $0[$1.key] = PDFCoveringAnnotations(on: originals[$1.key], over: $1.value) }.filter { !$0.value.isEmpty }
        let redrawn = try redraw(covering)
        // 有遮挡的页，栏一改就画不出原来的样子了，先留一张。别的页到核对时再画，几百页的图不用都占着内存。
        let pictures = covering.reduce(into: [:]) { result, item in
            result[item.key] = PDFExportCheck.Picture(originals[item.key], covering: item.value, markups: markups[item.key] ?? [])
        }
        covering.values.forEach { $0.clearFieldBackgrounds() }

        /// 指向的页没有导出时返回 nil。PDFKit 写文件时把 mediaBox 的原点挪到 (0, 0)，内容和注释的框都跟着挪，
        /// 只有目标点不挪（2026-12-24 实测），不在这里减掉原点，点链接就会跳偏。
        func redirect(_ destination: PDFDestination, page: Int) -> PDFDestination? {
            guard newNumbers[page] != nil else { return nil }
            let origin = originals[page].bounds(for: .mediaBox).origin, point = destination.point
            guard redrawn[page] != nil || origin != .zero else { return destination }
            let unset = kPDFDestinationUnspecifiedValue
            let moved = PDFDestination(page: redrawn[page] ?? originals[page],
                                       at: CGPoint(x: point.x == unset ? unset : point.x - origin.x, y: point.y == unset ? unset : point.y - origin.y))
            moved.zoom = destination.zoom
            return moved
        }

        for number in kept {
            let page = originals[number]
            for annotation in page.annotations {
                let destination = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination
                guard let destination, let target = destination.page.flatMap({ numbers[ObjectIdentifier($0)] }) else { continue }
                if let moved = redirect(destination, page: target) {
                    if moved !== destination { annotation.action = PDFActionGoTo(destination: moved) }
                } else if annotation.type == "Link" {
                    page.removeAnnotation(annotation)
                } else {
                    annotation.action = nil
                }
            }
        }
        if let root = document.outlineRoot {
            retarget(root) { destination in
                guard let page = destination.page.flatMap({ numbers[ObjectIdentifier($0)] }) else { return .some(destination) }
                return redirect(destination, page: page)
            }
            if root.numberOfChildren == 0 { document.outlineRoot = nil }
        }

        for number in originals.indices.reversed() {
            guard newNumbers[number] != nil else { document.removePage(at: number); continue }
            guard let replacement = redrawn[number] else { continue }
            let page = originals[number]
            document.removePage(at: number)
            document.insert(replacement, at: number)
            // 换好页才搬注释。旧页还在文档里就摘表单栏的话，PDFKit 会把它从文件的表单登记（AcroForm）里划掉，
            // 再加到新页上也补不回来：栏还看得见，别的阅读器却不当它是表单（2026-12-24 实测）。
            for annotation in page.annotations where covering[number]?.replaces(annotation) != true {
                page.removeAnnotation(annotation)
                replacement.addAnnotation(annotation)
            }
        }
        let expected = PDFExportCheck.structure(document)
        guard let result = document.dataRepresentation() else { throw PDFExportError.writeFailed }

        guard let exported = try? PDFSource.open(result), exported.pageCount == kept.count,
              PDFExportCheck.structure(exported) == expected else { throw PDFExportError.verificationFailed }
        for (index, number) in kept.enumerated() {
            try Task.checkCancellation()
            guard let page = exported.page(at: index), PDFExportCheck.boxes(page) == boxes[index] else {
                throw PDFExportError.verificationFailed
            }
            guard let added = markups[number] else { continue }
            guard let expected = pictures[number] ?? PDFExportCheck.Picture(originals[number], markups: added),
                  PDFExportCheck.looksRight(page, expected: expected, markups: added) else { throw PDFExportError.verificationFailed }
        }
        return result
    }

    /// 目录项指向的页没导出时去掉它；下面还有留下来的子项就保留这一层，改指它的第一个子项。
    private func retarget(_ item: PDFOutline, _ redirect: (PDFDestination) -> PDFDestination?) {
        for child in (0..<item.numberOfChildren).compactMap(item.child(at:)) {
            let hadChildren = child.numberOfChildren > 0
            retarget(child, redirect)
            if let destination = child.destination {
                if let moved = redirect(destination) {
                    if moved !== destination { child.destination = moved }
                } else if child.numberOfChildren > 0, let first = child.child(at: 0)?.destination { // 越界取子项会直接崩
                    child.destination = first
                } else {
                    child.removeFromParent()
                }
            } else if hadChildren, child.numberOfChildren == 0, child.action == nil {
                child.removeFromParent()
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
            guard let content = originals[number].pageRef else { throw PDFExportError.renderFailed(page: number + 1) }
            let boxes: [(CFString, CGPDFBox)] = [
                (kCGPDFContextMediaBox, .mediaBox), (kCGPDFContextCropBox, .cropBox), (kCGPDFContextBleedBox, .bleedBox),
                (kCGPDFContextTrimBox, .trimBox), (kCGPDFContextArtBox, .artBox)
            ]
            context.beginPDFPage(Dictionary(uniqueKeysWithValues: boxes.map { key, box in
                var rect = content.getBoxRect(box)
                return (key, Data(bytes: &rect, count: MemoryLayout<CGRect>.size))
            }) as CFDictionary)
            // 只画页面内容：不带旋转（下面设回去），也不带注释（原来的对象搬过去）。
            context.saveGState()
            context.drawPDFPage(content)
            context.restoreGState()
            context.concatenate(PDFPageGeometry(originals[number]).toPage)
            covering[number]?.draw(in: context)
            for var markup in markups[number] ?? [] {
                if case .image(let data) = markup.content { markup.content = .image(PDFMarkupImage.forExport(data)) }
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
            page.rotation = originals[number].rotation
            pages[number] = page
        }
        return pages
    }
}
