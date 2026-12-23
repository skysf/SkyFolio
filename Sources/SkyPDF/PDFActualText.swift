import Foundation

/// 系统画字时，从字形倒推不出是哪个字的（「口」和部首「⼝」同形，全角冒号没有对照），会在内容流里另外注明：
/// /Span << /ActualText (口) >> BDC … EMC。注明的是对的，可是中间夹着坐标变换，Poppler 一类的阅读器会把这些字的位置算错，
/// 「口门」拆到两行，就搜不到了（2026-12-24 实测）。
///
/// 所以把注明的字写进字体的对照表，再去掉这些标记。同一个字形注明过两个不同的字、别处不注明也在用，或者对照表改不了的，那几处照旧留着：
/// 去掉了标记、对照表又没补上，字看着还在，搜索和复制却全错了。
package struct PDFActualText {
    package typealias Letters = [[UInt8]: String]

    private struct Span {
        let opening: Range<Int>
        var closing: Range<Int>?
        let text: String
        var shows: [(font: PDFSyntax.Reference, codes: [[UInt8]])] = []
    }

    private let file: PDFObjectReader
    private var letters: [PDFSyntax.Reference: Letters] = [:]
    private var ambiguous: [PDFSyntax.Reference: Set<[UInt8]>] = [:]
    /// 对照表改不了的字体。
    var unfixable: Set<PDFSyntax.Reference> = []

    init(_ file: PDFObjectReader, pages: [PDFObjectReader.Page]) {
        self.file = file
        var unmarked: [PDFSyntax.Reference: Set<[UInt8]>] = [:]
        for page in pages {
            guard let content = PDFSyntax.Reference(page.value("Contents")).flatMap(file.decoded) else { continue }
            for span in spans(content, fonts(page), unmarked: &unmarked) ?? [] {
                for (font, code, text) in pairs(span) ?? [] {
                    if let known = letters[font]?[code], known != text { ambiguous[font, default: []].insert(code) }
                    letters[font, default: [:]][code] = text
                }
            }
        }
        // 别处不加标记也在用的字形，对照表里本来就是对的：泰文的「น้ำ」要注明，里面那个「า」在「ท่า」里不用。照着注明的改，「ท่า」就错了。
        for (font, codes) in unmarked { ambiguous[font, default: []].formUnion(codes.intersection((letters[font] ?? [:]).keys)) }
    }

    /// 要写进这个字体对照表的：字形号 → 字。
    func letters(for font: PDFSyntax.Reference) -> Letters {
        (letters[font] ?? [:]).filter { ambiguous[font]?.contains($0.key) != true }
    }

    /// 去掉标记的内容流；没有可去的返回 nil。
    package func cleaned(_ page: PDFObjectReader.Page) -> Data? {
        var unmarked: [PDFSyntax.Reference: Set<[UInt8]>] = [:]
        guard let content = PDFSyntax.Reference(page.value("Contents")).flatMap(file.decoded), let spans = spans(content, fonts(page), unmarked: &unmarked) else { return nil }
        var output = Data(), copied = 0
        let removable = spans.filter { span in
            span.closing != nil && (pairs(span)?.allSatisfy { !unfixable.contains($0.font) && ambiguous[$0.font]?.contains($0.code) != true } ?? false)
        }
        for range in removable.flatMap({ [$0.opening, $0.closing!] }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            output += content[copied..<range.lowerBound]
            copied = range.upperBound
        }
        return removable.isEmpty ? nil : output + content[copied...]
    }

    private func fonts(_ page: PDFObjectReader.Page) -> [String: PDFSyntax.Reference] {
        guard let resources = file.dictionary(page.value("Resources")), let fonts = file.dictionary(resources["Font"]) else { return [:] }
        return Dictionary(uniqueKeysWithValues: fonts.keys.compactMap { name in PDFSyntax.Reference(fonts[name]).map { (name, $0) } })
    }

    /// 一处标记里，每个字形对应哪个字。数目对不上，说不清谁是谁，返回 nil。
    private func pairs(_ span: Span) -> [(font: PDFSyntax.Reference, code: [UInt8], text: String)]? {
        let codes = span.shows.flatMap { show in show.codes.map { (show.font, $0) } }, scalars = span.text.unicodeScalars.map(String.init)
        guard !codes.isEmpty else { return nil }
        if codes.count == 1 { return [(codes[0].0, codes[0].1, span.text)] }
        guard codes.count == scalars.count else { return nil }
        return zip(codes, scalars).map { ($0.0, $0.1, $1) }
    }

    /// 内容流里所有的标记，和各自画了哪些字形；没有标记的字形记在 unmarked 里。读不通返回 nil。
    private func spans(_ content: Data, _ fonts: [String: PDFSyntax.Reference], unmarked: inout [PDFSyntax.Reference: Set<[UInt8]>]) -> [Span]? {
        var scanner = PDFSyntax.Scanner(content), spans: [Span] = [], open: [Int?] = [], font: PDFSyntax.Reference?
        var names: [String] = [], strings: [[UInt8]] = []
        while !scanner.isAtEnd {
            scanner.skipSpace()
            let begin = scanner.position
            if scanner.take("/Span"), let marks = scanner.dictionary(), scanner.take("BDC") {
                if let text = PDFSyntax.text(marks["ActualText"]), !text.isEmpty {
                    open.append(spans.count)
                    spans.append(Span(opening: begin..<scanner.position, text: text))
                } else { open.append(nil) }
                continue
            }
            scanner.position = begin
            if let name = scanner.name() { names.append(name.text); continue }
            scanner.position = begin
            guard let (range, _) = scanner.nextToken() else { return nil }
            let word = content[range]
            if word.first == UInt8(ascii: "(") || (word.first == UInt8(ascii: "<") && word.count > 2) {
                var inner = PDFSyntax.Scanner(Data(word))
                if let bytes = inner.string() { strings.append(bytes) }
                continue
            }
            switch String(data: word, encoding: .isoLatin1) ?? "" {
            case "Tf": font = names.last.flatMap { fonts[$0] }
            case "Tj", "TJ", "'", "\"":
                if let font {
                    let width = PDFSyntax.name(file.dictionary(of: font)?["Subtype"]) == "Type0" ? 2 : 1
                    let codes = strings.flatMap { bytes in stride(from: 0, to: bytes.count - bytes.count % width, by: width).map { Array(bytes[$0..<($0 + width)]) } }
                    if let index = open.last ?? nil { spans[index].shows.append((font, codes)) } else { unmarked[font, default: []].formUnion(codes) }
                }
            case "BDC", "BMC": open.append(nil)
            case "EMC": if let index = open.popLast() ?? nil { spans[index].closing = range }
            // 数和括号是参数，还没到动作。
            case let text where text == "[" || text == "]" || text.first?.isNumber == true || text.first == "-" || text.first == ".": continue
            default: break
            }
            names = []
            strings = []
        }
        return spans
    }
}
