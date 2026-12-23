import Foundation

/// 系统刚写出来的 PDF，按字节看里面的对象，再在末尾补几个。PDFKit 和 Core Graphics 都不告诉对象号，只能自己看。
///
/// 只认系统现在写的那一种格式：传统的 xref、没有压缩的对象、没有加密、没有追加过。别的一律返回 nil，由调用方放弃补写，
/// 不猜。所以这里不是通用的 PDF 解析器，别拿它去读用户的原文件。
struct PDFWrittenFile {
    struct Dictionary {
        fileprivate(set) var entries: [(key: String, value: Data)] = []

        subscript(key: String) -> Data? {
            get { entries.first { $0.key == key }?.value }
            set {
                let index = entries.firstIndex { $0.key == key }
                switch (index, newValue) {
                case (let index?, let value?): entries[index].value = value
                case (let index?, nil): entries.remove(at: index)
                case (nil, let value?): entries.append((key, value))
                case (nil, nil): break
                }
            }
        }

        var bytes: Data { entries.reduce(Data("<<".utf8)) { $0 + Data(" /\($1.key) ".utf8) + $1.value } + Data(" >>".utf8) }
    }

    private let data: Data
    private let offsets: [Int]
    private let start: Int
    private let trailer: Dictionary
    let root: Int
    /// 下一个没用过的对象号。
    var nextNumber: Int { offsets.count }

    init?(_ pdf: Data) {
        guard pdf.startIndex == 0, let marker = pdf.range(of: Data("startxref".utf8), options: .backwards, in: max(0, pdf.count - 1024)..<pdf.count) else { return nil }
        data = pdf
        var scanner = Scanner(data: pdf, position: marker.upperBound)
        guard let start = scanner.integer() else { return nil }
        scanner = Scanner(data: pdf, position: start)
        guard scanner.take("xref") else { return nil }
        var offsets: [Int] = []
        // 一般只有一段，从 0 到最后；分成几段写也认。
        while !scanner.take("trailer") {
            guard let first = scanner.integer(), let count = scanner.integer(), first + count <= pdf.count else { return nil }
            scanner.skipSpace()
            // 每一条固定 20 字节：偏移、代数、在用还是空着。
            let table = scanner.position
            guard count <= (pdf.count - table) / 20 else { return nil }
            if offsets.count < first + count { offsets += Array(repeating: -1, count: first + count - offsets.count) }
            for index in 0..<count {
                var entry = Scanner(data: pdf, position: table + index * 20)
                guard let offset = entry.integer(), let generation = entry.integer() else { return nil }
                // 指不到对象的号当它空着，不因为一个就放弃整份：系统给字体占了号，发现装不下它的字形又另起一个，
                // 原来那个就只剩偏移 0（2026-12-24 实测；哪些字体会这样，要看机器上装了什么，本机和 CI 就不一样）。
                // 用得到的对象读不出来时，value(of:) 给 nil，补登记照样会放弃。
                var object = Scanner(data: pdf, position: offset)
                let isWritten = entry.take("n") && generation == 0 && object.integer() == first + index && object.integer() == 0 && object.take("obj")
                if isWritten { offsets[first + index] = offset }
            }
            scanner.position = table + count * 20
        }
        guard let trailer = scanner.dictionary(), trailer["Prev"] == nil, trailer["Encrypt"] == nil, trailer["XRefStm"] == nil,
              let root = trailer["Root"].flatMap(Self.reference) else { return nil }
        self.offsets = offsets
        self.start = start
        self.trailer = trailer
        self.root = root
    }

    /// 某个对象的值；数据流给出它前面的字典。
    func value(of number: Int) -> Data? {
        guard offsets.indices.contains(number), offsets[number] >= 0 else { return nil }
        var scanner = Scanner(data: data, position: offsets[number])
        guard scanner.integer() == number, scanner.integer() == 0, scanner.take("obj") else { return nil }
        return scanner.value()
    }

    /// 值是引用就取出它指的对象。
    func resolved(_ value: Data) -> Data? { Self.reference(value).map { self.value(of: $0) } ?? value }

    func dictionary(_ value: Data?) -> Dictionary? {
        guard let value = value.flatMap(resolved) else { return nil }
        var scanner = Scanner(data: value, position: 0)
        return scanner.dictionary()
    }

