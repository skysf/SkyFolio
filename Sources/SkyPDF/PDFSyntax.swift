import Foundation

/// PDF 文件的语法：一个一个往后读，值都原样留着字节，要改哪一项就只换那一项，别的不解释也不重写。
package enum PDFSyntax {
    package struct Reference: Hashable, Sendable {
        package let number: Int
        package var generation = 0

        package init(number: Int, generation: Int = 0) {
            self.number = number
            self.generation = generation
        }

        package var bytes: Data { Data("\(number) \(generation) R".utf8) }

        package init?(_ value: Data?) {
            guard let value else { return nil }
            var scanner = Scanner(value)
            guard let number = scanner.integer(), let generation = scanner.integer(), scanner.take("R"), scanner.isAtEnd, number > 0 else { return nil }
            self.init(number: number, generation: generation)
        }
    }

    package struct Dictionary {
        /// raw 是文件里原来的写法：名字可以用 #20 这种转义，写回去时照旧。
        fileprivate(set) var entries: [(key: String, raw: Data, value: Data)] = []

        package init() {}

        package subscript(key: String) -> Data? {
            get { entries.first { $0.key == key }?.value }
            set {
                switch (entries.firstIndex { $0.key == key }, newValue) {
                case (let index?, let value?): entries[index].value = value
                case (let index?, nil): entries.remove(at: index)
                case (nil, let value?): entries.append((key, Data("/\(key)".utf8), value))
                case (nil, nil): break
                }
            }
        }

        package var keys: [String] { entries.map(\.key) }
        package var bytes: Data {
            var output = Data("<<".utf8)
            for entry in entries { output += Data(" ".utf8) + entry.raw + Data(" ".utf8) + entry.value }
            return output + Data(" >>".utf8)
        }
    }

    // MARK: - 几种值

    package static func integer(_ value: Data?) -> Int? {
        guard let value else { return nil }
        var scanner = Scanner(value)
        guard let number = scanner.integer(), scanner.isAtEnd else { return nil }
        return number
    }

    package static func name(_ value: Data?) -> String? {
        guard let value else { return nil }
        var scanner = Scanner(value)
        return scanner.name()?.text
    }

    /// 列表里的各项，字节原样。
    package static func items(_ value: Data?) -> [Data]? { items(value, budget: nil) }

    static func items(_ value: Data?, budget: PDFReadBudget?) -> [Data]? {
        guard let value else { return nil }
        var scanner = Scanner(value, at: 0, budget: budget), items: [Data] = []
        guard scanner.take("[") else { return nil }
        while !scanner.take("]") {
            guard let item = scanner.value(), scanner.isAffordable(items.count) else { return nil }
            items.append(item)
        }
        return items
    }

    package static func numbers(_ value: Data?) -> [Double]? {
        guard let items = items(value) else { return nil }
        let numbers = items.compactMap { String(data: $0, encoding: .isoLatin1).flatMap(Double.init) }
        return numbers.count == items.count && numbers.allSatisfy(\.isFinite) ? numbers : nil
    }

    /// 带 FE FF 开头的是 UTF-16，不带的按 Latin-1 看（和 PDFDocEncoding 只差几个标点）。
    package static func text(_ value: Data?) -> String? {
        guard let value else { return nil }
        var scanner = Scanner(value)
        guard let bytes = scanner.string() else { return nil }
        if bytes.starts(with: [0xFE, 0xFF]) { return String(data: Data(bytes.dropFirst(2)), encoding: .utf16BigEndian) }
        return String(data: Data(bytes), encoding: .isoLatin1)
    }

    /// 全用十六进制写，不用管转义。
    package static func literal(_ text: String) -> Data {
        Data(("<FEFF" + text.utf16.map { String(format: "%04X", $0) }.joined() + ">").utf8)
    }

    package static func list(_ items: [Data]) -> Data {
        var output = Data("[".utf8)
        for item in items { output += Data(" ".utf8) + item }
        return output + Data(" ]".utf8)
    }

    /// 一段值里提到的全部引用。读不通返回 nil。
    package static func references(in value: Data) -> [Reference]? { references(in: value, budget: nil) }

    static func references(in value: Data, budget: PDFReadBudget?) -> [Reference]? {
        var scanner = Scanner(value, at: 0, budget: budget), found: [Reference] = []
        while !scanner.isAtEnd {
            guard let (_, reference) = scanner.nextToken() else { return nil }
            guard let reference else { continue }
            guard scanner.isAffordable(found.count) else { return nil }
            found.append(reference)
        }
        return found
    }

    /// 把一段值里的引用换掉，别的字节不动。有一处换不了就返回 nil。
    package static func replacingReferences(in value: Data, _ replace: (Reference) -> Reference?) -> Data? {
        var scanner = Scanner(value), output = Data(), copied = 0
        while !scanner.isAtEnd {
            guard let (range, reference) = scanner.nextToken() else { return nil }
            guard let reference else { continue }
            guard let replacement = replace(reference) else { return nil }
            output += scanner.data[copied..<range.lowerBound] + replacement.bytes
            copied = range.upperBound
        }
        return output + scanner.data[copied...]
    }

    // MARK: - 往后读

    package struct Scanner {
        let data: Data
        package var position: Int
        private var steps = 0
        private let budget: PDFReadBudget?

        /// data 要从 0 开始编号；切出来的一段会先复制成新的。
        package init(_ data: Data, at position: Int = 0) { self.init(data, at: position, budget: nil) }

        init(_ data: Data, at position: Int, budget: PDFReadBudget?) {
            self.data = data.startIndex == 0 ? data : Data(data)
            self.position = position
            self.budget = budget
        }

        private var byte: UInt8? { position >= 0 && position < data.count ? data[position] : nil }
        private static func isSpace(_ byte: UInt8) -> Bool { byte == 32 || byte == 10 || byte == 13 || byte == 9 || byte == 0 || byte == 12 }
        private static func isDelimiter(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "["), UInt8(ascii: "]"),
                 UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "/"), UInt8(ascii: "%"): true
            default: false
            }
        }
        private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }

        /// 空白和注释。正常只有一两个字节；一大片的要记账，正常文件里没有，所以往重里算：几十万个对象可以都指着同一片空白。
        package mutating func skipSpace() {
            let begin = position
            defer { if position - begin > 64 { _ = budget?.spend((position - begin) * 256) } }
            while let byte {
                if Self.isSpace(byte) { position += 1 } else if byte == UInt8(ascii: "%") {
                    while let byte = self.byte, byte != 10, byte != 13 { position += 1 }
                } else { return }
            }
        }

        package var isAtEnd: Bool {
            var copy = self
            copy.skipSpace()
            return copy.byte == nil
        }

        package mutating func take(_ word: String) -> Bool {
            let old = position
            skipSpace()
            for expected in word.utf8 {
                guard byte == expected else { position = old; return false }
                position += 1
            }
            return true
        }

        /// 不带正负号的整数。最多 15 位，不会溢出。
        package mutating func integer() -> Int? {
            let old = position
            skipSpace()
            var value = 0, digits = 0
            while let byte, Self.isDigit(byte) {
                digits += 1
                guard digits <= 15 else { position = old; return nil }
                value = value * 10 + Int(byte - 0x30)
                position += 1
            }
            if digits == 0 { position = old }
            return digits > 0 ? value : nil
        }

        /// 每隔几千步看一眼用户有没有取消：一个值可以有几十 MB。
        private mutating func isCancelled() -> Bool {
            steps &+= 1
            return steps & 4_095 == 0 && Task.isCancelled
        }

        /// 列表的第几项、字典的第几个键还读不读得起。几十 MB 就能写一千万项，每一项读进来都要占几十个字节；前几十项不算，
        /// 正常文件里到处是短的。
        func isAffordable(_ index: Int) -> Bool { index < 64 || budget?.spend(256) ?? true }

        /// 读过一个值，原样给出它的字节。
        package mutating func value() -> Data? {
            skipSpace()
            let begin = position
            return skip(depth: 0) ? Data(data[begin..<position]) : nil
        }

        /// 走过一个值，不抄它的字节：一层一层都抄的话，套得深的大字典要抄几十遍。depth 挡住套了几万层的坏东西。
        private mutating func skip(depth: Int) -> Bool {
            skipSpace()
            guard depth < 64, let first = byte, !isCancelled() else { return false }
            switch first {
            case UInt8(ascii: "["):
                position += 1
                var count = 0
                while !take("]") {
                    guard isAffordable(count), skip(depth: depth + 1) else { return false }
                    count += 1
                }
                return true
            case UInt8(ascii: "<"):
                guard position + 1 < data.count else { return false }
                return data[position + 1] == first ? entries(depth: depth + 1) { _, _ in } : string() != nil
            case UInt8(ascii: "("): return string() != nil
            case UInt8(ascii: "/"): return name() != nil
            case let byte where Self.isDelimiter(byte): return false
            default:
                _ = numberOrWord()
                return true
            }
        }

        package mutating func dictionary() -> Dictionary? {
            var dictionary = Dictionary()
            let data = data
            guard entries(depth: 0, { key, range in dictionary.entries.append((key.text, key.raw, Data(data[range]))) }) else { return nil }
            return dictionary
        }

        /// 一个字典里的每一项：键，和值占哪一段。
        private mutating func entries(depth: Int, _ found: ((text: String, raw: Data), Range<Int>) -> Void) -> Bool {
            guard take("<<") else { return false }
            var seen: Set<String> = []
            while !take(">>") {
                // 同一个键写了两遍，以哪个为准各家不一样：当作读不懂。
                guard isAffordable(seen.count), let key = name(), seen.insert(key.text).inserted else { return false }
                skipSpace()
                let begin = position
                guard skip(depth: depth + 1) else { return false }
                found(key, begin..<position)
            }
            return true
        }

        private mutating func word() { while let byte, !Self.isSpace(byte), !Self.isDelimiter(byte) { position += 1 } }

        /// 数、true 这些词；「12 0 R」是一个值，不是三个，这时给出引用。
        private mutating func numberOrWord() -> Reference? {
            let start = position
            word()
            let end = position
            guard end > start, data[start..<end].allSatisfy(Self.isDigit) else { return nil }
            var scanner = Scanner(data, at: start)
            guard let number = scanner.integer(), let generation = scanner.integer(), scanner.take("R"), number > 0 else { return nil }
            // R 后面还连着字母的不是引用。
            if let next = scanner.byte, !Self.isSpace(next), !Self.isDelimiter(next) { return nil }
            position = scanner.position
            return Reference(number: number, generation: generation)
        }

        /// 下一个记号占哪一段；是引用就一并给出来。
        mutating func nextToken() -> (Range<Int>, Reference?)? {
            skipSpace()
            let begin = position
            guard let first = byte, !isCancelled() else { return nil }
            var reference: Reference?
            switch first {
            case UInt8(ascii: "("): guard string() != nil else { return nil }
            case UInt8(ascii: "/"): guard name() != nil else { return nil }
            case UInt8(ascii: "<") where begin + 1 < data.count && data[begin + 1] != first: guard string() != nil else { return nil }
            case let byte where Self.isDelimiter(byte): position += 1
                if byte == UInt8(ascii: "<") || byte == UInt8(ascii: ">"), self.byte == byte { position += 1 }
            default: reference = numberOrWord()
            }
            return position > begin ? (begin..<position, reference) : nil
        }

        package mutating func name() -> (text: String, raw: Data)? {
            skipSpace()
            guard byte == UInt8(ascii: "/") else { return nil }
            let start = position
            position += 1
            word()
            let raw = Data(data[start..<position])
            var text: [UInt8] = [], index = 1
            while index < raw.count {
                if raw[index] == UInt8(ascii: "#"), index + 2 < raw.count, let high = Self.digit(raw[index + 1]), let low = Self.digit(raw[index + 2]) {
                    text.append(high << 4 | low)
                    index += 3
                } else {
                    text.append(raw[index])
                    index += 1
                }
            }
            return String(data: Data(text), encoding: .isoLatin1).map { ($0, raw) }
        }

        private static func digit(_ byte: UInt8) -> UInt8? { Character(UnicodeScalar(byte)).hexDigitValue.map(UInt8.init) }

        /// ( ) 或 < > 里的字节，转义已经还原。
        package mutating func string() -> [UInt8]? {
            skipSpace()
            guard let first = byte else { return nil }
            position += 1
            var bytes: [UInt8] = []
            if first == UInt8(ascii: "<") {
                var digits: [UInt8] = []
                while let byte, byte != UInt8(ascii: ">") {
                    guard !isCancelled() else { return nil }
                    position += 1
                    if Self.isSpace(byte) { continue }
                    guard let digit = Self.digit(byte) else { return nil }
                    digits.append(digit)
                }
                guard byte != nil else { return nil }
                position += 1
                if digits.count % 2 == 1 { digits.append(0) }
                return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
            }
            guard first == UInt8(ascii: "(") else { return nil }
            var nesting = 1
            while let byte {
                guard !isCancelled() else { return nil }
                position += 1
                switch byte {
                case UInt8(ascii: "("): nesting += 1
                case UInt8(ascii: ")"):
                    nesting -= 1
                    if nesting == 0 { return bytes }
                case UInt8(ascii: "\\"):
                    guard let escaped = escape() else { return nil }
                    bytes += escaped
                    continue
                default: break
                }
                bytes.append(byte)
            }
            return nil
        }

        private mutating func escape() -> [UInt8]? {
            guard let next = byte else { return nil }
            position += 1
            switch next {
            case UInt8(ascii: "n"): return [10]
            case UInt8(ascii: "r"): return [13]
            case UInt8(ascii: "t"): return [9]
            case UInt8(ascii: "b"): return [8]
            case UInt8(ascii: "f"): return [12]
            case 13:
                if byte == 10 { position += 1 }
                return []
            case 10: return []
            case 0x30...0x37:
                var code = Int(next - 0x30), digits = 1
                while digits < 3, let more = byte, (0x30...0x37).contains(more) { code = code * 8 + Int(more - 0x30); digits += 1; position += 1 }
                return [UInt8(truncatingIfNeeded: code)]
            default: return [next]
            }
        }
    }
}
