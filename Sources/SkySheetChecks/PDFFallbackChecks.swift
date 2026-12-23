import CoreGraphics
import Foundation
import PDFKit
import SkyPDF

/// 做不了追加、由 PDFKit 重写整份文件的那条路：没选的页不能带出去，保不住的要告诉用户，没加标注的页也要和原来一样。
@MainActor
func pdfFallbackChecks() {
    group("pdf rewrite: nothing of the pages left out travels along") {
        // 第二页什么都有：字、图、批注、链接、表单的值、目录。每一样都用自己的记号，导出别的页时整个文件里都不许有。
        let (source, picture) = guideWithSecrets()
        let secrets = ["LEFTTEXT", "LEFTNOTE", "LEFTLINK", "LEFTVALUE", "LEFTFIELD", "LEFTTITLE", "LEFTDEST", "LEFTHIDDEN"]
        /// 整个文件，加上每一段解开的数据流。改过再登记的，前面那一版也算。解不开的单独数出来，不能当成没找到。
        func search(_ pdf: Data) -> (found: [String], hasPicture: Bool, unread: Int) {
            let (pieces, unread) = everything(in: pdf)
            func contains(_ needle: Data) -> Bool { pieces.contains { $0.range(of: needle) != nil } }
            let found = secrets.filter { secret in
                let wide = Data(secret.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] })
                func hex(_ data: Data) -> String { data.map { String(format: "%02X", $0) }.joined() }
                return [Data(secret.utf8), wide].contains { contains($0) || contains(Data(hex($0).utf8)) || contains(Data(hex($0).lowercased().utf8)) }
            }
            return (found, contains(picture), unread)
        }
        // 先看这个找法靠不靠得住：导出的就是这一页时，每一样都要找得到。
        let own = search(try PDFExporter.export(source, markups: [], pages: [1]))
        // 关着的图层本来就不写出来；目标的名字 PDFKit 换成了页码。
        checkEqual(own.found, secrets.filter { !["LEFTHIDDEN", "LEFTDEST"].contains($0) }, "test setup: found when the page is exported")
        check(own.hasPicture, "test setup: the picture is found when its page is exported")
        for (name, marks, pages) in [("one page", [], [0]), ("one page, marked", [textMarkup(0, "Ink 墨")], [0]), ("around it", [textMarkup(2, "Ink 墨")], [0, 2])] as [(String, [PDFMarkup], [Int])] {
            let result = try PDFExporter.export(source, markups: marks, pages: pages), left = search(result)
            checkEqual(ExportRoute(result, from: source), marks.isEmpty ? .rewritten : .trimmed, "\(name): route")
            checkEqual(left.found, [], "\(name): words")
            check(!left.hasPicture, "\(name): the picture")
            checkEqual(left.unread, 0, "\(name): every stream was looked into")
            // 加了标注的页改写过，前后两版都在文件里，都是留下的页。
            checkEqual((String(data: result, encoding: .isoLatin1) ?? "").matches(of: /\/Type \/Page\b(?!s)/).count, pages.count + Set(marks.map(\.page)).count, "\(name): page objects")
        }
    }

    group("pdf rewrite: a scan shared with a page left out is reported when part of it is cropped away") {
        // 左右两页扫在一张图里，两页各裁一半。PDFKit 重写时整张图都写进去（2026-12-24 实测），去不掉，只能说。
        var scan = Data()
        for _ in 0..<100 { scan += Data(repeating: 0x11, count: 100) + Data(repeating: 0xEE, count: 100) }
        let left = "0 0 300 300", right = "300 0 600 300", whole = "0 0 600 300"
        enum Sharing { case picture, content, form, nothing }
        func sample(_ boxes: [(media: String, crop: String)], _ sharing: Sharing) -> Data {
            var pdf = RawPDF()
            let pages = pdf.reservePages(boxes.count), image = "/Type /XObject /Subtype /Image /Width 200 /Height 100 /ColorSpace /DeviceGray /BitsPerComponent 8"
            let draw = Data("q 600 0 0 300 0 0 cm /P Do Q".utf8), shared = pdf.stream(scan, image), content = pdf.stream(draw)
            let form = pdf.stream(draw, "/Type /XObject /Subtype /Form /BBox [0 0 600 300] /Resources << /XObject << /P \(shared) 0 R >> >>")
            for (index, box) in boxes.enumerated() {
                let own = sharing == .nothing ? pdf.stream(scan + Data([UInt8(index)]), image) : shared
                let contents = sharing == .content ? content : pdf.stream(sharing == .form ? Data("/F Do".utf8) : draw)
                pdf.set(pages[index], "<< /Type /Page /Parent \(pdf.pageTree) 0 R /MediaBox [\(box.media)] /CropBox [\(box.crop)] /Contents \(contents) 0 R /Resources << /XObject << /P \(own) 0 R /F \(form) 0 R >> >> >>")
            }
            return pdf.finish()
        }
        let cases: [(String, [(String, String)], Sharing, [PDFExportLoss])] = [
            ("one scan, cropped in two", [(whole, left), (whole, right)], .picture, [.leftOutContent]), ("the same content, too", [(whole, left), (whole, right)], .content, [.leftOutContent]),
            ("pages cut out without a crop box", [(left, left), (right, right)], .picture, [.leftOutContent]), ("inside a shared form", [(whole, left), (whole, right)], .form, [.leftOutContent]),
            ("each page has its own scan", [(whole, left), (whole, right)], .nothing, []), ("both pages show all of it", [(whole, whole), (whole, whole)], .picture, []),
            ("both pages show the same half", [(whole, left), (whole, left)], .content, []), ("the exported page shows all of it", [(whole, whole), (whole, right)], .picture, [])
        ]
        for (name, boxes, sharing, expected) in cases {
            let source = sample(boxes, sharing), mark = textMarkup(0, "Ink", x: 20, y: 20, width: 60)
            checkEqual(try PDFExporter.losses(exporting: source, markups: [], pages: [0]), expected, name)
            checkEqual(try PDFExporter.losses(exporting: source, markups: [mark], pages: [0]), expected, "\(name), marked")
            checkEqual(ExportRoute(try PDFExporter.export(source, markups: [mark], pages: [0]), from: source), .trimmed, "\(name), marked: route")
            checkEqual(try PDFExporter.losses(exporting: source, markups: [mark]), [], "\(name), every page exported")
        }
    }

    group("pdf rewrite: a scan shown in pieces is still reported when the page left out shows another piece") {
        var scan = Data()
        for _ in 0..<60 { for shade in stride(from: 5, through: 245, by: 4) { scan.append(UInt8(shade)) } }
        /// 每一页从这张 600 点宽的图上露出哪几段：把图挪到那里去画，别的部分都在页面外面。
        func sample(_ pages: [[(from: Double, width: Double)]]) -> Data {
            var pdf = RawPDF()
            let numbers = pdf.reservePages(pages.count), image = pdf.stream(scan, "/Type /XObject /Subtype /Image /Width 61 /Height 60 /ColorSpace /DeviceGray /BitsPerComponent 8")
            for (number, pieces) in zip(numbers, pages) {
                // 露在页面左边的要露出图的右头，露在右边的露出左头；中间那段就把整个页面当窗口。
                let draws = pieces.map { piece in "q 600 0 0 300 \(piece.from == 0 ? 300 - piece.width : -piece.from) 0 cm /P Do Q" }.joined(separator: " ")
                pdf.page(number, "/MediaBox [0 0 300 300]", content: draws, resources: "/XObject << /P \(image) 0 R >>")
            }
            return pdf.finish()
        }
        let ends = [(from: 0.0, width: 50.0), (from: 550.0, width: 50.0)], middle = [(from: 150.0, width: 300.0)], leftHalf = [(from: 0.0, width: 300.0)], rightHalf = [(from: 300.0, width: 300.0)]
        let cases: [(String, [[(from: Double, width: Double)]], [Int], [PDFExportLoss])] = [
            ("both ends kept, the middle left out", [ends, middle], [0], [.leftOutContent]), ("the middle kept, both ends left out", [middle, ends], [0], [.leftOutContent]),
            ("two halves kept, the middle left out", [leftHalf, rightHalf, middle], [0, 1], []), ("the same ends", [ends, ends], [0], []), ("one half kept, one end left out", [leftHalf, [(from: 0.0, width: 50.0)]], [0], [])
        ]
        for (name, pages, kept, expected) in cases { checkEqual(try PDFExporter.losses(exporting: sample(pages), markups: [], pages: kept), expected, name) }
    }

    group("pdf rewrite: text added to a page without text of its own is searchable, or the user is told") {
        // 扫描页没有文字层，原来的字一个没少，也说明不了加上去的字搜不搜得到。
        var pdf = RawPDF()
        let pages = pdf.reservePages(2), scan = pdf.stream(Data((0..<3_600).map { UInt8(180 + $0 % 60) }), "/Type /XObject /Subtype /Image /Width 60 /Height 60 /ColorSpace /DeviceGray /BitsPerComponent 8")
        for page in pages { pdf.page(page, "/MediaBox [0 0 400 400]", content: "q 400 0 0 400 0 0 cm /P Do Q", resources: "/XObject << /P \(scan) 0 R >>") }
        let source = pdf.finish(), odd = Data("junk\n".utf8) + source
        // 用户写的整句，标点、声调、表情一个都不能少，读出来还要和导出全部页时一模一样。空白不算：系统把全角标点的宽度记成半个字，
        // 阅读器会在后面多读出一个空格，两条路都这样（2026-12-24 实测），所以带标点的整句拿去查找反而找不到，要去掉空白来比。
        for (sentence, isFound) in [("入口：东门，水深 12 米（已确认）！", false), ("“港口”、《潮汐表》；真的？", false), ("น้ำขึ้นที่ท่าเรือวันนี้", true), ("Tide is high, ready", true), ("潮汐🌊已确认 🚢 Approved", false)] {
            let mark = textMarkup(0, sentence, x: 20, y: 80, width: 370, size: 18)
            @MainActor func read(_ file: Data, _ chosen: [Int]?, _ expected: ExportRoute) throws -> (document: PDFDocument, text: String) {
                let losses = try PDFExporter.losses(exporting: file, markups: [mark], pages: chosen), result = try PDFExporter.export(file, markups: [mark], pages: chosen)
                let document = try PDFSource.open(result)
                checkEqual(losses, [], "\(sentence): what the user is told")
                checkEqual(ExportRoute(result, from: file), expected, "\(sentence): route")
                return (document, document.page(at: 0)?.string ?? "")
            }
            let whole = try read(source, nil, .appended)
            for (route, file, chosen) in [("one page", source, [0]), ("a damaged file", odd, nil)] as [(String, Data, [Int]?)] {
                let (document, text) = try read(file, chosen, .trimmed)
                checkEqual(text, whole.text, "\(sentence), \(route): reads the same as in a whole export")
                if isFound { check(!document.findString(sentence, withOptions: []).isEmpty, "\(sentence), \(route): found as a whole") }
                // 表情会被读到别处去，它前后的字仍然连着。
                let plain = text.filter { !$0.isWhitespace }
                for part in sentence.split(whereSeparator: { "🌊🚢".contains($0) }) { check(plain.contains(part.filter { !$0.isWhitespace }), "\(sentence), \(route): “\(part)” in “\(plain)”") }
                for emoji in sentence.filter({ "🌊🚢".contains($0) }) { check(plain.contains(emoji), "\(sentence), \(route): \(emoji)") }
            }
        }
        for (name, words) in [("English", ["Approved", "harbor"]), ("Chinese", ["港口", "已确认", "入口："]), ("Thai", ["ท่าเรือ", "อนุมัติ", "น้ำขึ้น"]), ("Hindi", ["बंदरगाह", "स्वीकृत"]), ("Korean", ["항구", "승인"]), ("Arabic", ["ميناء", "موافق"])] {
            let mark = textMarkup(0, words.joined(separator: " "), x: 40, y: 80, width: 320, size: 24)
            for (route, file, chosen) in [("one page", source, [0]), ("a damaged file", odd, nil)] as [(String, Data, [Int]?)] {
                let losses = try PDFExporter.losses(exporting: file, markups: [mark], pages: chosen), result = try PDFExporter.export(file, markups: [mark], pages: chosen)
                checkEqual(ExportRoute(result, from: file), .trimmed, "\(name), \(route): route")
                let exported = try PDFSource.open(result), isFound = words.allSatisfy { !exported.findString($0, withOptions: []).isEmpty }
                check(losses == [.text] || (isFound && losses == []), "\(name), \(route): found \(isFound), the user is told \(losses)")
                // 有的文字换一台机器就换一种字体，搜不搜得准不好说；英文总是准的。
                if ["English", "Chinese"].contains(name) { checkEqual(losses, [], "\(name), \(route)") }
            }
        }
    }

    group("pdf rewrite: pages without markup are compared with the original, faint scans included") {
        // 没找到 PDFKit 真会写坏的文件，所以直接试核对的眼力：同一页，换掉或拿掉一样东西。
        func page(_ picture: String, text: Bool = false, box: String = "/MediaBox [0 0 400 600]") throws -> PDFDocument {
            var pdf = RawPDF()
            var shades = Data(), lines = ""
            // 颗粒多的照片：缩小时平不平滑，出来差很多。
            var seed: UInt64 = 7, grain = Data()
            for _ in 0..<120_000 {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                grain.append(UInt8(truncatingIfNeeded: seed >> 40))
            }
            for index in 0..<3_000 { shades.append(UInt8(225 + (index / 60 + index % 60) % 26)) }
            for row in 0..<40 where text { lines += RawPDF.text("Pilots board at the outer buoy one hour before high water", x: 30.4, y: 20.7 + Double(row) * 14, size: 12) }
            let pages = pdf.reservePages(1), scan = pdf.stream(shades, "/Type /XObject /Subtype /Image /Width 60 /Height 50 /ColorSpace /DeviceGray /BitsPerComponent 8")
            let photo = pdf.stream(grain, "/Type /XObject /Subtype /Image /Width 400 /Height 300 /ColorSpace /DeviceGray /BitsPerComponent 8")
            pdf.page(pages[0], box, content: lines + picture, resources: "/XObject << /P \(scan) 0 R /G \(photo) 0 R >>")
            return try PDFSource.open(pdf.finish())
        }
        let scan = "q 400 0 0 600 0 0 cm /P Do Q ", mirrored = "q -400 0 0 600 400 0 cm /P Do Q ", moved = "q 400 0 0 600 0 40 cm /P Do Q ", logo = "0.2 g 340 560 24 24 re f "
        let cases: [(String, String, String, Bool, Bool)] = [
            ("a faint scan", scan, scan, false, true), ("a faint scan, gone", scan, "", false, false), ("a faint scan, mirrored", scan, mirrored, false, false), ("a faint scan, moved", scan, moved, false, false),
            ("a page of text", "", "", true, true), ("a small logo beside a page of text, gone", logo, "", true, false), ("something added", "", logo, true, false), ("a blank page", "", "", false, true)
        ]
        for (name, old, new, text, isSame) in cases {
            let (before, after) = (try page(old, text: text), try page(new, text: text))
            guard let one = before.page(at: 0), let other = after.page(at: 0) else { fail("\(name): test setup"); continue }
            checkEqual(PDFExportCheck.keepsPicture(other, original: one), isSame, name)
        }
        // PDFKit 正常重写的，尺寸、方向、原点再怪也要认得是一样的，不然用户就导不出来了。
        for box in ["/MediaBox [0 0 595.2756 841.8898]", "/MediaBox [50.3 100.7 450.123 700.456] /CropBox [70.11 130.22 430.33 650.44]", "/MediaBox [-100 -50 200.5 450] /Rotate 90", "/MediaBox [0 0 300 500] /Rotate 270", "/MediaBox [0 0 3.3 7.7]", "/MediaBox [0 0 5000 7]"] {
            let before = try page(scan + "q 200 0 0 150 60 60 cm /G Do Q", text: true, box: box), after = try PDFSource.open(before.dataRepresentation() ?? Data())
            guard let one = before.page(at: 0), let other = after.page(at: 0) else { fail("\(box): test setup"); continue }
            check(PDFExportCheck.keepsPicture(other, original: one), box)
        }
    }

    group("pdf rewrite: page labels, layers, special links and restrictions are reported when they get lost") {
        func sample(_ catalog: String, link: String = "") -> Data {
            var pdf = RawPDF()
            let pages = pdf.reservePages(3), layer = pdf.add("<< /Type /OCG /Name (Tides) >>")
            let links = link.isEmpty ? [] : [pdf.add("<< /Type /Annot /Subtype /Link /Rect [10 10 60 30] /Border [0 0 0] \(link.replacingOccurrences(of: "PAGE", with: "\(pages[2]) 0 R")) >>")]
            pdf.page(pages[0], "/MediaBox [0 0 300 300]", content: "/OC /L BDC 0 0 1 rg 100 100 50 50 re f EMC", resources: "/Properties << /L \(layer) 0 R >>", annotations: links)
            for page in pages.dropFirst() { pdf.page(page, "/MediaBox [0 0 300 300]", content: "") }
            return pdf.finish(catalog: catalog.replacingOccurrences(of: "LAYER", with: "\(layer) 0 R"))
        }
        let layers = "/OCProperties << /OCGs [LAYER] /D << >> >>"
        let cases: [(String, Data, [PDFExportLoss])] = [
            ("nothing special", sample(""), []), ("roman page numbers", sample("/PageLabels << /Nums [0 << /S /r >>] >>"), [.features]),
            ("labels that only count from one", sample("/PageLabels << /Nums [0 << /S /D >>] >>"), []), ("layers", sample(layers), [.features]),
            ("a script", sample("", link: "/A << /S /JavaScript /JS (app.beep\\(\\)) >>"), [.features]), ("a link followed by something else", sample("", link: "/A << /S /URI /URI (https://example.com) /Next << /S /JavaScript /JS (app.beep\\(\\)) >> >>"), [.features]),
            ("a web link", sample("", link: "/A << /S /URI /URI (https://example.com) >>"), []), ("a link to a kept page", sample("", link: "/Dest [PAGE /Fit]"), [])
        ]
        for (name, source, expected) in cases {
            let mark = textMarkup(0, "Ink", x: 20, y: 20, width: 60)
            checkEqual(try PDFExporter.losses(exporting: source, markups: [], pages: [0, 2]), expected, name)
            checkEqual(try PDFExporter.losses(exporting: source, markups: [mark], pages: [0, 2]), expected, "\(name), marked")
            checkEqual(ExportRoute(try PDFExporter.export(source, markups: [mark], pages: [0, 2]), from: source), .trimmed, "\(name), marked: route")
            checkEqual(try PDFExporter.losses(exporting: source, markups: [mark]), [], "\(name), every page exported")
            // 前面多了几个字节，读不了结构，全部导出也只能重写。
            let odd = Data("junk\n".utf8) + source
            guard (try? PDFSource.open(odd)) != nil else { fail("\(name): test setup"); continue }
            checkEqual(try PDFExporter.losses(exporting: odd, markups: [mark]), expected, "\(name), every page, written again")
            checkEqual(ExportRoute(try PDFExporter.export(odd, markups: [mark]), from: odd), .trimmed, "\(name), every page, written again: route")
        }
        // 不让复制、打印的：PDFKit 重写以后限制还在；哪天系统不这么做了，就得说。
        let locked = lockedPDF(user: nil, owner: "quay", pages: 2), mark = textMarkup(0, "Allowed", x: 20, y: 20, width: 90)
        checkEqual(try PDFSource.open(locked).allowsPrinting, false, "test setup")
        for pages in [nil, [0]] as [[Int]?] {
            let losses = try PDFExporter.losses(exporting: locked, markups: [mark], pages: pages), exported = try PDFSource.open(PDFExporter.export(locked, markups: [mark], pages: pages))
            check((!exported.allowsPrinting && !exported.allowsCopying) || losses.contains(.features), "restrictions stay, or the user is told: \(losses)")
        }
    }
}

