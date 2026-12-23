import Foundation

/// 同样的对象，写成不同样子的 PDF 文件。用系统接口造不出来：它只会写普通的 xref 表。
extension RawPDF {
    enum Layout: String, CaseIterable {
        /// 普通的 xref 表。
        case table
        /// xref 流，对象都不压缩。
        case stream
        /// xref 流加对象流，不是数据流的对象都压在里面。Word、Acrobat 现在多半这么写。
        case packed
        /// 混着写：表里列得出来的写在表里，压起来的那些在 XRefStm 指的 xref 流里。
        case hybrid
        /// 更新过三次，每次都在末尾追加一段，改掉前一次写的。
        case updated
        /// 为网上看优化过的：最后的 startxref 指到文件开头那一段，再用 Prev 指到后面。
        case linearized
    }

    mutating func write(_ layout: Layout, catalog: String = "", info: String = "") -> Data {
        let (root, information) = close(catalog: catalog, info: info)
        let trailer = "/Root \(root) 0 R /Info \(information) 0 R /ID [<00112233445566778899AABBCCDDEEFF> <00112233445566778899AABBCCDDEEFF>]"
        var file = FileWriter()
        let plain = Array(objects.enumerated()).map { (number: $0.offset + 1, body: $0.element) }
        switch layout {
        case .table:
            let places = plain.map { (number: $0.number, place: file.object($0.number, $0.body)) }
            file.table(places, size: objects.count + 1, trailer)
        case .stream:
            let places = plain.map { (number: $0.number, place: file.object($0.number, $0.body)) }
            file.stream(places, number: objects.count + 1, trailer)
        case .packed:
            let streams = plain.filter { Self.isStream($0.body) }, rest = plain.filter { !Self.isStream($0.body) }
            var places = streams.map { (number: $0.number, place: file.object($0.number, $0.body)) }, next = objects.count + 1
            for start in stride(from: 0, to: rest.count, by: 7) {
                places += file.pack(Array(rest[start..<min(rest.count, start + 7)]), number: next)
                next += 1
            }
            file.stream(places, number: next, trailer)
        case .hybrid:
            // 页面压起来，老软件读到的是「没有这个对象」。
            let hidden = plain.filter { !Self.isStream($0.body) && $0.body.range(of: Data("/Type /Page ".utf8)) != nil }, names = Set(hidden.map(\.number))
            let places = plain.filter { !names.contains($0.number) }.map { (number: $0.number, place: file.object($0.number, $0.body)) }
            let packed = file.pack(hidden, number: objects.count + 1), extra = file.output.count
            file.stream(packed, number: objects.count + 2, "", ends: false)
            file.table(places, size: objects.count + 3, trailer + " /XRefStm \(extra)")
        case .updated:
            // 第一版的第一页横过来、转了 180 度；后面几次才改对。
            let page = plain.first { $0.body.range(of: Data("/Type /Page ".utf8)) != nil }!
            let wrong = Data(String(decoding: page.body, as: UTF8.self).replacingOccurrences(of: "/Type /Page ", with: "/Type /Page /Rotate 180 ").utf8)
            let places = plain.map { (number: $0.number, place: file.object($0.number, $0.number == page.number ? wrong : $0.body)) }
            var previous = file.table(places, size: objects.count + 1, trailer)
            for body in [wrong, wrong + Data(" ".utf8), page.body] {
                let place = (number: page.number, place: file.object(page.number, body))
                previous = file.table([place], size: objects.count + 1, trailer + " /Prev \(previous)")
            }
        case .linearized:
            // 前一段的 xref 里要写后面对象的位置，先按同样长度占好位子，排完再填。
            let first = Array(plain.prefix(5)), later = Array(plain.dropFirst(5)), head = file.output.count
            var trial = file
            func write(_ file: inout FileWriter, _ firstPlaces: [(number: Int, place: Place)], previous: Int) -> ([(number: Int, place: Place)], Int) {
                file.table(firstPlaces, size: objects.count + 1, trailer + " /Prev " + String(format: "%010d", previous), start: 0)
                let places = first.map { (number: $0.number, place: file.object($0.number, $0.body)) }
                let rest = later.map { (number: $0.number, place: file.object($0.number, $0.body)) }
                return (places, file.table(rest, size: objects.count + 1, trailer, start: head))
            }
            let (places, previous) = write(&trial, first.map { ($0.number, .offset(0)) }, previous: 0)
            _ = write(&file, places, previous: previous)
        }
        return file.output
    }