    func dictionary(of number: Int) -> Dictionary? { dictionary(value(of: number)) }

    /// 列表里全是引用才算数。
    func references(_ value: Data?) -> [Int]? {
        guard let value = value.flatMap(resolved) else { return nil }
        var scanner = Scanner(data: value, position: 0), found: [Int] = []
        guard scanner.take("[") else { return nil }
        while !scanner.take("]") {
            guard let item = scanner.value(), let number = Self.reference(item) else { return nil }
            found.append(number)
        }
        return found
    }

    static func reference(_ value: Data) -> Int? {
        var scanner = Scanner(data: Data(value), position: 0)
        guard let number = scanner.integer(), scanner.integer() == 0, scanner.take("R"), number > 0 else { return nil }
        return number
    }

    /// 原来的字节一个不动，在末尾补上新的和改过的对象（PDF 的增量更新）。写完逐个核对新的 xref 指得准。
    func appending(_ objects: [Int: Dictionary]) -> Data? {
        guard !objects.isEmpty else { return nil }
        var output = data, added: [(number: Int, offset: Int)] = []
        if output.last != 0x0A { output.append(0x0A) }
        for (number, dictionary) in objects.sorted(by: { $0.key < $1.key }) {
            added.append((number, output.count))
            output += Data("\(number) 0 obj\n".utf8) + dictionary.bytes + Data("\nendobj\n".utf8)
        }
        let table = output.count
        output += Data("xref\n".utf8)
        // 号码连着的写成一段。
        var index = 0
        while index < added.count {
            var end = index + 1
            while end < added.count, added[end].number == added[end - 1].number + 1 { end += 1 }
            output += Data("\(added[index].number) \(end - index)\n".utf8)
            for entry in added[index..<end] { output += Data(String(format: "%010d 00000 n \n", entry.offset).utf8) }
            index = end
        }
        var trailer = trailer
        trailer["Size"] = Data("\(max(offsets.count, (added.last?.number ?? 0) + 1))".utf8)
        trailer["Prev"] = Data("\(start)".utf8)
        output += Data("trailer\n".utf8) + trailer.bytes + Data("\nstartxref\n\(table)\n%%EOF\n".utf8)

        for entry in added {
            var scanner = Scanner(data: output, position: entry.offset)
            guard scanner.integer() == entry.number, scanner.integer() == 0, scanner.take("obj"), scanner.dictionary() != nil,
                  scanner.take("endobj") else { return nil }
        }
        return output
    }

    // MARK: - 文字

    /// PDF 里的文字：带 FE FF 开头的是 UTF-16，不带的按 Latin-1 看（和 PDFDocEncoding 只差几个标点）。
    static func text(_ value: Data) -> String? {
        var scanner = Scanner(data: Data(value), position: 0)
        guard let bytes = scanner.string() else { return nil }
        if bytes.starts(with: [0xFE, 0xFF]) { return String(data: Data(bytes.dropFirst(2)), encoding: .utf16BigEndian) }
        return String(data: Data(bytes), encoding: .isoLatin1)
    }

    /// 全用十六进制写，不用管转义。
    static func literal(_ text: String) -> Data {
        Data(("<FEFF" + text.utf16.map { String(format: "%04X", $0) }.joined() + ">").utf8)
    }

    /// 一个一个往后读。
    struct Scanner {
        let data: Data
        var position: Int

        private var byte: UInt8? { position >= 0 && position < data.count ? data[position] : nil }
        private static func isSpace(_ byte: UInt8) -> Bool { [0, 9, 10, 12, 13, 32].contains(byte) }
        private static func isDelimiter(_ byte: UInt8) -> Bool { "()<>[]{}/%".utf8.contains(byte) }

        mutating func skipSpace() { while let byte, Self.isSpace(byte) { position += 1 } }

        mutating func take(_ word: String) -> Bool {
            let old = position
            skipSpace()
            let expected = Array(word.utf8)
            guard position >= 0, position + expected.count <= data.count, data[position..<(position + expected.count)].elementsEqual(expected) else {
                position = old
                return false
            }
            position += expected.count
            return true
        }