/// 三页，第二页上什么都有。返回那一页的图。
private func guideWithSecrets() -> (Data, picture: Data) {
    var pdf = RawPDF(), seed: UInt64 = 11
    let pages = pdf.reservePages(3), picture = Data((0..<2_400).map { _ -> UInt8 in
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return UInt8(truncatingIfNeeded: seed >> 40)
    })
    let image = pdf.stream(picture, "/Type /XObject /Subtype /Image /Width 60 /Height 40 /ColorSpace /DeviceGray /BitsPerComponent 8")
    let note = pdf.add("<< /Type /Annot /Subtype /Text /Rect [20 260 40 280] /F 4 /T (Harbor Office) /Contents (LEFTNOTE) >>")
    let link = pdf.add("<< /Type /Annot /Subtype /Link /Rect [20 20 90 40] /Border [0 0 0] /A << /S /URI /URI (https://example.com/LEFTLINK) >> >>")
    let field = pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T (LEFTFIELD) /V (LEFTVALUE) /DA (/F1 12 Tf 0 g) /F 4 /Rect [100 20 200 40] >>")
    let jump = pdf.add("<< /Type /Annot /Subtype /Link /Rect [20 20 90 40] /Border [0 0 0] /Dest (LEFTDEST) >>")
    let layer = pdf.add("<< /Type /OCG /Name (Off) >>")
    let own = "/XObject << /P \(image) 0 R >> /Properties << /Off \(layer) 0 R >>"
    // 三页共用一份资源：没选的那页的图，留下的页也「认得」。
    pdf.page(pages[0], "/MediaBox [0 0 300 300]", content: RawPDF.text("Kept", x: 20, y: 200, size: 14), resources: own, annotations: [jump])
    pdf.page(pages[1], "/MediaBox [0 0 300 300]", content: RawPDF.text("LEFTTEXT", x: 20, y: 200, size: 14) + "q 60 0 0 40 100 100 cm /P Do Q /OC /Off BDC " + RawPDF.text("LEFTHIDDEN", x: 20, y: 100, size: 14) + " EMC",
             resources: own, annotations: [note, link, field])
    pdf.page(pages[2], "/MediaBox [0 0 300 300]", content: RawPDF.text("Kept", x: 20, y: 200, size: 14), resources: own)
    let outline = pdf.add(), items = (0..<2).map { _ in pdf.add() }
    pdf.set(outline, "<< /Type /Outlines /First \(items[0]) 0 R /Last \(items[1]) 0 R /Count 2 >>")
    pdf.set(items[0], "<< /Title (Kept) /Parent \(outline) 0 R /Next \(items[1]) 0 R /Dest [\(pages[0]) 0 R /Fit] >>")
    pdf.set(items[1], "<< /Title (LEFTTITLE) /Parent \(outline) 0 R /Prev \(items[0]) 0 R /Dest [\(pages[1]) 0 R /Fit] >>")
    let data = pdf.finish(catalog: """
        /Outlines \(outline) 0 R /AcroForm << /Fields [\(field) 0 R] /DR << \(pdf.fonts) >> >> /Names << /Dests << /Names [(LEFTDEST) [\(pages[1]) 0 R /Fit]] >> >> \
        /OCProperties << /OCGs [\(layer) 0 R] /D << /OFF [\(layer) 0 R] >> >>
        """)
    return (data, picture)
}

