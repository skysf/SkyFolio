import CoreGraphics
import Foundation
import PDFKit
import SkyPDF

/// 导出全部页时在原文件后面追加：原来的内容一个字节都不动。做不了追加的几种情况走另一条路，也要给出对的文件。
@MainActor
func pdfAppendChecks() {
    func text(_ page: Int, _ string: String, x: CGFloat = 60, y: CGFloat = 300, width: CGFloat = 180, size: CGFloat = 16) -> PDFMarkup {
        let text = PDFMarkupText(string: string, fontSize: size, color: magenta)
        return PDFMarkup(page: page, frame: CGRect(x: x, y: y, width: width, height: PDFTextLayout.height(of: text, width: width)), content: .text(text))
    }
    /// 除了标注那一块，画面和原来一样；标注那一块有标注的颜色。
    func compare(_ source: Data, _ result: Data, _ marks: [PDFMarkup], _ name: String) throws {
        let old = try PDFSource.open(source), new = try PDFSource.open(result)
        checkEqual(new.pageCount, old.pageCount, "\(name): pages")
        for index in 0..<old.pageCount {
            guard let before = old.page(at: index), let after = new.page(at: index), let was = seen(before), let now = seen(after) else { fail("\(name): page \(index)"); continue }
            let added = marks.filter { $0.page == index }
            let area = added.reduce(CGRect.null) { $0.union($1.frame) }.insetBy(dx: -3, dy: -3)
            check(was.differences(from: now, outside: area) <= 10, "\(name), page \(index + 1): the rest looks the same")
            for mark in added {
                guard case .text = mark.content else { continue }
                let ink = now.count(in: mark.frame, where: isMagenta)
                check(ink > 40, "\(name), page \(index + 1): the markup shows, \(ink) pixels")
            }
        }
    }

    group("pdf append: every xref layout keeps the original bytes, text, links, form and outline") {
        let picture = cornerImage(type: "public.png", transparent: true)
        for layout in RawPDF.Layout.allCases {
            var (sample, catalog, info) = harborGuide()
            let source = sample.write(layout, catalog: catalog + " /PageLabels << /Nums [0 << /S /r >>] >> /Lang (en)", info: info)
            var marks = (0..<4).flatMap { page in
                [text(page, "Approved 已确认 \(page + 1) 入口：东门", width: 260), PDFMarkup(page: page, frame: CGRect(x: 60, y: 380, width: 80, height: 40), content: .image(picture))]
            }
            // 第一页再有一条正压在表单栏上。
            marks.append(text(0, "OVER 压住", x: 200, y: 299, width: 120, size: 13))
            checkEqual(try PDFExporter.losses(exporting: source, markups: marks), [], "\(layout): nothing is lost")
            let result = try PDFExporter.export(source, markups: marks)
            check(result.starts(with: source), "\(layout): the original comes first, byte for byte")
            check(result.count < source.count + 120_000, "\(layout): grew by \(result.count - source.count) bytes")
            checkEqual(PDFObjectReader(result)?.style, PDFObjectReader(source)?.style, "\(layout): appended the way the file is written")
            try compare(source, result, marks, "\(layout)")
            let old = try PDFSource.open(source), new = try PDFSource.open(result)
            for index in 0..<4 {
                let before = old.page(at: index)?.string ?? "", after = new.page(at: index)?.string ?? ""
                for line in before.split(whereSeparator: \.isNewline) where !line.hasPrefix("Vessel") {
                    check(after.contains(line), "\(layout), page \(index + 1): still reads “\(line)”")
                }
                // 「口」和部首同形，全角冒号系统写不进对照表，两样都要读得出来。
                check(after.contains("入口：") && after.contains("东门"), "\(layout), page \(index + 1): look-alikes and punctuation are readable")
                checkEqual(new.findString("已确认 \(index + 1)", withOptions: []).map { $0.pages.map(new.index(for:)) }, [[index]], "\(layout): markup is searchable on its page")
                checkEqual(new.page(at: index)?.label, old.page(at: index)?.label, "\(layout): page label")
                checkEqual(new.page(at: index)?.annotations.count, old.page(at: index)?.annotations.count, "\(layout), page \(index + 1): annotations")
            }
            checkEqual(new.outlineRoot?.numberOfChildren, 4, "\(layout): outline")
            let field = new.page(at: 0)?.annotations.first { $0.type == "Widget" }
            checkEqual(field?.widgetStringValue, "MV Lantern", "\(layout): the covered field keeps its value")
            check(field?.isReadOnly == false, "\(layout): and can still be filled in")
            check(!tails(result, source).contains("ActualText"), "\(layout): nothing between the letters for other readers to trip over")
            // 对照表里没有部首：不靠 PDFKit，直接读文件。
            checkEqual(radicalMaps(result), 0, "\(layout): no radicals in the text maps")

            // 导出的文件再加一次标注、再导出，还是追加。
            let again = try PDFExporter.export(result, markups: [text(1, "Second 第二次", y: 420)])
            check(again.starts(with: result), "\(layout): exported again")
            checkEqual(try PDFSource.open(again).findString("第二次", withOptions: []).count, 1, "\(layout): second markup")
            checkEqual(try PDFSource.open(again).findString("已确认", withOptions: []).count, 4, "\(layout): first markup is still there")
        }
    }

    group("pdf append: whatever state a page leaves behind, markup lands where it was put") {
        let contents: [(String, String, Bool)] = [
            ("moved and never restored", "q 0.3 0 0 0.3 90 40 cm 0 0 1 rg 0 0 100 100 re f", true), ("moved without saving", "0.5 0 0 0.5 30 30 cm 0 0 1 rg 0 0 100 100 re f", true),
            ("a clip left behind", "q 0 0 20 20 re W n 0 0 1 rg 0 0 100 100 re f", true), ("text left open", "BT /F1 12 Tf 3 0 0 3 10 10 Tm 2 Tr (Harbor) Tj", true),
            ("a hidden layer left open", "0 0 1 rg 0 0 60 60 re f /OC /Off BDC 0 1 0 rg 60 0 60 60 re f", true), ("a path left open", "0 0 1 RG 0 0 60 60 re S 10 200 m 200 250 l", true),
            ("nested three deep", "q q 2 0 0 2 0 0 cm q 0 1 -1 0 80 0 cm 0 0 1 rg 0 0 20 20 re f", true), ("nothing at all", "", true),
            ("restored too often", "0.5 0 0 0.5 0 0 cm Q Q 0 0 1 rg 0 0 100 100 re f", false)
        ]
        for (name, content, appends) in contents {
            for rotation in [0, 90] {
                var pdf = RawPDF()
                let pages = pdf.reservePages(1), layer = pdf.add("<< /Type /OCG /Name (Off) >>")
                pdf.page(pages[0], "/MediaBox [20 30 320 330] /Rotate \(rotation)", content: content, resources: "/Properties << /Off \(layer) 0 R >>")
                let source = pdf.finish(catalog: "/OCProperties << /OCGs [\(layer) 0 R] /D << /OFF [\(layer) 0 R] >> >>")
                let mark = text(0, "Ink 墨", x: 150, y: 200, width: 100), result = try PDFExporter.export(source, markups: [mark])
                checkEqual(result.starts(with: source), appends, "\(name), \(rotation): route")
                try compare(source, result, [mark], "\(name), \(rotation)")
                let ink = try PDFSource.open(result).page(at: 0).flatMap(seen)?.bounds(where: isMagenta) ?? .null
                check(mark.frame.insetBy(dx: -2, dy: -2).contains(ink) && ink.width > 30, "\(name), \(rotation): the markup is at \(ink), wanted \(mark.frame)")
            }
        }
    }

    group("pdf append: what pages share, or get from the level above, is never changed for the others") {
        let (source, untouched) = sharedPages(), before = PDFObjectReader(source)
        checkEqual(try PDFSource.open(source).pageCount, 4, "test setup")
        checkEqual(before?.pages()?.count, 4, "test setup")
        for marked in [[0], [2], [0, 2], [1, 3], [0, 1, 2, 3]] {
            let marks = marked.map { text($0, "Ink 墨", x: 30, y: 30, width: 120) }, result = try PDFExporter.export(source, markups: marks)
            check(result.starts(with: source), "\(marked): appended")
            // compare 也管没加标注的页：共用的资源被改掉的话，标注会跑到别的页上。
            try compare(source, result, marks, "marked \(marked)")
            let after = PDFObjectReader(result), old = try PDFSource.open(source), new = try PDFSource.open(result)
            for (name, number) in untouched {
                let reference = PDFSyntax.Reference(number: number)
                checkEqual(after?.value(of: reference), before?.value(of: reference), "\(marked): \(name)")
            }
            for index in 0..<4 {
                checkEqual(new.page(at: index)?.rotation, old.page(at: index)?.rotation, "\(marked), page \(index + 1): rotation")
                check(new.page(at: index)?.string?.contains("Berth \(index + 1)") == true, "\(marked), page \(index + 1): text")
                checkEqual(new.page(at: index)?.string?.contains("Ink") == true, marked.contains(index), "\(marked), page \(index + 1): markup")
            }
        }
    }

    group("pdf append: marks naming a letter only go away when the font can name it instead") {
        // 系统写的文件里，字形说不清是哪个字的，会另外注明（ActualText）。读不懂的对照表系统字体造不出来，照它的写法手写一份。
        let mark = "/Span << /ActualText <FEFF53E3> >> BDC BT /F9 12 Tf 10 10 Td <0001> Tj ET EMC", good = "1 beginbfchar\n<0001> <2F1D>\nendbfchar\nendcmap"
        for (name, map, filter, isFixed) in [("a readable map", good, "", true), ("no map", nil, "", true), ("a map cut short", "1 beginbfchar\n<0001> <2F1D", "", false),
                                             ("a map packed some other way", good, "/Filter /LZWDecode", false)] as [(String, String?, String, Bool)] {
            var pdf = RawPDF()
            let page = pdf.reservePages(1), own = map.map { pdf.stream(Data($0.utf8), filter) }
            let font = pdf.add("<< /Type /Font /Subtype /Type0 /BaseFont /ABCDEF+Harbor /Encoding /Identity-H \(own.map { "/ToUnicode \($0) 0 R" } ?? "") >>")
            let content = pdf.stream(Data(mark.utf8))
            pdf.set(page[0], "<< /Type /Page /Parent \(pdf.pageTree) 0 R /MediaBox [0 0 99 99] /Contents \(content) 0 R /Resources << /Font << /F9 \(font) 0 R >> >> >>")
            guard let reader = PDFObjectReader(pdf.finish()), let sheet = reader.pages()?.first else { fail("\(name): test setup"); continue }
            let importer = PDFObjectImporter(reader, pages: [sheet]), cleaned = importer.actualText.cleaned(sheet).map { String(decoding: $0, as: UTF8.self) }
            checkEqual(cleaned?.contains("ActualText") == false, isFixed, "\(name): the mark is gone")
            checkEqual(importer.hasUnfixableText, !isFixed, "\(name): whether the user is told")
        }
    }

    group("pdf append: what can't be appended to still exports, without the old bytes") {
        var (sample, catalog, info) = harborGuide()
        let source = sample.write(.table, catalog: catalog, info: info), mark = text(0, "Ink 墨")
        let part = try PDFExporter.export(source, markups: [mark], pages: [0, 2])
        checkEqual(ExportRoute(part, from: source), .trimmed, "chosen pages: route")
        checkEqual(try PDFExporter.losses(exporting: source, markups: [mark], pages: [0, 2]), [], "chosen pages: the Chinese text stays searchable")
        checkEqual(radicalMaps(part), 0, "chosen pages: no radicals in the text maps")
        checkEqual((0..<2).map { index in (try? PDFSource.open(part))?.page(at: index)?.string?.contains(index == 0 ? "港口引航手册" : "雾天每两分钟鸣笛一次") }, [true, true])

        // startxref 指偏了一点：PDFKit 修复了才打得开。系统图标里就有这么一份。
        let text = String(data: source, encoding: .isoLatin1) ?? "", start = text.matches(of: /startxref\n(\d+)/).last.flatMap { Int($0.1) } ?? 0
        let broken = text.replacingOccurrences(of: "startxref\n\(start)", with: "startxref\n\(start - 20)").data(using: .isoLatin1) ?? Data()
        checkEqual(try PDFSource.open(broken).pageCount, 4, "test setup: PDFKit repairs it")
        let fixed = try PDFExporter.export(broken, markups: [mark])
        checkEqual(ExportRoute(fixed, from: broken), .trimmed, "a damaged file: route")
        checkEqual(try PDFSource.open(fixed).findString("墨", withOptions: []).count, 1, "a damaged file: markup")
    }

    group("pdf append: markup hanging over the edge, and files PDFKit can't write") {
        let guide = try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf"))
        // 页面是 595 × 842。最后两个：框完全在外面；框还搭着边，写的字却全在外面。
        for (x, y, shows) in [(540, 300, true), (-60, 300, true), (100, 835, true), (900, 900, false), (-170, 300, false)] as [(CGFloat, CGFloat, Bool)] {
            let mark = text(0, "Hanging over 伸出去", x: x, y: y), other = text(0, "Here", x: 60, y: 60)
            checkEqual(try PDFExporter.losses(exporting: guide, markups: [mark]), shows ? [] : [.missingPages], "(\(x), \(y)): what the user is told")
            checkEqual(try PDFExporter.losses(exporting: guide, markups: [mark, other], pages: [0]), shows ? [] : [.missingPages], "(\(x), \(y)): one page")
            checkEqual(try PDFExporter.losses(exporting: guide, markups: [mark, other], pages: [1]), [], "(\(x), \(y)): on a page the user left out")
            let result = try PDFExporter.export(guide, markups: [mark, other])
            check(result.starts(with: guide), "(\(x), \(y)): still appended")
            // 看不见的也不要悄悄留在文字层里。
            let added = try PDFSource.open(result).page(at: 0)?.string ?? ""
            check(shows || !added.contains("over"), "(\(x), \(y)): nothing invisible is added")
        }
        checkEqual(try PDFExporter.export(guide, markups: [text(0, "Gone", x: 900, y: 900)]), guide, "nothing left to add")
        // 文件信息里有个键名不是合法的 UTF-8：PDFKit 写它会崩。追加不经过 PDFKit，照样能导出；要重写时只能报错。
        var pdf = RawPDF()
        for page in pdf.reservePages(2) { pdf.page(page, "/MediaBox [0 0 300 300]", content: "") }
        let odd = pdf.finish(info: "/Tide#FFTable (Harbor)"), mark = text(0, "Ink", x: 20, y: 20)
        check(try PDFExporter.export(odd, markups: [mark]).starts(with: odd), "appended without PDFKit writing it")
        checkThrows(PDFExportError.writeFailed) { try PDFExporter.export(odd, markups: [mark], pages: [0]) }
    }

    group("pdf append: hundreds of pages and over 100 MB stay quick and small in memory") {
        var pdf = RawPDF()
        let pages = pdf.reservePages(300)
        // 压不动的「照片」，每页一张，共 120 MB。
        var seed: UInt64 = 7
        var noise = Data(count: 400_000)
        noise.withUnsafeMutableBytes { bytes in
            for index in stride(from: 0, to: bytes.count, by: 8) {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                bytes.storeBytes(of: seed, toByteOffset: index, as: UInt64.self)
            }
        }
        for (index, page) in pages.enumerated() {
            noise[0] = UInt8(index & 255)
            let photo = pdf.stream(noise, "/Type /XObject /Subtype /Image /Width 800 /Height 500 /ColorSpace /DeviceGray /BitsPerComponent 8")
            pdf.page(page, "/MediaBox [0 0 595 842]", content: "q 400 0 0 250 90 60 cm /P Do Q " + RawPDF.text("Berth \(index + 1)", x: 60, y: 780, size: 20), resources: "/XObject << /P \(photo) 0 R >>")
        }
        let source = pdf.finish(), marks = [text(0, "First 首页"), text(150, "Middle"), text(299, "Last 末页")]
        check(source.count > 115_000_000, "test setup: \(source.count) bytes")
        let before = memory(), start = Date()
        let (result, most) = try watchingMemory { try PDFExporter.export(source, markups: marks) }, seconds = Date().timeIntervalSince(start), used = most - before
        check(result.starts(with: source) && result.count < source.count + 200_000, "grew by \(result.count - source.count) bytes")
        check(seconds < 15, "took \(seconds) s")
        // 结果自己就有 120 MB；再给画图和核对留一些。
        check(used < 500_000_000, "memory grew by \(used / 1_000_000) MB while exporting")
        checkEqual(try PDFSource.open(result).findString("末页", withOptions: []).count, 1)

        // 做到一半取消。前两次一定还没做完；后两次机器忽快忽慢，做完了也算。
        for (share, pages) in [(0.15, nil), (0.4, nil), (0.7, nil), (0.9, nil), (0.15, Array(0..<290))] as [(Double, [Int]?)] {
            let stopped = cancelled(after: seconds * share) { _ = try PDFExporter.export(source, markups: marks, pages: pages) }
            check(stopped.error is CancellationError || (share > 0.5 && stopped.error == nil && stopped.seconds == 0), "cancelled after \(share): \(String(describing: stopped.error))")
            check(stopped.seconds < (pages == nil ? 4 : 15), "cancelled after \(share), \(pages == nil ? "whole" : "part"): stopped \(stopped.seconds) s later")
        }
    }
}

