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
    /// 解开过的对象流，读同一个流里的几百个对象不用反复解。太多了就清掉重来。
    private var unpacked: [Int: (content: Data, positions: [Int: Int])] = [:]
    private var unpackedSize = 0
    private var unpacking: Set<Int> = []

    package init?(_ source: Data) {
        let data = source.startIndex == 0 ? source : Data(source)
        guard data.starts(with: Data("%PDF-".utf8)),
              let marker = data.range(of: Data("startxref".utf8), options: .backwards, in: max(0, data.count - 2048)..<data.count) else { return nil }
        var scanner = PDFSyntax.Scanner(data, at: marker.upperBound)
        guard let start = scanner.integer(), let table = PDFXrefTable(data, start: start) else { return nil }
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
                var scanner = PDFSyntax.Scanner(data, at: offset)
                if scanner.integer() == number, scanner.integer() == generation, scanner.take("obj") {
                    entries[number] = .offset(offset, generation: generation)
                } else { misplaced.insert(number) }
            }
        }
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
            guard let next = PDFSyntax.references(in: value) else { return true }
            for reference in next where seen.insert(reference.number).inserted { pending.append(reference) }
        }
        return false
    }

    // MARK: - 取对象

    /// 对象的值；数据流给出它前面的字典。
    package func value(of reference: PDFSyntax.Reference) -> Data? {
        guard entries.indices.contains(reference.number) else { return nil }
        switch entries[reference.number] {
        case .unused: return nil
        case .offset(let offset, let generation):
            guard generation == reference.generation else { return nil }
            var scanner = PDFSyntax.Scanner(data, at: offset)
            guard scanner.integer() != nil, scanner.integer() != nil, scanner.take("obj") else { return nil }
            return scanner.value()
        case .packed(let stream, _):
            guard reference.generation == 0, let (content, positions) = unpack(stream), let position = positions[reference.number] else { return nil }
            var scanner = PDFSyntax.Scanner(content, at: position)
            return scanner.value()
        }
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
        var scanner = PDFSyntax.Scanner(value)
        return scanner.dictionary()
    }

    package func dictionary(of reference: PDFSyntax.Reference) -> PDFSyntax.Dictionary? { dictionary(value(of: reference)) }

    /// 数据流的字典和没解开的字节；不是数据流返回 nil。
    package func stream(of reference: PDFSyntax.Reference) -> (dictionary: PDFSyntax.Dictionary, raw: Data)? {
        guard entries.indices.contains(reference.number), case .offset(let offset, let generation) = entries[reference.number],
              generation == reference.generation else { return nil }
        var scanner = PDFSyntax.Scanner(data, at: offset)
        guard scanner.integer() != nil, scanner.integer() != nil, scanner.take("obj") else { return nil }
        return Self.stream(&scanner, in: data) { PDFSyntax.integer(self.resolved($0)) }
    }

    package func decoded(_ reference: PDFSyntax.Reference) -> Data? {
        guard let (dictionary, raw) = stream(of: reference) else { return nil }
        return PDFStreamDecoder.decode(raw, dictionary) { self.resolved($0) }
    }

    /// 从对象的值开始读一个数据流。长度要对得上：后面必须紧跟 endstream。
    static func stream(_ scanner: inout PDFSyntax.Scanner, in data: Data, length: (Data?) -> Int?) -> (dictionary: PDFSyntax.Dictionary, raw: Data)? {
        guard let dictionary = scanner.dictionary(), scanner.take("stream") else { return nil }
        var start = scanner.position
        if start < data.count, data[start] == 13 { start += 1 }
        if start < data.count, data[start] == 10 { start += 1 }
        guard let count = length(dictionary["Length"]), count <= data.count - start else { return nil }
        scanner.position = start + count
        guard scanner.take("endstream") else { return nil }
        return (dictionary, Data(data[start..<(start + count)]))
    }

    private func unpack(_ number: Int) -> (content: Data, positions: [Int: Int])? {
        if let done = unpacked[number] { return done }
        // 对象流的长度又写在它自己里面，会绕回来。
        guard entries.indices.contains(number), case .offset = entries[number], unpacking.insert(number).inserted else { return nil }
        defer { unpacking.remove(number) }
        let reference = PDFSyntax.Reference(number: number)
        guard let (dictionary, raw) = stream(of: reference), PDFSyntax.name(dictionary["Type"]) == "ObjStm",
              let content = PDFStreamDecoder.decode(raw, dictionary, resolve: { self.resolved($0) }),
              let count = PDFSyntax.integer(resolved(dictionary["N"])), let first = PDFSyntax.integer(resolved(dictionary["First"])),
              first <= content.count, count <= content.count else { return nil }
        var scanner = PDFSyntax.Scanner(content), positions: [Int: Int] = [:]
        for _ in 0..<count {
            guard let member = scanner.integer(), let offset = scanner.integer(), offset <= content.count - first else { return nil }
            positions[member] = first + offset
        }
        unpackedSize += content.count
        if unpackedSize > PDFStreamDecoder.limit {
            unpacked = [:]
            unpackedSize = content.count
        }
        unpacked[number] = (content, positions)
        return (content, positions)
    }

    // MARK: - 页

    package struct Page {
        package let reference: PDFSyntax.Reference
        package let dictionary: PDFSyntax.Dictionary
        /// 自己没写、从上级继承来的那些键（Resources、MediaBox、CropBox、Rotate）。
        package let inherited: [String: Data]

        package func value(_ key: String) -> Data? { dictionary[key] ?? inherited[key] }
    }

    /// 按先后排好的所有页。页树有一处读不通就返回 nil。
    package func pages() -> [Page]? {
        guard let catalog = dictionary(of: root), let top = PDFSyntax.Reference(catalog["Pages"]) else { return nil }
        var pages: [Page] = [], pending: [(reference: PDFSyntax.Reference, inherited: [String: Data])] = [(top, [:])], branches: Set<Int> = []
        while let (reference, inherited) = pending.popLast() {
            guard let node = dictionary(of: reference), pages.count < PDFXrefTable.maximumObjects else { return nil }
            guard node["Kids"] != nil else {
                guard PDFSyntax.name(resolved(node["Type"])) != "Pages" else { return nil }
                pages.append(Page(reference: reference, dictionary: node, inherited: inherited))
                continue
            }
            // 上级指回自己会没完没了。
            guard branches.insert(reference.number).inserted, let kids = PDFSyntax.items(resolved(node["Kids"])) else { return nil }
            var passed = inherited
            for key in ["Resources", "MediaBox", "CropBox", "Rotate"] { if let value = node[key] { passed[key] = value } }
            for kid in kids.reversed() {
                guard let reference = PDFSyntax.Reference(kid) else { return nil }
                pending.append((reference, passed))
            }
        }
        return pages
    }
}
