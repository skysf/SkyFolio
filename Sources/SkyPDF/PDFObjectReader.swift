import Foundation

/// 按字节读一份 PDF 里的对象。PDFKit 和 Core Graphics 都不告诉对象号，要在原文件后面追加，只能自己看。
///
/// 认得普通的 xref 表、xref 流、对象流、两种混着写的，和更新过很多次的文件。加密的、要修复才能打开的、哪里读不通的，
/// 一律返回 nil，由调用方换别的办法：这里不猜，也不替文件修补。
package final class PDFObjectReader {
    package enum Style: Sendable { case table, stream }

    private enum Entry {
        case unused
        case offset(Int, generation: Int)
        case packed(stream: Int, index: Int)
    }

    package let data: Data
    /// 最后一段 xref 用的写法，追加时照它来。
    package let style: Style
    package let trailer: PDFSyntax.Dictionary
    package let root: PDFSyntax.Reference
    /// 最后一段 xref 在哪，追加的那段用 Prev 指回它。
    package let startOfXref: Int
    /// 下一个没用过的对象号。
    package let nextNumber: Int
    private let entries: [Entry]
    let budget: PDFReadBudget
    /// 解开过的对象流，读同一个流里的几百个对象不用反复解。太多了就清掉重来。
    private var unpacked: [Int: Packed] = [:]
    private var unpackedSize = 0
    /// 正在解的对象流，一层套一层：解这一个要用到的长度，可能压在另一个里。
    private var unpacking: Set<Int> = []
    private var checkedStreams: [PDFSyntax.Reference: Bool] = [:]
    /// 规范不许对象流的长度放在对象流里，正常文件一层都没有。不设限的话，几千层能把线程的栈用光。
    private static let maximumNesting = 8
    /// 页树上最多多少个对象。正常的文件几千页就算很厚了。
    private static let maximumPages = 100_000

    /// 一个对象流解开以后的内容，和里面第几个是几号对象、占哪一段。
    private struct Packed {
        let content: Data
        let members: [(number: Int, range: Range<Int>)]
        var size: Int { content.count + members.count * 24 }
    }

    /// trusted 是自己让系统写出来的文件：不限力气，只管取消。
    package init?(_ source: Data, trusted: Bool = false) {
        let data = source.startIndex == 0 ? source : Data(source)
        guard data.starts(with: Data("%PDF-".utf8)),
              let marker = data.range(of: Data("startxref".utf8), options: .backwards, in: max(0, data.count - 2048)..<data.count) else { return nil }
        let budget = PDFReadBudget(trusted ? .max : PDFReadBudget.limit)
        var scanner = PDFSyntax.Scanner(data, at: marker.upperBound, budget: budget)
        guard let start = scanner.integer(), let table = PDFXrefTable(data, start: start, budget: budget) else { return nil }
        self.budget = budget
        self.data = data
        startOfXref = start
        style = table.style
        trailer = table.trailer
        guard trailer["Encrypt"] == nil, let root = PDFSyntax.Reference(trailer["Root"]) else { return nil }
        self.root = root
        var entries = [Entry](repeating: .unused, count: table.entries.count), misplaced: Set<Int> = []
        for (number, entry) in table.entries.enumerated() {
            switch entry {
            case .none, .free: continue
            case .packed(let stream, let index): entries[number] = .packed(stream: stream, index: index)
            // 偏移是 0 的当它空着：系统给字体占了号，发现装不下它的字形又另起一个，原来那个就没有写（2026-12-24 实测）。
            case .offset(0, _): continue
            case .offset(let offset, let generation):
                if Self.body(number, generation, at: offset, in: data, budget) != nil {
                    entries[number] = .offset(offset, generation: generation)
                } else { misplaced.insert(number) }
            }
        }
        guard !budget.isSpent else { return nil }
        self.entries = entries
        nextNumber = max(entries.count, PDFSyntax.integer(trailer["Size"]) ?? 0)
        guard nextNumber < PDFXrefTable.maximumObjects else { return nil }
        // 指得不准的没人用就不要紧：老的 Ghostscript 会留下一堆自己丢掉的对象。用得到的指不准，就是要修复才能打开的文件。
        guard misplaced.isEmpty || !uses(misplaced) else { return nil }
    }

    /// 从目录对象顺着引用走一遍，看这些号码有没有谁用到。
    private func uses(_ numbers: Set<Int>) -> Bool {
        var pending = [root], seen: Set<Int> = [root.number]
        while let reference = pending.popLast() {
            if numbers.contains(reference.number) { return true }
            guard let value = value(of: reference) else { continue }
            guard let next = PDFSyntax.references(in: value, budget: budget) else { return true }
            for reference in next where seen.insert(reference.number).inserted { pending.append(reference) }
        }
        // 没走完的不能说没用到。
        return budget.isSpent
    }

    /// 力气用完了，或者用户取消了：读不出来的东西不等于文件里没有。
    var isSpent: Bool { budget.isSpent }

    // MARK: - 取对象

    /// 对象的值；数据流给出它前面的字典。
    package func value(of reference: PDFSyntax.Reference) -> Data? {
        guard entries.indices.contains(reference.number) else { return nil }
        switch entries[reference.number] {
        case .unused: return nil
        case .offset(let offset, let generation):
            guard generation == reference.generation, var scanner = Self.body(reference.number, generation, at: offset, in: data, budget) else { return nil }
            return value(&scanner)
        case .packed(let stream, let index):
            // 第几个、几号、到哪为止，三样都要对得上。对不上时各家阅读器取的可能不是同一个，改错了用户看不出来。
            guard reference.generation == 0, let packed = unpack(stream), packed.members.indices.contains(index),
                  packed.members[index].number == reference.number else { return nil }
            var scanner = PDFSyntax.Scanner(packed.content, at: packed.members[index].range.lowerBound, budget: budget)
            guard let value = value(&scanner), scanner.position <= packed.members[index].range.upperBound else { return nil }
            return value
        }
    }

    private func value(_ scanner: inout PDFSyntax.Scanner) -> Data? {
        guard !budget.isSpent else { return nil }
        let begin = scanner.position, value = scanner.value()
        return budget.spend(scanner.position - begin) ? value : nil
    }

    /// 「12 0 obj」后面从哪开始。不是这个号就返回 nil。
    private static func body(_ number: Int, _ generation: Int, at offset: Int, in data: Data, _ budget: PDFReadBudget) -> PDFSyntax.Scanner? {
        guard !budget.isSpent else { return nil }
        var scanner = PDFSyntax.Scanner(data, at: offset, budget: budget)
        let isRight = scanner.integer() == number && scanner.integer() == generation && scanner.take("obj")
        return budget.spend(16) && isRight ? scanner : nil
    }

    /// 是引用就取出它指的对象。指来指去绕圈的，走几步就放弃。
    package func resolved(_ value: Data?) -> Data? {
        var value = value
        for _ in 0..<16 {
            guard let reference = PDFSyntax.Reference(value) else { return value }
            value = self.value(of: reference)
        }
        return nil
    }

    package func dictionary(_ value: Data?) -> PDFSyntax.Dictionary? {
        guard let value = resolved(value) else { return nil }
        var scanner = PDFSyntax.Scanner(value, at: 0, budget: budget)
        return scanner.dictionary()
    }

    /// 列表里的各项；是引用就先取出它指的那个列表。
    func items(_ value: Data?) -> [Data]? { PDFSyntax.items(resolved(value), budget: budget) }

    package func dictionary(of reference: PDFSyntax.Reference) -> PDFSyntax.Dictionary? { dictionary(value(of: reference)) }

    /// 数据流的字典和没解开的字节；不是数据流返回 nil。
    package func stream(of reference: PDFSyntax.Reference) -> (dictionary: PDFSyntax.Dictionary, raw: Data)? {
        guard entries.indices.contains(reference.number), case .offset(let offset, let generation) = entries[reference.number],
              generation == reference.generation, var scanner = Self.body(reference.number, generation, at: offset, in: data, budget) else { return nil }
        return Self.stream(&scanner, in: data, budget: budget) { PDFSyntax.integer(self.resolved($0)) }
    }

    /// 是不是一个完整的数据流。问过的记下来：几百页可以共用同一段内容，每一页都重新读一遍的话，小文件也会把力气用完。
    package func isStream(_ reference: PDFSyntax.Reference) -> Bool {
        if let known = checkedStreams[reference] { return known }
        let isStream = stream(of: reference) != nil
        checkedStreams[reference] = isStream
        return isStream
    }

    package func decoded(_ reference: PDFSyntax.Reference) -> Data? {
        guard let (dictionary, raw) = stream(of: reference) else { return nil }
        return PDFStreamDecoder.decode(raw, dictionary, budget: budget) { self.resolved($0) }
    }

    /// 从对象的值开始读一个数据流。长度要对得上：后面必须紧跟 endstream。
    static func stream(_ scanner: inout PDFSyntax.Scanner, in data: Data, budget: PDFReadBudget,
                       length: (Data?) -> Int?) -> (dictionary: PDFSyntax.Dictionary, raw: Data)? {
        let begin = scanner.position
        guard let dictionary = scanner.dictionary(), scanner.take("stream"), budget.spend(scanner.position - begin) else { return nil }
        var start = scanner.position
        if start < data.count, data[start] == 13 { start += 1 }
        if start < data.count, data[start] == 10 { start += 1 }
        guard let count = length(dictionary["Length"]), count <= data.count - start, budget.spend(count) else { return nil }
        scanner.position = start + count
        guard scanner.take("endstream") else { return nil }
        return (dictionary, Data(data[start..<(start + count)]))
    }

    private func unpack(_ number: Int) -> Packed? {
        if let done = unpacked[number] { return done }
        guard entries.indices.contains(number), case .offset(_, let generation) = entries[number],
              unpacking.count < Self.maximumNesting, unpacking.insert(number).inserted else { return nil }
        defer { unpacking.remove(number) }
        guard let (dictionary, raw) = stream(of: PDFSyntax.Reference(number: number, generation: generation)), PDFSyntax.name(dictionary["Type"]) == "ObjStm",
              let content = PDFStreamDecoder.decode(raw, dictionary, budget: budget, resolve: { self.resolved($0) }),
              let count = PDFSyntax.integer(resolved(dictionary["N"])), let first = PDFSyntax.integer(resolved(dictionary["First"])),
              first <= content.count, count <= entries.count else { return nil }
        // 开头是一张单子：几号对象、从哪开始。号码不能重复，位置要一个比一个靠后。
        var scanner = PDFSyntax.Scanner(content), starts: [(number: Int, start: Int)] = [], seen: Set<Int> = []
        for _ in 0..<count {
            guard budget.spend(32), let member = scanner.integer(), let offset = scanner.integer(), scanner.position <= first, seen.insert(member).inserted,
                  first + offset >= starts.last?.start ?? first, offset <= content.count - first else { return nil }
            starts.append((member, first + offset))
        }
        let ends = starts.dropFirst().map(\.start) + [content.count]
        let packed = Packed(content: content, members: zip(starts, ends).map { ($0.number, $0.start..<$1) })
        unpackedSize += packed.size
        if unpackedSize > PDFStreamDecoder.limit {
            unpacked = [:]
            unpackedSize = packed.size
        }
        unpacked[number] = packed
        return packed
    }

    // MARK: - 页

    package struct Page {
        package let reference: PDFSyntax.Reference
        package let dictionary: PDFSyntax.Dictionary
        /// 自己没写、从上级继承来的那些键（Resources、MediaBox、CropBox、Rotate）。
        package let inherited: [String: Data]

        package func value(_ key: String) -> Data? { dictionary[key] ?? inherited[key] }
    }

    /// 按先后排好的所有页。页树有一处读不通，或者同一个对象出现两次（改一页另一页跟着变，也可能是绕回了自己），就返回 nil。
    package func pages() -> [Page]? {
        guard let catalog = dictionary(of: root), let top = PDFSyntax.Reference(catalog["Pages"]) else { return nil }
        var pages: [Page] = [], pending: [(reference: PDFSyntax.Reference, inherited: [String: Data])] = [(top, [:])], listed = [top.number] as Set
        while let (reference, inherited) = pending.popLast() {
            guard let node = dictionary(of: reference) else { return nil }
            guard node["Kids"] != nil else {
                guard PDFSyntax.name(resolved(node["Type"])) != "Pages" else { return nil }
                pages.append(Page(reference: reference, dictionary: node, inherited: inherited))
                continue
            }
            guard let kids = items(node["Kids"]) else { return nil }
            var passed = inherited, own: [PDFSyntax.Reference] = []
            for key in ["Resources", "MediaBox", "CropBox", "Rotate"] { if let value = node[key] { passed[key] = value } }
            for kid in kids {
                // 重复的一列出来就停，不要攒完再查：几十 KB 的文件能把一大页列上几万次。
                guard let reference = PDFSyntax.Reference(kid), listed.insert(reference.number).inserted, listed.count <= Self.maximumPages else { return nil }
                own.append(reference)
            }
            for reference in own.reversed() { pending.append((reference, passed)) }
        }
        return pages
    }
}
