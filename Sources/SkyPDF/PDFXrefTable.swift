import Foundation

/// 一份 PDF 的全部 xref，从最后一段顺着 Prev 往回合成一张。新的盖旧的。
struct PDFXrefTable {
    enum Entry: Equatable {
        case free
        case offset(Int, generation: Int)
        case packed(stream: Int, index: Int)
    }

    /// 比 Acrobat 自己的上限低一些，挡住号码写得离谱、一读就要几个 GB 内存的坏文件。
    static let maximumObjects = 3_000_000
    private static let maximumSections = 4_096

    /// 下标是对象号，nil 是哪一段都没提到。
    private(set) var entries: [Entry?] = []
    /// 每一条是从第几段读来的，下标和上面一样。
    private var sections: [UInt16] = []
    private var section: UInt16 = 0
    /// 正在读的是补充的那一段，和它同一版的表里已经有了不一样的登记。
    private var isExtra = false, isContradicted = false
    private(set) var trailer = PDFSyntax.Dictionary()
    private(set) var style = PDFObjectReader.Style.table
    private let data: Data
    private let budget: PDFReadBudget
    /// 一条登记按多少字节算。它只占 3 到 20 个字节，读进来却要记两份、还要核对一次。
    private static let entryCost = 64

    init?(_ data: Data, start: Int, budget: PDFReadBudget) {
        self.data = data
        self.budget = budget
        var next: Int? = start, seen: Set<Int> = [], extras: Set<Int> = []
        while let position = next {
            // 指回看过的一段会没完没了。
            guard seen.insert(position).inserted, seen.count <= Self.maximumSections, position > 0, position < data.count else { return nil }
            var scanner = PDFSyntax.Scanner(data, at: position, budget: budget)
            let isTable = scanner.take("xref")
            var freed: [Int] = []
            section = UInt16(seen.count)
            guard let section = isTable ? readTable(&scanner, &freed) : readStream(at: position) else { return nil }
            if seen.count == 1 {
                trailer = section
                style = isTable ? .table : .stream
            }
            // 混着写的：压起来的对象在表里写成空着（老软件就当没有），真正的位置在另一段 xref 流里。所以表里空着的，
            // 要等看过那一段才算数。几版都指着同一段的，读一次就够。
            if isTable, let extra = section["XRefStm"] {
                guard let position = PDFSyntax.integer(extra), position > 0, position < data.count else { return nil }
                if extras.insert(position).inserted {
                    isExtra = true
                    // 表里说在用、补充的也说在用，指的却不是同一个：规范听表的，不照规范来的阅读器会取另一个，改哪个都可能改错。
                    guard readStream(at: position) != nil, !isContradicted else { return nil }
                    isExtra = false
                }
            }
            for number in freed { record(number, .free) }
            guard let previous = section["Prev"] else { break }
            guard let position = PDFSyntax.integer(previous) else { return nil }
            next = position
        }
    }

    /// 号码第一次出现才记：从新往旧读，先读到的就是最新的。
    private mutating func record(_ number: Int, _ entry: Entry) {
        if number >= entries.count {
            sections += Array(repeating: 0, count: number + 1 - entries.count)
            entries += Array(repeating: nil, count: number + 1 - entries.count)
        }
        guard let known = entries[number] else {
            entries[number] = entry
            sections[number] = section
            return
        }
        if isExtra, sections[number] == section, entry != .free, known != entry { isContradicted = true }
    }

    /// freed 是表里写着空的那些号码。
    private mutating func readTable(_ scanner: inout PDFSyntax.Scanner, _ freed: inout [Int]) -> PDFSyntax.Dictionary? {
        while !scanner.take("trailer") {
            guard let first = scanner.integer(), let count = scanner.integer(), first + count <= Self.maximumObjects else { return nil }
            scanner.skipSpace()
            guard budget.spend(16) else { return nil }
            // 每一条固定 20 字节：偏移 10 位、代数 5 位、在用还是空着，各隔一个空格。宽度不对的，别的软件也要修复才读得了。
            let table = scanner.position
            guard count <= (data.count - table) / 20 else { return nil }
            for index in 0..<count {
                if index % 1_024 == 0 { guard budget.spend(min(count - index, 1_024) * Self.entryCost) else { return nil } }
                let line = table + index * 20
                guard let offset = digits(line, 10), data[line + 10] == 32, let generation = digits(line + 11, 5), data[line + 16] == 32 else { return nil }
                switch data[line + 17] {
                case UInt8(ascii: "n"): record(first + index, .offset(offset, generation: generation))
                case UInt8(ascii: "f"): freed.append(first + index)
                default: return nil
                }
            }
            scanner.position = table + count * 20
        }
        return scanner.dictionary()
    }

    private func digits(_ start: Int, _ count: Int) -> Int? {
        var value = 0
        for index in start..<(start + count) {
            guard (0x30...0x39).contains(data[index]) else { return nil }
            value = value * 10 + Int(data[index] - 0x30)
        }
        return value
    }

    private mutating func readStream(at position: Int) -> PDFSyntax.Dictionary? {
        var scanner = PDFSyntax.Scanner(data, at: position, budget: budget)
        // 长度、压缩这些都要直接写在字典里：xref 还没读出来，引用没处找。
        guard scanner.integer() != nil, scanner.integer() != nil, scanner.take("obj"),
              let (dictionary, raw) = PDFObjectReader.stream(&scanner, in: data, budget: budget, length: { PDFSyntax.integer($0) }),
              PDFSyntax.name(dictionary["Type"]) == "XRef",
              let content = PDFStreamDecoder.decode(raw, dictionary, budget: budget, resolve: { PDFSyntax.Reference($0) == nil ? $0 : nil }),
              let widths = PDFSyntax.items(dictionary["W"], budget: budget)?.compactMap({ PDFSyntax.integer($0) }), widths.count == 3, widths.allSatisfy({ $0 <= 8 }),
              let size = PDFSyntax.integer(dictionary["Size"]), size <= Self.maximumObjects else { return nil }
        let ranges: [Int]
        if let index = dictionary["Index"] {
            guard let numbers = PDFSyntax.items(index, budget: budget)?.compactMap({ PDFSyntax.integer($0) }), numbers.count % 2 == 0 else { return nil }
            ranges = numbers
        } else { ranges = [0, size] }
        let bytes = [UInt8](content), width = widths.reduce(0, +)
        guard width > 0 else { return nil }
        var position = 0
        func field(_ index: Int, _ start: Int) -> Int? {
            var value = 0
            for byte in bytes[start..<(start + widths[index])] {
                guard value < 1 << 48 else { return nil }
                value = value << 8 | Int(byte)
            }
            return value
        }
        for pair in stride(from: 0, to: ranges.count, by: 2) {
            guard ranges[pair] + ranges[pair + 1] <= Self.maximumObjects, ranges[pair + 1] <= (bytes.count - position) / width else { return nil }
            for number in ranges[pair]..<(ranges[pair] + ranges[pair + 1]) {
                let done = number - ranges[pair]
                if done % 1_024 == 0 { guard budget.spend(min(ranges[pair + 1] - done, 1_024) * Self.entryCost) else { return nil } }
                guard let kind = widths[0] == 0 ? 1 : field(0, position), let second = field(1, position + widths[0]),
                      let third = field(2, position + widths[0] + widths[1]) else { return nil }
                switch kind {
                case 0: record(number, .free)
                case 1: record(number, .offset(second, generation: third))
                case 2: record(number, .packed(stream: second, index: third))
                // 规范留给以后的写法，说好了当作空对象。
                default: record(number, .free)
                }
                position += width
            }
        }
        return dictionary
    }
}