/// 整个文件的字节，和里面每一段数据流解开的样子。直接从头扫，不看 xref：没人指着的旧对象也在。第二个数是解不开的有几段。
private func everything(in pdf: Data) -> ([Data], Int) {
    var pieces = [pdf], unread = 0
    let text = String(data: pdf, encoding: .isoLatin1) ?? ""
    for match in text.matches(of: /<<((?:[^s]|s(?!tream))*?)>>\s*stream\r?\n/) {
        let start = pdf.startIndex + text.unicodeScalars.distance(from: text.startIndex, to: match.range.upperBound)
        guard let length = match.1.firstMatch(of: /\/Length (\d+)(?! \d+ R)/).flatMap({ Int($0.1) }), start + length <= pdf.endIndex else { unread += 1; continue }
        let raw = Data(pdf[start..<(start + length)])
        if !match.1.contains("/Filter") { pieces.append(raw) } else if match.1.contains("/Filter /FlateDecode") || match.1.contains("/Filter [ /FlateDecode ]") {
            // 头两个字节是 zlib 的，系统的解法不认。
            guard let plain = try? (Data(raw.dropFirst(2)) as NSData).decompressed(using: .zlib) as Data else { unread += 1; continue }
            pieces.append(plain)
        } else { unread += 1 }
    }
    return (pieces, unread)
}
