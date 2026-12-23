import Foundation
import PDFKit
import SkyPDF

/// 按字节读 PDF 的那一层：每种 xref 写法都读得出同样的东西，弄坏的文件只会读不成，不崩、不会没完没了。
@MainActor
func pdfFileChecks() {
    group("pdf file: every xref layout reads the same") {
        var (sample, catalog, info) = harborGuide()
        let objects = sample.objects.count
        _ = sample
        var expected: [String] = []
        for layout in RawPDF.Layout.allCases {
            (sample, catalog, info) = harborGuide()
            let data = sample.write(layout, catalog: catalog, info: info)
            checkEqual(PDFDocument(data: data)?.pageCount, 4, "\(layout): test setup, PDFKit opens it")
            guard let reader = PDFObjectReader(data), let pages = reader.pages() else { fail("\(layout): not read"); continue }
            checkEqual(reader.style, [.stream, .packed].contains(layout) ? .stream : .table, "\(layout): style of the last section")
            checkEqual(pages.count, 4, "\(layout): pages")
            checkEqual(pages.map { PDFSyntax.integer($0.value("Rotate")) ?? 0 }, [0, 90, 0, 0], "\(layout): the newest version of each page")
            checkEqual(PDFSyntax.numbers(pages[2].value("CropBox")), [130, 240, 570, 910], "\(layout): boxes")
            // 每个对象都一样：值、数据流都比。
            let reused = layout == .reused ? sample.reusedNumbers : []
            let all = (1...objects).map { number -> String in
                let reference = PDFSyntax.Reference(number: number, generation: reused.contains(number) ? 1 : 0)
                var body = reader.value(of: reference).map { String(decoding: $0, as: UTF8.self) } ?? "nothing"
                body = body.replacing(/(\d+) 1 R/) { reused.contains(Int($0.1) ?? 0) ? "\($0.1) 0 R" : String($0.0) }
                check(!reused.contains(number) || reader.value(of: PDFSyntax.Reference(number: number)) == nil, "\(layout): the older \(number) is gone")
                return body + "|" + (reader.stream(of: reference).map { "\($0.raw.count) \($0.raw.hashValue)" } ?? "")
            }
            if expected.isEmpty { expected = all } else { checkEqual(all, expected, "\(layout): objects") }
            check(all.allSatisfy { $0 != "nothing|" }, "\(layout): nothing missing")
        }
        check(expected.contains { $0.contains("/T (vessel)") }, "test setup: the field is among them")
    }

    group("pdf file: appending keeps every original byte and the file's own style") {
        for layout in RawPDF.Layout.allCases {
            var (sample, catalog, info) = harborGuide()
            let source = sample.write(layout, catalog: catalog, info: info)
            var data = source
            // 连着追加两次：第二次读的是自己追加过的文件。
            for turn in [90, 270] {
                guard let reader = PDFObjectReader(data), let page = reader.pages()?.first else { fail("\(layout): not read"); break }
                var update = PDFUpdate(reader), dictionary = page.dictionary
                let note = update.reserve()
                update.set(note, stream: Data("% nothing to draw".utf8))
                dictionary["Rotate"] = Data("\(turn)".utf8)
                dictionary["Contents"] = PDFSyntax.list((PDFSyntax.items(dictionary["Contents"]) ?? [dictionary["Contents"] ?? Data()]) + [note.bytes])
                update.set(page.reference, dictionary)
                guard let written = try update.written() else { fail("\(layout): not written"); break }
                check(written.starts(with: data) && written.count > data.count, "\(layout): the original bytes come first")
                guard let document = PDFDocument(data: written), let again = PDFObjectReader(written) else { fail("\(layout): does not open again"); break }
                checkEqual(document.page(at: 0)?.rotation, turn, "\(layout): PDFKit sees the change")
                // 页面转过以后，字还是那些，行就不一样了。
                let letters = { (page: PDFPage?) in (page?.string ?? "").filter(\.isLetter).sorted() }
                checkEqual(letters(document.page(at: 0)), letters(PDFDocument(data: source)?.page(at: 0)), "\(layout): and all of its text")
                checkEqual(again.style, reader.style, "\(layout): style kept")
                checkEqual(again.decoded(note), Data("% nothing to draw".utf8), "\(layout): new stream")
                data = written
            }
            check(data.starts(with: source), "\(layout): still there after two rounds")
        }
    }

    group("pdf file: encrypted and damaged files are not read") {
        var (sample, catalog, info) = harborGuide()
        let table = sample.write(.table, catalog: catalog, info: info), text = String(data: table, encoding: .isoLatin1) ?? ""
        @MainActor func changed(_ old: String, _ new: String) -> Data {
            check(text.contains(old), "test setup: \(old)")
            return text.replacingOccurrences(of: old, with: new).data(using: .isoLatin1) ?? Data()
        }
        let start = text.matches(of: /startxref\n(\d+)/).last.map { String($0.1) } ?? ""
        let cases: [(String, Data)] = [
            ("encrypted", changed("/ID [", "/Encrypt 5 0 R /ID [")), ("nothing", Data()), ("only a header", Data("%PDF-1.6\n".utf8)),
            ("not a PDF", Data(repeating: 65, count: 5_000)), ("junk before the header", Data("junk".utf8) + table), ("no startxref", changed("startxref", "startxxxx")),
            ("startxref past the end", changed("startxref\n\(start)", "startxref\n99999999")), ("startxref into nowhere", changed("startxref\n\(start)", "startxref\n12")),
            ("a number too long to be one", changed("startxref\n\(start)", "startxref\n" + String(repeating: "9", count: 60))),
            ("Prev pointing at itself", changed("/ID [", "/Prev \(start) /ID [")), ("Prev past the end", changed("/ID [", "/Prev 99999999 /ID [")),
            ("offsets off by some", changed("00000 n", "00000 n").map { $0 }.withShiftedOffsets), ("cut in half", table.prefix(table.count / 2)),
            ("a huge xref", changed("xref\n0 1\n", "xref\n0 999999999\n"))
        ]
        for (name, data) in cases { check(PDFObjectReader(Data(data)) == nil, "\(name): refused") }
        // 页树有问题的：文件本身要读得了，拦下来的才是页树这一关。
        let trees: [(String, (RawPDF, Int) -> String)] = [
            ("looping back to the top", { pdf, _ in "<< /Type /Pages /Count 1 /Kids [\(pdf.pageTree) 0 R] >>" }), ("pointing at itself", { _, own in "<< /Type /Pages /Count 1 /Kids [\(own) 0 R] >>" }),
            ("the same page twice", { _, own in "<< /Type /Pages /Count 2 /Kids [\(own + 1) 0 R \(own + 1) 0 R] >>" }), ("a missing page", { _, _ in "<< /Type /Pages /Count 1 /Kids [999 0 R] >>" }),
            ("a page written in place", { _, _ in "<< /Type /Pages /Count 1 /Kids [<< /Type /Page >>] >>" }), ("no kids", { _, _ in "<< /Type /Pages /Count 0 >>" })
        ]
        for (name, body) in [("nothing wrong", { _, own in "<< /Type /Pages /Count 1 /Kids [\(own + 1) 0 R] >>" })] + trees {
            var pdf = RawPDF()
            let node = pdf.reservePages(1)[0], leaf = pdf.add()
            pdf.set(leaf, "<< /Type /Page /Parent \(node) 0 R /MediaBox [0 0 9 9] >>")
            pdf.set(node, body(pdf, node))
            let reader = PDFObjectReader(pdf.finish())
            check(reader != nil, "page tree, \(name): the file itself reads")
            checkEqual(reader?.pages()?.count, name == "nothing wrong" ? 1 : nil, "page tree, \(name)")
        }
        // 指错了但没有谁用到的，照样读得了；用得到的指错了才拒绝。老的 Ghostscript 写的文件就有一堆前一种。
        var spare = RawPDF()
        let pair = spare.reservePages(1), unused = spare.add("<< /Nobody /Cares >>")
        spare.page(pair[0], "/MediaBox [0 0 9 9]", content: "")
        let whole = spare.finish()
        for (number, isRead) in [(unused, true), (pair[0], false)] {
            // 第几条就在第几行，每行 20 个字节。
            guard let table = whole.range(of: Data("0000000000 65535 f \n".utf8)) else { fail("test setup"); break }
            var broken = whole
            broken.replaceSubrange((table.lowerBound + number * 20)..<(table.lowerBound + number * 20 + 10), with: Data("0000000033".utf8))
            checkEqual(PDFObjectReader(broken)?.pages()?.count, isRead ? 1 : nil, "object \(number) misplaced")
        }
        // 普通数据流的长度指回它自己。对象流之间互相套着的在 PDFLimitChecks。
        var loop = RawPDF()
        let pages = loop.reservePages(1), own = loop.add()
        loop.set(own, "<< /Length \(own) 0 R >>\nstream\nabc\nendstream")
        loop.page(pages[0], "/MediaBox [0 0 9 9]", content: "")
        let looping = PDFObjectReader(loop.finish())
        check(looping != nil && looping?.stream(of: PDFSyntax.Reference(number: own)) == nil, "a length pointing at itself")
        let bomb = zlib(Data(count: 80 * 1024 * 1024))
        var small = RawPDF()
        let page = small.reservePages(1), big = small.stream(bomb, "/Filter /FlateDecode")
        small.page(page[0], "/MediaBox [0 0 9 9]", content: "")
        check(PDFObjectReader(small.finish())?.decoded(PDFSyntax.Reference(number: big)) == nil, "a stream that unpacks to 80 MB is left alone")
    }

    group("pdf file: when a table and its extra xref stream disagree, the newest version wins") {
        // 页面有三份：老的一份在前一版；新版的表里写着「空着」或「在用」，补充的 xref 流里也有一份。规范：表里在用的听表的，空着的听补充的。
        // 两边都说在用、指的却是两个东西的，各家阅读器取的不一定是同一个：不读，走另一条路。
        func sample(table: Bool, extra: Bool, sameObject: Bool = false) -> Data {
            var file = RawPDF.FileWriter()
            func page(_ rotation: Int) -> Data { Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 9 9] /Rotate \(rotation) >>".utf8) }
            let base = [(1, "<< /Type /Catalog /Pages 2 0 R >>"), (2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>")].map { (number: $0.0, place: file.object($0.0, Data($0.1.utf8))) }
            let previous = file.table(base + [(3, file.object(3, page(0)))], size: 6, "/Root 1 0 R")
            let direct = file.object(3, page(90)), packed = file.pack([(3, page(180))], number: 4), start = file.output.count
            file.stream(sameObject ? [(3, direct)] : extra ? packed : [], number: 5, "", ends: false)
            file.table([(3, table ? direct : .free(65_535))], size: 6, "/Root 1 0 R /XRefStm \(start) /Prev \(previous)")
            return file.output
        }
        check(PDFObjectReader(sample(table: true, extra: true)) == nil, "two different objects under one number")
        checkEqual(PDFObjectReader(sample(table: true, extra: true, sameObject: true))?.pages()?.first.flatMap { PDFSyntax.integer($0.value("Rotate")) }, 90, "the same object listed twice")
        for (table, extra, rotation) in [(true, false, 90), (false, true, 180)] {
            checkEqual(PDFObjectReader(sample(table: table, extra: extra))?.pages()?.first.flatMap { PDFSyntax.integer($0.value("Rotate")) }, rotation, "in the table: \(table), in the extra stream: \(extra)")
        }
        // 两处都说没有，就是删掉了：不能又翻出前一版的。
        check(PDFObjectReader(sample(table: false, extra: false))?.pages() == nil, "freed in both")
    }

    group("pdf file: an object stream that contradicts the xref is not trusted") {
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 9 9] >>", other = "<< /Type /Font >>", first = page.count + 1
        /// head 是对象流开头的单子，index 是 xref 说的「第几个」。
        func sample(_ head: String, index: Int) -> Data {
            var file = RawPDF.FileWriter(), places: [(number: Int, place: RawPDF.Place)] = []
            for (number, body) in [(1, "<< /Type /Catalog /Pages 2 0 R >>"), (2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>")] { places.append((number, file.object(number, Data(body.utf8)))) }
            let content = head + " " + page + " " + other
            places.append((5, file.object(5, Data("<< /Type /ObjStm /N 2 /First \(head.count + 1) /Length \(content.count) >>\nstream\n\(content)\nendstream".utf8))))
            places += [(3, .packed(5, index)), (4, .packed(5, 1 - min(index, 1)))]
            file.stream(places, number: 6, "/Root 1 0 R")
            return file.output
        }
        for (name, head, index, isRead) in [
            ("as it should be", "3 0 4 \(first)", 0, true), ("listed second", "4 \(first) 3 0", 1, false), ("the wrong place in the list", "3 0 4 \(first)", 1, false),
            ("listed twice", "3 0 3 \(first)", 0, false), ("past the end of the list", "3 0 4 \(first)", 7, false), ("running into the next one", "3 0 4 12", 0, false),
            ("starting past the end", "3 9999 4 9999", 0, false), ("a list longer than it says", "3 0 4 \(first) 7 8 9", 0, true)
        ] { checkEqual(PDFObjectReader(sample(head, index: index))?.pages()?.count, isRead ? 1 : nil, name) }
    }

    group("pdf file: offsets keep all ten digits") {
        // 2 GB 以上的文件造不出来试，只看写出来的那一行。
        for (offset, line) in [(15, "0000000015 00002 n \n"), (2_147_483_648, "2147483648 00002 n \n"), (9_999_999_999, "9999999999 00002 n \n")] {
            checkEqual(PDFUpdate.line(offset: offset, generation: 2), Data(line.utf8))
        }
        checkEqual(PDFUpdate.line(offset: 10_000_000_000, generation: 0), nil, "no room for eleven digits")
    }

    group("pdf file: a file the system really optimized for the web") {
        let output = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let context = CGContext(consumer: CGDataConsumer(data: output)!, mediaBox: &box, [kCGPDFContextCreateLinearizedPDF: true] as CFDictionary)!
        for index in 0..<5 {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 20 + index * 20, y: 20, width: 40, height: 40))
            context.endPDFPage()
        }
        context.closePDF()
        let source = output as Data, text = String(data: source, encoding: .isoLatin1) ?? ""
        // 开头要有登记文件长度和提示流位置的字典，不然就不是那种文件。
        check(text.prefix(400).contains(/\/Linearized 1[\s\S]*\/L \d+[\s\S]*\/H \[/), "test setup: \(text.prefix(200))")
        checkEqual(PDFObjectReader(source)?.pages()?.count, 5)
        let result = try PDFExporter.export(source, markups: [textMarkup(3, "Ink", x: 20, y: 20)])
        check(result.starts(with: source), "appended")
        let exported = try PDFSource.open(result)
        checkEqual((0..<5).map { exported.page(at: $0)?.string?.contains("Ink") == true }, [false, false, false, true, false])
    }

    group("pdf file: random damage never crashes or hangs the reader") {
        // 每次跑的都一样，出了问题能重来。
        var seed: UInt64 = 20_261_224
        func random(_ limit: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(max(limit, 1)))
        }
        let begin = Date()
        var read = 0, tried = 0
        for layout in RawPDF.Layout.allCases {
            var (sample, catalog, info) = harborGuide()
            let data = sample.write(layout, catalog: catalog, info: info)
            for _ in 0..<60 {
                var broken = data
                // 一半改在末尾：xref 和 trailer 都在那里，改别处多半只碰到图。
                for _ in 0...random(4) {
                    let index = random(2) == 0 ? broken.count - 1 - random(min(broken.count, 1_500)) : random(broken.count)
                    broken[index] = [UInt8(random(256)), UInt8(ascii: "0") + UInt8(random(10)), UInt8(ascii: "/"), UInt8(ascii: "<")][random(4)]
                }
                if random(6) == 0 { broken = Data(broken.prefix(random(broken.count))) }
                tried += 1
                guard let reader = PDFObjectReader(broken) else { continue }
                read += 1
                for number in 0..<min(reader.nextNumber, 80) { _ = reader.decoded(PDFSyntax.Reference(number: number)) }
                _ = reader.pages()
            }
        }
        check(read > 20 && read < tried, "some are still readable, some are not: \(read) of \(tried)")
        check(Date().timeIntervalSince(begin) < 30, "\(tried) damaged files took \(Date().timeIntervalSince(begin)) s")
    }
}

private extension [UInt8] {
    /// 把普通 xref 表里每一条的偏移都改大 3。
    var withShiftedOffsets: Data {
        let text = String(data: Data(self), encoding: .isoLatin1) ?? ""
        return text.replacing(/(\d{10}) 00000 n/) { String(format: "%010d 00000 n", (Int($0.1) ?? 0) + 3) }.data(using: .isoLatin1) ?? Data()
    }
}
