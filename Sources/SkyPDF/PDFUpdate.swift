import Foundation

/// 在一份 PDF 末尾追加的一段（增量更新）：新对象，和改过的旧对象。原来的字节一个不动。
package struct PDFUpdate {
    package enum Body {
        case value(Data)
        case stream(PDFSyntax.Dictionary, Data)
    }

    package let reader: PDFObjectReader
    private(set) var objects: [PDFSyntax.Reference: Body] = [:]
    private var next: Int

    package init(_ reader: PDFObjectReader) {
        self.reader = reader
        next = reader.nextNumber
    }

    package var isEmpty: Bool { objects.isEmpty }

    package mutating func reserve() -> PDFSyntax.Reference {
        defer { next += 1 }
        return PDFSyntax.Reference(number: next)
    }

    package mutating func set(_ reference: PDFSyntax.Reference, _ dictionary: PDFSyntax.Dictionary) { objects[reference] = .value(dictionary.bytes) }
    package mutating func set(_ reference: PDFSyntax.Reference, value: Data) { objects[reference] = .value(value) }

    /// 长度由这里填。
    package mutating func set(_ reference: PDFSyntax.Reference, stream: Data, _ dictionary: PDFSyntax.Dictionary = .init()) {
        var dictionary = dictionary
        dictionary["Length"] = Data("\(stream.count)".utf8)
        objects[reference] = .stream(dictionary, stream)
    }

    /// 原文件加上追加的一段。xref 用原文件最后一段的写法；写完逐个核对新的 xref 指得准。
    package func written() -> Data? {
        guard !objects.isEmpty else { return nil }
        var output = reader.data, offsets: [(reference: PDFSyntax.Reference, offset: Int)] = []
        let added = objects.values.reduce(0) { size, body in
            switch body { case .value(let value): size + value.count; case .stream(_, let bytes): size + bytes.count }
        }
        output.reserveCapacity(output.count + added + objects.count * 160 + 4_096)
        if output.last != 10 { output.append(10) }
        for (reference, body) in objects.sorted(by: { $0.key.number < $1.key.number }) {
            offsets.append((reference, output.count))
            output += Data("\(reference.number) \(reference.generation) obj\n".utf8)
            switch body {
            case .value(let value): output += value
            case .stream(let dictionary, let bytes): output += dictionary.bytes + Data("\nstream\n".utf8) + bytes + Data("\nendstream".utf8)
            }
            output += Data("\nendobj\n".utf8)
        }
        // 从原来的那份抄下 Root、Info、ID；xref 流自己的那几个键不抄。
        var trailer = reader.trailer
        for key in ["Type", "W", "Index", "Length", "Filter", "DecodeParms", "XRefStm", "Prev", "Size"] { trailer[key] = nil }
        trailer["Prev"] = Data("\(reader.startOfXref)".utf8)
        let start = output.count
        switch reader.style {
        case .table:
            trailer["Size"] = Data("\(next)".utf8)
            output += Data("xref\n".utf8)
            for run in Self.runs(offsets) {
                output += Data("\(run[0].reference.number) \(run.count)\n".utf8)
                for entry in run { output += Data(String(format: "%010d %05d n \n", entry.offset, entry.reference.generation).utf8) }
            }
            output += Data("trailer\n".utf8) + trailer.bytes + Data("\n".utf8)
        case .stream:
            // xref 流自己也是一个对象，也要登记。
            let own = PDFSyntax.Reference(number: next)
            offsets.append((own, start))
            var body = Data()
            for entry in offsets {
                body.append(1)
                for shift in stride(from: 56, through: 0, by: -8) { body.append(UInt8(truncatingIfNeeded: entry.offset >> shift)) }
                body.append(UInt8(truncatingIfNeeded: entry.reference.generation >> 8))
                body.append(UInt8(truncatingIfNeeded: entry.reference.generation))
            }
            trailer["Type"] = Data("/XRef".utf8)
            trailer["Size"] = Data("\(next + 1)".utf8)
            trailer["W"] = Data("[ 1 8 2 ]".utf8)
            trailer["Index"] = PDFSyntax.list(Self.runs(offsets).map { Data("\($0[0].reference.number) \($0.count)".utf8) })
            trailer["Length"] = Data("\(body.count)".utf8)
            output += Data("\(own.number) 0 obj\n".utf8) + trailer.bytes + Data("\nstream\n".utf8) + body + Data("\nendstream\nendobj\n".utf8)
        }
        output += Data("startxref\n\(start)\n%%EOF\n".utf8)

        for entry in offsets {
            var scanner = PDFSyntax.Scanner(output, at: entry.offset)
            guard scanner.integer() == entry.reference.number, scanner.integer() == entry.reference.generation, scanner.take("obj") else { return nil }
        }
        return output
    }

    /// 号码连着的写成一段。
    private static func runs(_ offsets: [(reference: PDFSyntax.Reference, offset: Int)]) -> [[(reference: PDFSyntax.Reference, offset: Int)]] {
        var runs: [[(reference: PDFSyntax.Reference, offset: Int)]] = []
        for entry in offsets {
            if let last = runs.last?.last, last.reference.number + 1 == entry.reference.number { runs[runs.count - 1].append(entry) } else { runs.append([entry]) }
        }
        return runs
    }
}
