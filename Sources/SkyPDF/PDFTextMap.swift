import Foundation

/// 字体的文字对照表（ToUnicode）：哪个字形是什么字，搜索和复制靠它。
///
/// 系统写 PDF 时从字形倒推，「口」和部首「⼝」是同一个字形，它常挑中部首：看着一样，搜「港口」找不到。
/// 这里把部首换回普通汉字，按字体区分（见 PDFRadicals）。
enum PDFTextMap {
    struct Font {
        let reference: PDFSyntax.Reference
        /// 去掉了子集前缀。
        let name: String
    }

    /// 对照表是哪个对象 → 哪个字体用它。
    static func fonts(in file: PDFObjectReader) -> [PDFSyntax.Reference: Font] {
        var fonts: [PDFSyntax.Reference: Font] = [:]
        for number in 1..<max(2, file.nextNumber) {
            let reference = PDFSyntax.Reference(number: number)
            guard let font = file.dictionary(of: reference), let map = PDFSyntax.Reference(font["ToUnicode"]) else { continue }
            let name = PDFSyntax.name(file.resolved(font["BaseFont"])) ?? ""
            fonts[map] = Font(reference: reference, name: name.split(separator: "+", maxSplits: 1).last.map(String.init) ?? name)
        }
        return fonts
    }

    /// 改好的对照表；没有要改的，或者读不懂，返回 nil。letters 是确切知道的字形号 → 字，以它为准。
    static func plain(_ map: Data, font: String, letters: PDFActualText.Letters = [:]) -> Data? {
        guard let output = rewritten(map, font: font, letters: letters), output != map else { return nil }
        return output
    }

    /// 字体原来没有对照表，给它写一份，只写知道的那几个字。
    static func new(_ letters: PDFActualText.Letters) -> Data {
        let width = letters.keys.first?.count ?? 1
        return Data("""
            /CIDInit /ProcSet findresource begin
            12 dict begin
            begincmap
            /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
            /CMapName /Adobe-Identity-UCS def
            /CMapType 2 def
            1 begincodespacerange
            <\(String(repeating: "00", count: width))> <\(String(repeating: "FF", count: width))>
            endcodespacerange

            """.utf8) + section(letters) + Data("endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n".utf8)
    }

    /// 一段最多一百条。
    private static func section(_ letters: PDFActualText.Letters) -> Data {
        let lines = letters.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { hex($0.key) + Data(" ".utf8) + hex(utf16($0.value)) + Data("\n".utf8) }
        return stride(from: 0, to: lines.count, by: 100).reduce(Data()) { output, start in
            let part = lines[start..<min(lines.count, start + 100)]
            return output + Data("\(part.count) beginbfchar\n".utf8) + part.reduce(Data(), +) + Data("endbfchar\n".utf8)
        }
    }

    private static func rewritten(_ map: Data, font: String, letters: PDFActualText.Letters) -> Data? {
        var output = Data(), scanner = PDFSyntax.Scanner(map), copied = 0, missing = letters
        func plain(_ code: [UInt8], _ target: [UInt8]) -> [UInt8]? {
            guard let letter = missing.removeValue(forKey: code) else { return self.plain(target, font: font) }
            let known = utf16(letter)
            return known == target ? nil : known
        }
        /// 从 start 起换成 bytes，前面还没抄的照抄。
        func replace(_ range: Range<Int>, _ bytes: Data) {
            output += map[(map.startIndex + copied)..<(map.startIndex + range.lowerBound)] + bytes
            copied = range.upperBound
        }
        while let (isRange, start) = nextSection(map, from: scanner.position) {
            scanner.position = start
            while !scanner.take("end") {
                guard let low = scanner.string() else { return nil }
                guard isRange else {
                    scanner.skipSpace()
                    let begin = scanner.position
                    guard let target = scanner.string() else { return nil }
                    if let better = plain(low, target) { replace(begin..<scanner.position, hex(better)) }
                    continue
                }
                guard let high = scanner.string() else { return nil }
                scanner.skipSpace()
                let begin = scanner.position
                if scanner.take("[") {
                    var offset = 0
                    while !scanner.take("]") {
                        scanner.skipSpace()
                        let begin = scanner.position
                        guard let target = scanner.string() else { return nil }
                        if let better = plain(adding(offset, to: low), target) { replace(begin..<scanner.position, hex(better)) }
                        offset += 1
                    }
                    continue
                }
                guard let first = scanner.string(), let count = span(low, high) else { return nil }
                // 一段连着的字形对着一段连着的字：中间有要改的就只能一个一个写。
                let targets = (0..<count).map { adding($0, to: first) }
                let better = targets.enumerated().map { plain(adding($0.offset, to: low), $0.element) }
                if better.contains(where: { $0 != nil }) {
                    let all = zip(better, targets).reduce(Data()) { $0 + hex($1.0 ?? $1.1) }
                    replace(begin..<scanner.position, count == 1 ? all : Data("[".utf8) + all + Data("]".utf8))
                }
            }
        }
        // 对照表里没提到的字，补在最后。
        guard !missing.isEmpty else { return output + map[(map.startIndex + copied)...] }
        guard let end = map.range(of: Data("endcmap".utf8), options: .backwards)?.lowerBound, end >= map.startIndex + copied else { return nil }
        return output + map[(map.startIndex + copied)..<end] + section(missing) + map[end...]
    }

    private static func nextSection(_ map: Data, from position: Int) -> (isRange: Bool, start: Int)? {
        let rest = (map.startIndex + position)..<map.endIndex
        let single = map.range(of: Data("beginbfchar".utf8), in: rest), range = map.range(of: Data("beginbfrange".utf8), in: rest)
        switch (single, range) {
        case (let single?, let range?): return single.lowerBound < range.lowerBound ? (false, single.upperBound - map.startIndex) : (true, range.upperBound - map.startIndex)
        case (let single?, nil): return (false, single.upperBound - map.startIndex)
        case (nil, let range?): return (true, range.upperBound - map.startIndex)
        case (nil, nil): return nil
        }
    }

    /// 一段里有几个字形。规范说只有最后一个字节在变。
    private static func span(_ low: [UInt8], _ high: [UInt8]) -> Int? {
        guard low.count == high.count, let first = low.last, let last = high.last, low.dropLast() == high.dropLast(), first <= last else { return nil }
        return Int(last - first) + 1
    }

    private static func adding(_ offset: Int, to target: [UInt8]) -> [UInt8] {
        guard target.count >= 2 else { return target.map { UInt8(truncatingIfNeeded: Int($0) + offset) } }
        let last = (Int(target[target.count - 2]) << 8 | Int(target[target.count - 1])) + offset
        return target.dropLast(2) + [UInt8(truncatingIfNeeded: last >> 8), UInt8(truncatingIfNeeded: last)]
    }

    private static func plain(_ target: [UInt8], font: String) -> [UInt8]? {
        guard let text = String(data: Data(target), encoding: .utf16BigEndian) else { return nil }
        let plain = PDFRadicals.plain(text, font: font)
        return plain == text ? nil : utf16(plain)
    }

    private static func utf16(_ text: String) -> [UInt8] { text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] } }

    private static func hex(_ bytes: [UInt8]) -> Data { Data(("<" + bytes.map { String(format: "%02X", $0) }.joined() + ">").utf8) }
}