/// 四页，能共用的都共用：资源、页面框、方向写在上级；第一页的内容列表是单独一个对象；第一、三页用同一段内容。
/// 返回加标注时一个都不该动的对象。
private func sharedPages() -> (data: Data, untouched: [(String, Int)]) {
    var pdf = RawPDF()
    let node = pdf.reservePages(1)[0], leaves = (0..<4).map { _ in pdf.add() }
    pdf.leafCount = 4
    let picture = pdf.stream(Data([0, 90, 180, 230]), "/Type /XObject /Subtype /Image /Width 2 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 8")
    let objects = pdf.add("<< /P \(picture) 0 R >>"), resources = pdf.add("<< \(pdf.fonts) /XObject \(objects) 0 R >>")
    let common = pdf.stream(Data("q 60 0 0 40 60 300 cm /P Do Q 0 0 0.8 rg 60 250 60 20 re f 0 g\n".utf8))
    let words = (0..<4).map { pdf.stream(Data(RawPDF.text("Berth \($0 + 1)", x: 60, y: 200, size: 16).utf8)) }, list = pdf.add("[\(common) 0 R \(words[0]) 0 R]")
    pdf.set(node, """
    << /Type /Pages /Parent \(pdf.pageTree) 0 R /Count 4 /Kids [\(leaves.map { "\($0) 0 R" }.joined(separator: " "))] /Resources \(resources) 0 R \
    /MediaBox [10 20 310 420] /CropBox [20 30 300 400] /Rotate 90 >>
    """)
    let page = "<< /Type /Page /Parent \(node) 0 R"
    pdf.set(leaves[0], "\(page) /Contents \(list) 0 R >>")
    pdf.set(leaves[1], "\(page) /Rotate 0 /Contents [\(common) 0 R \(words[1]) 0 R] >>")
    pdf.set(leaves[2], "\(page) /Contents [\(common) 0 R \(words[2]) 0 R] >>")
    pdf.set(leaves[3], "\(page) /CropBox [10 20 310 420] /Contents \(words[3]) 0 R >>")
    return (pdf.finish(), [("page tree", node), ("picture", picture), ("list of pictures", objects), ("resources", resources), ("content", common), ("text", words[0]), ("list of contents", list)])
}

