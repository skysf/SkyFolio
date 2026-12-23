import Foundation

/// 把另一份 PDF（系统刚写出来的）里的一串对象搬进要追加的那一段，号码重新编。字体的文字对照表顺手改好。
package struct PDFObjectImporter {
    let source: PDFObjectReader
    package let actualText: PDFActualText
    /// 改好的对照表。
    private let maps: [PDFSyntax.Reference: Data]
    private var moved: [PDFSyntax.Reference: PDFSyntax.Reference] = [:]

    package init(_ source: PDFObjectReader, pages: [PDFObjectReader.Page]) {
        self.source = source
        var actualText = PDFActualText(source, pages: pages), maps: [PDFSyntax.Reference: Data] = [:]
        // 先看哪些对照表改得了，再决定去掉哪些标记，两步要一致。没有对照表的字体会另写一份，总是成的。
        for (map, font) in PDFTextMap.fonts(in: source) {
            if let fixed = source.decoded(map).flatMap({ PDFTextMap.fixed($0, font: font.name, letters: actualText.letters(for: font.reference)) }) {
                maps[map] = fixed
            } else { actualText.unfixable.insert(font.reference) }
        }
        self.actualText = actualText
        self.maps = maps
    }

    /// 有字体的对照表读不懂，部首没法换回来：画面没事，搜索和复制说不准。
    package var hasUnfixableText: Bool { !actualText.unfixable.isEmpty }

    /// 返回换过号码的值；它牵出来的对象都放进 update。有一处搬不了就返回 nil。
    mutating func bring(_ value: Data, into update: inout PDFUpdate) -> Data? {
        var pending: [PDFSyntax.Reference] = []
        func renumbered(_ value: Data) -> Data? {
            PDFSyntax.replacingReferences(in: value) { reference in
                if let known = moved[reference] { return known }
                let new = update.reserve()
                moved[reference] = new
                pending.append(reference)
                return new
            }
        }
        guard let result = renumbered(value) else { return nil }
        while let reference = pending.popLast() {
            guard let new = moved[reference] else { return nil }
            if let (dictionary, raw) = source.stream(of: reference) {
                if let map = maps[reference] {
                    update.set(new, stream: map)
                    continue
                }
                guard let bytes = renumbered(dictionary.bytes) else { return nil }
                var scanner = PDFSyntax.Scanner(bytes)
                guard let dictionary = scanner.dictionary() else { return nil }
                update.set(new, stream: raw, dictionary)
            } else {
                // 占了号没写的对象，等于 null。
                guard var bytes = renumbered(source.value(of: reference) ?? Data("null".utf8)) else { return nil }
                let letters = actualText.letters(for: reference)
                var scanner = PDFSyntax.Scanner(bytes)
                if !letters.isEmpty, var font = scanner.dictionary(), font["ToUnicode"] == nil {
                    let map = update.reserve()
                    update.set(map, stream: PDFTextMap.new(letters))
                    font["ToUnicode"] = map.bytes
                    bytes = font.bytes
                }
                update.set(new, value: bytes)
            }
        }
        // 用户取消了的话，后面那些是当成空对象搬的。
        return source.isSpent ? nil : result
    }
}
