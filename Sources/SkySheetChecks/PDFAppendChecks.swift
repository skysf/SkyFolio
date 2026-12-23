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

    group("pdf append: what can't be appended to still exports, without the old bytes") {
        var (sample, catalog, info) = harborGuide()
        let source = sample.write(.table, catalog: catalog, info: info), mark = text(0, "Ink 墨")
        let part = try PDFExporter.export(source, markups: [mark], pages: [0, 2])
        check(!part.starts(with: source), "chosen pages: written again")
        // 没选的页不能留在文件里：解开每一个数据流，找那一页的字。
        let reader = PDFObjectReader(part)
        let leftovers = (1..<max(2, reader?.nextNumber ?? 1)).contains { number in
            reader?.decoded(PDFSyntax.Reference(number: number)).map { $0.range(of: Data("Berth".utf8)) != nil } ?? false
        }
        check(reader != nil && !leftovers, "chosen pages: nothing of the others is left in the file")
        checkEqual(try PDFExporter.losses(exporting: source, markups: [mark], pages: [0, 2]), [], "chosen pages: the Chinese text stays searchable")
        checkEqual(radicalMaps(part), 0, "chosen pages: no radicals in the text maps")
        checkEqual((0..<2).map { index in (try? PDFSource.open(part))?.page(at: index)?.string?.contains(index == 0 ? "港口引航手册" : "雾天每两分钟鸣笛一次") }, [true, true])

        // startxref 指偏了一点：PDFKit 修复了才打得开。系统图标里就有这么一份。
        let text = String(data: source, encoding: .isoLatin1) ?? "", start = text.matches(of: /startxref\n(\d+)/).last.flatMap { Int($0.1) } ?? 0
        let broken = text.replacingOccurrences(of: "startxref\n\(start)", with: "startxref\n\(start - 20)").data(using: .isoLatin1) ?? Data()
        checkEqual(try PDFSource.open(broken).pageCount, 4, "test setup: PDFKit repairs it")
        let fixed = try PDFExporter.export(broken, markups: [mark])
        check(!fixed.starts(with: broken), "a damaged file is written again")
        checkEqual(try PDFSource.open(fixed).findString("墨", withOptions: []).count, 1, "a damaged file: markup")
    }

    group("pdf append: markup hanging over the edge, and files PDFKit can't write") {
        let guide = try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf"))
        for frame in [CGPoint(x: 540, y: 300), CGPoint(x: -60, y: 300), CGPoint(x: 100, y: 835), CGPoint(x: 900, y: 900)] {
            let mark = text(0, "Hanging over 伸出去", x: frame.x, y: frame.y)
            checkEqual(try PDFExporter.losses(exporting: guide, markups: [mark]), [], "\(frame)")
            check(try PDFExporter.export(guide, markups: [mark]).starts(with: guide), "\(frame): still appended")
        }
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
        let before = memory(), start = Date(), result = try PDFExporter.export(source, markups: marks), seconds = Date().timeIntervalSince(start), used = memory() - before
        check(result.starts(with: source) && result.count < source.count + 200_000, "grew by \(result.count - source.count) bytes")
        check(seconds < 15, "took \(seconds) s")
        // 结果自己就有 120 MB；再给画图和核对留一些。
        check(used < 500_000_000, "memory grew by \(used / 1_000_000) MB")
        checkEqual(try PDFSource.open(result).findString("末页", withOptions: []).count, 1)
    }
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

/// 进程现在占多少内存，字节。
private func memory() -> Int {
    var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}