/// 连注释一起画，和阅读器里看到的一样。
@MainActor
func seen(_ page: PDFPage) -> ShownPicture? {
    ShownPicture(size: PDFPageGeometry(page).size) { page.draw(with: .cropBox, to: $0) }
}

/// 追加的那一段。
private func tails(_ result: Data, _ source: Data) -> String { String(data: result.dropFirst(source.count), encoding: .isoLatin1) ?? "" }

/// 有几份文字对照表里还有部首。
private func radicalMaps(_ pdf: Data) -> Int {
    guard let reader = PDFObjectReader(pdf) else { return -1 }
    return (1..<max(2, reader.nextNumber)).count { number in
        guard let font = reader.dictionary(of: PDFSyntax.Reference(number: number)), let map = PDFSyntax.Reference(font["ToUnicode"]),
              let text = reader.decoded(map).flatMap({ String(data: $0, encoding: .isoLatin1) }) else { return false }
        // 对照表里的目标写成 <2F1D> 这样；左边的字形号也是四位，所以只看每行最后一个。
        return text.split(whereSeparator: \.isNewline).contains { line in
            guard let last = line.matches(of: /<([0-9A-Fa-f]{4})>/).last, line.filter({ $0 == "<" }).count > 1, let code = UInt32(last.1, radix: 16) else { return false }
            return 0x2E80...0x2FDF ~= code
        }
    }
}

/// 跑的过程里最多占了多少内存。每 2 毫秒看一次：只比前后的话，中间占过又还掉的看不见。
func watchingMemory<T>(_ body: () throws -> T) rethrows -> (T, Int) {
    let watcher = MemoryWatcher()
    watcher.start()
    defer { watcher.stop() }
    let result = try body()
    return (result, watcher.most)
}

private final class MemoryWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var highest = 0, isDone = false
    var most: Int { lock.withLock { highest } }

    func start() {
        Thread.detachNewThread {
            while !self.lock.withLock({ self.highest = max(self.highest, memory()); return self.isDone }) { usleep(2_000) }
        }
    }

    func stop() { lock.withLock { isDone = true } }
}

/// 进程现在占多少内存，字节。
func memory() -> Int {
    var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}