        mutating func integer() -> Int? {
            skipSpace()
            var value = 0, digits = 0
            while let byte, (0x30...0x39).contains(byte), digits < 18 { value = value * 10 + Int(byte - 0x30); digits += 1; position += 1 }
            return digits > 0 ? value : nil
        }

        /// 读过一个值，原样给出它的字节。depth 挡住套了几万层的坏东西。
        mutating func value(depth: Int = 0) -> Data? {
            skipSpace()
            let begin = position
            guard depth < 64, let first = byte else { return nil }
            switch first {
            case UInt8(ascii: "["):
                position += 1
                while !take("]") { guard value(depth: depth + 1) != nil else { return nil } }
            case UInt8(ascii: "<"):
                guard position + 1 < data.count else { return nil }
                if data[position + 1] == first { guard dictionary(depth: depth + 1) != nil else { return nil } } else { guard string() != nil else { return nil } }
            case UInt8(ascii: "("): guard string() != nil else { return nil }
            case UInt8(ascii: "/"): guard name() != nil else { return nil }
            case let byte where Self.isDelimiter(byte): return nil
            default:
                let start = position
                word()
                // 「12 0 R」是一个值，不是三个。
                let end = position
                if data[start..<end].allSatisfy({ (0x30...0x39).contains($0) }) {
                    skipSpace()
                    let second = position
                    word()
                    if position > second, data[second..<position].allSatisfy({ (0x30...0x39).contains($0) }), take("R") { break }
                    position = end
                }
            }
            return Data(data[begin..<position])
        }

        mutating func dictionary(depth: Int = 0) -> PDFWrittenFile.Dictionary? {
            guard take("<<") else { return nil }
            var dictionary = PDFWrittenFile.Dictionary()
            while !take(">>") {
                skipSpace()
                guard let key = name(), let value = value(depth: depth + 1) else { return nil }
                dictionary.entries.append((key, value))
            }
            return dictionary
        }

        private mutating func word() { while let byte, !Self.isSpace(byte), !Self.isDelimiter(byte) { position += 1 } }

        private mutating func name() -> String? {
            guard byte == UInt8(ascii: "/") else { return nil }
            position += 1
            let start = position
            word()
            return String(data: Data(data[start..<position]), encoding: .isoLatin1)
        }

        /// ( ) 或 < > 里的字节，转义已经还原。
        mutating func string() -> [UInt8]? {
            skipSpace()
            guard let first = byte else { return nil }
            position += 1
            var bytes: [UInt8] = []
            if first == UInt8(ascii: "<") {
                var digits: [UInt8] = []
                while let byte, byte != UInt8(ascii: ">") {
                    position += 1
                    if Self.isSpace(byte) { continue }
                    guard let digit = Character(UnicodeScalar(byte)).hexDigitValue else { return nil }
                    digits.append(UInt8(digit))
                }
                guard byte != nil else { return nil }
                position += 1
                if digits.count % 2 == 1 { digits.append(0) }
                return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
            }
            guard first == UInt8(ascii: "(") else { return nil }
            var nesting = 1
            while let byte {
                position += 1
                switch byte {
                case UInt8(ascii: "("): nesting += 1
                case UInt8(ascii: ")"):
                    nesting -= 1
                    if nesting == 0 { return bytes }
                case UInt8(ascii: "\\"):
                    guard let next = self.byte else { return nil }
                    position += 1
                    switch next {
                    case UInt8(ascii: "n"): bytes.append(10)
                    case UInt8(ascii: "r"): bytes.append(13)
                    case UInt8(ascii: "t"): bytes.append(9)
                    case UInt8(ascii: "b"): bytes.append(8)
                    case UInt8(ascii: "f"): bytes.append(12)
                    case 13: if self.byte == 10 { position += 1 }
                    case 10: break
                    case 0x30...0x37:
                        var code = Int(next - 0x30), digits = 1
                        while digits < 3, let more = self.byte, (0x30...0x37).contains(more) { code = code * 8 + Int(more - 0x30); digits += 1; position += 1 }
                        bytes.append(UInt8(truncatingIfNeeded: code))
                    default: bytes.append(next)
                    }
                    continue
                default: break
                }
                bytes.append(byte)
            }
            return nil
        }
    }
}