    private static func isStream(_ body: Data) -> Bool { body.range(of: Data("\nstream\n".utf8)) != nil }

    enum Place { case offset(Int), packed(Int, Int) }

    struct FileWriter {
        private(set) var output = Data("%PDF-1.6\n%".utf8) + Data([0xE2, 0xE3, 0xCF, 0xD3, 0x0A])

        mutating func object(_ number: Int, _ body: Data) -> Place {
            defer { output += Data("\(number) 0 obj\n".utf8) + body + Data("\nendobj\n".utf8) }
            return .offset(output.count)
        }

        mutating func pack(_ objects: [(number: Int, body: Data)], number: Int) -> [(number: Int, place: Place)] {
            var head = "", content = Data()
            for object in objects {
                head += "\(object.number) \(content.count) "
                content += object.body + Data("\n".utf8)
            }
            let packed = zlib(Data(head.utf8) + content)
            // 装东西的那个对象自己也要登记。
            let own = object(number, Data("<< /Type /ObjStm /N \(objects.count) /First \(head.utf8.count) /Filter /FlateDecode /Length \(packed.count) >>\nstream\n".utf8)
                + packed + Data("\nendstream".utf8))
            return [(number, own)] + objects.enumerated().map { ($0.element.number, .packed(number, $0.offset)) }
        }

        /// 返回这一段从哪开始。start 是 startxref 要写的数，不给就是这一段自己。
        @discardableResult
        mutating func table(_ places: [(number: Int, place: Place)], size: Int, _ trailer: String, start: Int? = nil) -> Int {
            let own = output.count
            var text = "xref\n0 1\n0000000000 65535 f \n"
            for place in places {
                guard case .offset(let offset) = place.place else { continue }
                text += "\(place.number) 1\n" + String(format: "%010d 00000 n \n", offset)
            }
            output += Data((text + "trailer\n<< /Size \(size) \(trailer) >>\nstartxref\n\(start ?? own)\n%%EOF\n").utf8)
            return own
        }

        /// xref 流：压缩，带 PNG 的「和上一行比」预测，和常见软件写的一样。
        mutating func stream(_ places: [(number: Int, place: Place)], number: Int, _ trailer: String, ends: Bool = true) {
            let own = output.count
            var rows: [(number: Int, bytes: [UInt8])] = places.map { place in
                switch place.place {
                case .offset(let offset): (place.number, [1, UInt8(offset >> 16 & 255), UInt8(offset >> 8 & 255), UInt8(offset & 255), 0])
                case .packed(let stream, let index): (place.number, [2, UInt8(stream >> 16 & 255), UInt8(stream >> 8 & 255), UInt8(stream & 255), UInt8(index)])
                }
            }
            rows.append((number, [1, UInt8(own >> 16 & 255), UInt8(own >> 8 & 255), UInt8(own & 255), 0]))
            rows.sort { $0.number < $1.number }
            var previous = [UInt8](repeating: 0, count: 5), predicted = Data()
            for row in rows {
                predicted.append(2)
                predicted += zip(row.bytes, previous).map { $0 &- $1 }
                previous = row.bytes
            }
            let packed = zlib(predicted), index = rows.map { "\($0.number) 1" }.joined(separator: " ")
            _ = object(number, Data("""
                << /Type /XRef /Size \(number + 1) /W [1 3 1] /Index [\(index)] /Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 5 >> \
                /Length \(packed.count) \(trailer) >>\nstream\n
                """.utf8) + packed + Data("\nendstream".utf8))
            if ends { output += Data("startxref\n\(own)\n%%EOF\n".utf8) }
        }
    }
}

/// 系统的 .zlib 不带头尾，PDF 里要带。
func zlib(_ data: Data) -> Data {
    let packed = (try? (data as NSData).compressed(using: .zlib) as Data) ?? Data()
    var a: UInt32 = 1, b: UInt32 = 0
    for byte in data {
        a = (a + UInt32(byte)) % 65_521
        b = (b + a) % 65_521
    }
    let sum = b << 16 | a
    return Data([0x78, 0x9C]) + packed + Data([UInt8(sum >> 24), UInt8(sum >> 16 & 255), UInt8(sum >> 8 & 255), UInt8(sum & 255)])
}
