import CoreGraphics
import Foundation
import PDFKit

/// 追加完的文件交出去之前核对一遍。有一条不对就当没做成，走另一条路：不能把可疑的文件给用户。
enum PDFAppendCheck {
    /// 加了标注的一页。raised 是放到最上面的那几项，covering 是换成透明底的表单栏。
    struct Marked {
        let markups: [PDFMarkup]
        let raised: Set<UUID>
        let covering: PDFCoveringAnnotations
    }

    static func accepts(_ result: Data, source: Data, original: PDFDocument, pages: [PDFPage], marked: [Int: Marked]) throws -> Bool {
        // 原来的字节是新文件的开头；PDFKit 和 Core Graphics 都打得开，页数一样。
        guard result.count > source.count, result.starts(with: source), let exported = try? PDFSource.open(result), exported.pageCount == pages.count,
              let provider = CGDataProvider(data: result as CFData), let other = CGPDFDocument(provider), other.numberOfPages == pages.count else { return false }

        // 每页的尺寸、方向，链接、表单和目录都和原来一样。
        let map = try PDFPageMap(original, keeping: Array(pages.indices))
        guard try PDFExportCheck.Expectation(map: map, outline: PDFExportOutline(original, map: map)).matches(exported) else { return false }
        guard PDFFormTree(exported).fields == PDFFormTree(original).fields else { return false }

        for (number, added) in marked {
            try Task.checkCancellation()
            let isRight = autoreleasepool { () -> Bool in
                guard let page = exported.page(at: number), looksRight(page, original: pages[number], added) else { return false }
                return PDFTextLayer.keeps(pages[number], in: page) && PDFTextLayer.shows(added.markups, added: page, to: pages[number])
            }
            guard isRight else { return false }
        }
        // 没加标注的页连对象都没碰，不会变；挑几页画出来看，防的是整份文件被读岔了。
        let untouched = pages.indices.filter { marked[$0] == nil }, step = max(1, untouched.count / 6)
        for number in stride(from: 0, to: untouched.count, by: step).map({ untouched[$0] }) {
            try Task.checkCancellation()
            let isSame = autoreleasepool { () -> Bool in
                guard let page = exported.page(at: number), let expected = PDFExportCheck.Picture(pages[number]) else { return false }
                return PDFExportCheck.looksRight(page, expected: expected, markups: []) && PDFTextLayer.keeps(pages[number], in: page)
            }
            guard isSame else { return false }
        }
        return true
    }

    /// 标注看得见，位置也对。
    private static func looksRight(_ page: PDFPage, original: PDFPage, _ added: Marked) -> Bool {
        let below = added.markups.filter { !added.raised.contains($0.id) }, above = added.markups.filter { added.raised.contains($0.id) }
        // 没有换过外观的栏：连注释一起画，和「原来的样子上面加标注」比。
        guard !added.covering.isEmpty else {
            guard let expected = PDFExportCheck.Picture(original, annotations: true, markups: added.markups) else { return false }
            return PDFExportCheck.looksRight(page, expected: expected, markups: added.markups, annotations: true)
        }
        // 换成透明底的栏，字和勾由 PDFKit 重画过，和原来差几笔，画在标注上面还会压住一点。所以分开看：
        // 页面内容对不对，留在内容里的标注有没有被挡住，放到最上面的那几项露没露出来。
        guard let content = PDFExportCheck.Picture(original, covering: added.covering, markups: below),
              PDFExportCheck.looksRight(page, expected: content, markups: below), !PDFCoveringAnnotations.hidesMarkup(on: page, markups: below) else { return false }
        guard !above.isEmpty else { return true }
        guard let expected = PDFExportCheck.Picture(original, annotations: true, markups: above),
              let actual = PDFExportCheck.Picture(page, annotations: true) else { return false }
        return above.allSatisfy { expected.matches(actual, in: $0.frame) }
    }
}
