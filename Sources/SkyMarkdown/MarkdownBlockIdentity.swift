import Foundation
import SkyDocs
import SkyText

public struct MarkdownSourceChange: Sendable {
    public let old: NSRange
    public let newLength: Int

    public init(old: NSRange, newLength: Int) {
        self.old = old
        self.newLength = newLength
    }
}

extension MarkdownDocumentContent {
    /// 没碰到的原文行即使移了位置也沿用块编号。删掉的编号这次打开期间不重用，避免旧的 expect 找到另一处同样的文字。
    public func retainingIDs(from previous: MarkdownDocumentContent?, oldText: String, newText: String,
                             changes: [[MarkdownSourceChange]?], counters: inout [Character: Int]) -> MarkdownDocumentContent {
        let oldLines = MarkdownLineIndex(oldText)
        let newLines = MarkdownLineIndex(newText)
        let missingRange = changes.contains { $0 == nil }
        let precise = changes.compactMap { $0 }
        let fallback = OriginalText.editorDifference(from: oldText, to: newText).map {
            [MarkdownSourceChange(old: $0.old, newLength: $0.new.length)]
        } ?? []
        let groups = missingRange ? [fallback] : precise
        let before = previous?.model.blocks ?? []
        let repeated = missingRange
            ? Dictionary(grouping: before, by: { Data($0.markdown.utf8) }).filter { $0.value.count > 1 }
            : [:]
        var available: [Int: [DocumentBlock]] = [:]
        for block in before {
            if let prefix = block.id.first, let number = Int(block.id.dropFirst()) {
                counters[prefix] = max(counters[prefix, default: 0], number)
            }
            guard let lines = block.lines, var range = oldLines.range(of: lines),
                  repeated[Data(block.markdown.utf8)] == nil else { continue }
            var crossed = false
            for group in groups {
                var shift = 0
                for change in group {
                    if NSMaxRange(change.old) <= range.location {
                        shift += change.newLength - change.old.length
                    } else if change.old.location < NSMaxRange(range) {
                        crossed = true
                        break
                    }
                }
                if crossed { break }
                range.location += shift
            }
            if !crossed { available[range.location, default: []].append(block) }
        }

        var mapping: [String: String] = [:]
        let blocks = model.blocks.map { block -> DocumentBlock in
            var reuse: String?
            if let lines = block.lines, let range = newLines.range(of: lines), var sameLine = available[range.location],
               let match = sameLine.firstIndex(where: { $0.kind == block.kind && $0.markdown.utf8.elementsEqual(block.markdown.utf8) }) {
                reuse = sameLine.remove(at: match).id
                available[range.location] = sameLine
            }
            let id: String
            if let reuse { id = reuse }
            else {
                let prefix = block.id.first ?? "b"
                counters[prefix, default: 0] += 1
                id = "\(prefix)\(counters[prefix]!)"
            }
            mapping[block.id] = id
            return DocumentBlock(id: id, kind: block.kind, text: block.text, markdown: block.markdown,
                                 lines: block.lines, level: block.level, table: block.table)
        }
        let annotations = model.annotations.map {
            DocumentAnnotation(id: $0.id, kind: $0.kind, text: $0.text, anchors: $0.anchors.map { mapping[$0] ?? $0 },
                               author: $0.author, date: $0.date, change: $0.change)
        }
        let html = NSMutableString(string: bodyHTML)
        let matches = Self.blockReferences.matches(in: bodyHTML, range: NSRange(location: 0, length: html.length))
        for match in matches.reversed() {
            let range = match.range(at: 1)
            if let id = mapping[html.substring(with: range)] { html.replaceCharacters(in: range, with: id) }
        }
        let rewrittenImages = Dictionary(uniqueKeysWithValues: images.map { (mapping[$0.key] ?? $0.key, $0.value) })
        return MarkdownDocumentContent(model: DocumentModel(blocks: blocks, annotations: annotations, unreadable: model.unreadable),
                                      bodyHTML: html as String, images: rewrittenImages, links: links)
    }

    private static let blockReferences = try! NSRegularExpression(
        pattern: #"(?:data-block="|skyfolio-image://local/|skyfolio-image-link://document/)([bti][0-9]+)""#)
}
