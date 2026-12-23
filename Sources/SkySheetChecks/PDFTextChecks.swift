import CoreGraphics
import CoreText
import Foundation
import PDFKit
import SkyDocs
import SkyPDF

@MainActor
func pdfTextChecks() {
    group("pdf: text boxes wrap mixed text, manual breaks, long words and nothing at all") {
        func height(_ string: String, _ width: CGFloat = 200, _ size: CGFloat = 18) -> CGFloat {
            PDFTextLayout.height(of: PDFMarkupText(string: string, fontSize: size), width: width)
        }
        let one = height("a")
        check(one >= 18 && one <= 27, "one line of 18 pt is \(one)")
        checkEqual(height(""), one, "an empty box is one line tall")
        checkEqual(height("港口"), one, "Chinese uses the same line height")
        checkEqual(height("a\nb"), height("a\r\nb"), "CRLF is one break")
        checkEqual(height("a\n"), height("a\nb"), "a trailing break opens a line")
        check(height("a\n\nb") > height("a\nb"), "blank lines count")
        check(height(String(repeating: "W", count: 60)) > one * 3, "a word wider than the box breaks")
        check(height(String(repeating: "港口引航", count: 20)) > one * 6, "Chinese wraps without spaces")
        for width in [-5, 0, 0.5, 3] as [CGFloat] { checkEqual(height("abc", width), height("a\nb\nc"), "box narrower than a letter: \(width)") }
        checkEqual(height("👨‍👩‍👧‍👦👨‍👩‍👧‍👦", 1), height("a\nb"), "never splits an emoji")
        for size in [8, 13.5, 120] as [CGFloat] { check(height("Ag", 900, size) < size * 1.5, "\(size) pt") }

        // 画出来的墨迹都在量出来的高度里，最后一行没丢。
        let text = PDFMarkupText(string: "Harbor pilot 港口引航，第一行很长要换行。\n\nSupercalifragilisticexpialidocious_and_more\n末行 gjpqy", fontSize: 17)
        let width: CGFloat = 150, tall = PDFTextLayout.height(of: text, width: width)
        let picture = ShownPicture(size: CGSize(width: 260, height: 400)) { context in
            context.translateBy(x: 0, y: 400)
            context.scaleBy(x: 1, y: -1)
            // 存着的高度是旧的也不许裁掉字。
            PDFTextLayout.draw(text, in: CGRect(x: 40, y: 50, width: width, height: 5), context: context)
        }
        let ink = picture?.bounds { red, _, _ in red < 128 } ?? .null
        check(CGRect(x: 39, y: 50, width: width + 2, height: tall).contains(ink), "ink \(ink) inside width \(width), height \(tall)")
        check(ink.maxY > 50 + tall - 8, "the last line is drawn")
    }

    group("pdf: sample file matches its generator") {
        checkEqual(try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf")), harborGuidePDF(),
                   "run SkySheetChecks --write-pdf-sample Fixtures/Documents/HarborGuide.pdf")
        checkEqual(DocumentKind(url: fixtureURL("Documents/HarborGuide.pdf")), .pdf)
    }

    group("pdf: text for AI, page by page") {
        let bytes = try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf"))
        let model = try PDFTextReader.read(bytes)
        let headings = model.blocks.filter { $0.kind == .heading }
        checkEqual(headings.map(\.text), ["Page 1", "Page 2", "Page 3", "Page 4"])
        check(headings.allSatisfy { $0.level == 2 }, "level 2")
        let sections = pageBlocks(model)
        checkEqual(sections[0].map(\.text), [
            "Harbor Pilot Guide", "港口引航手册",
            "Ships longer than 120 metres take a pilot at the outer buoy. The pilot boat leaves the east quay one hour before high water.",
            "Small craft keep to the south channel and listen on channel 12.",
            "Vessel", "Harbor office website", "Go to signal stations", "Form fields:\nvessel: MV Lantern"
        ])
        check(sections[0][2].markdown.contains("pilot at the\nouter buoy"), "lines stay separate when reading")
        check(sections[1].contains { $0.markdown.contains("MV Heron") } && sections[1].first?.text == "Berth schedule", "rotated page")
        check(sections[2].contains { $0.text == "雾天每两分钟鸣笛一次。" }, "Chinese text")
        checkEqual(sections[3].map(\.kind), [.unsupported], "a scanned page says so where it is read")
        checkEqual(model.unreadable, ["page 4: no text layer (scanned, drawn or blank)"])
        let comment = model.annotations.first
        checkEqual(comment?.kind, .comments)
        checkEqual(comment?.text, "Check the tide table before printing.")
        checkEqual(comment?.author, "Harbor Office")
        checkEqual(comment?.anchors, [headings[0].id], "comments are anchored to their page")
        checkEqual(Set(model.blocks.map(\.id)).count, model.blocks.count, "unique ids")

        // 导出时加上去的字，AI 也读得到。
        let text = PDFMarkupText(string: "Approved 已批准")
        let marked = try PDFExporter.export(bytes, markups: [PDFMarkup(page: 3, frame: CGRect(x: 40, y: 40, width: 200, height: 22), content: .text(text))])
        let after = try pageBlocks(PDFTextReader.read(marked))
        checkEqual(after.last?.map(\.text), ["Approved 已批准"], "exported markup is on the page it was added to")
        check(after.count == 4 && !after.dropLast().joined().contains { $0.text.contains("Approved") }, "and on no other page")
    }

    group("pdf: scans, notes on the page, passwords, and cancelling") {
        var pdf = RawPDF()
        let pages = pdf.reservePages(9)
        for (index, page) in pages.enumerated() {
            let note = pdf.add("<< /Type /Annot /Subtype /FreeText /Rect [10 10 90 40] /DA (/F1 12 Tf 0 g) /Contents (Typed on page \(index + 1)) >>")
            let secret = pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /Ff 8192 /T (code) /V (1234) /Contents (1234) /DA (/F1 12 Tf 0 g) /Rect [10 60 90 80] >>")
            pdf.page(page, "/MediaBox [0 0 200 200]", content: [0, 3].contains(index) ? RawPDF.text("Quay \(index + 1)", x: 20, y: 150, size: 14) : "",
                     annotations: index == 0 ? [note, secret] : [])
        }
        let source = pdf.finish()
        let model = try PDFTextReader.read(source)
        checkEqual(model.unreadable, ["pages 2-3, 5-9: no text layer (scanned, drawn or blank)"])
        // 按页核对整页内容：密码栏要真的认出来、写着 (hidden)，光查「哪里都没有 1234」的话，这一栏根本没读到也会过。
        checkEqual(pageBlocks(model)[0].map(\.text), ["Quay 1", "Typed on page 1", "Form fields:\ncode: (hidden)"], "text typed onto the page is page text")
        checkEqual(pageBlocks(model)[3].map(\.text), ["Quay 4"])
        for index in [1, 2, 4, 5, 6, 7, 8] { checkEqual(pageBlocks(model)[index].map(\.kind), [.unsupported], "page \(index + 1)") }
        let everything = model.blocks.flatMap { [$0.text, $0.markdown] } + model.annotations.flatMap { [$0.text, $0.author ?? ""] }
        check(!everything.contains { $0.contains("1234") }, "the password is nowhere in the text, markdown or comments")
        checkThrows(PDFSourceError.unreadable) { try PDFTextReader.read(Data()) }

        // 作者禁止复制、但不用密码就能打开的：文字层是有的，不能说成扫描件。
        let locked = NSMutableData()
        var paper = CGRect(x: 0, y: 0, width: 300, height: 300)
        if let consumer = CGDataConsumer(data: locked),
           let context = CGContext(consumer: consumer, mediaBox: &paper, [kCGPDFContextOwnerPassword: "quay", kCGPDFContextAllowsCopying: false] as CFDictionary) {
            context.beginPDFPage(nil)
            context.translateBy(x: 0, y: 300)
            context.scaleBy(x: 1, y: -1)
            PDFTextLayout.draw(PDFMarkupText(string: "Restricted tide table"), in: CGRect(x: 20, y: 20, width: 260, height: 30), context: context)
            context.endPDFPage()
            context.closePDF()
        }
        let restricted = try PDFTextReader.read(locked as Data)
        check(restricted.blocks.contains { $0.text.contains("Restricted tide table") }, "copy-restricted text: \(restricted.blocks.map(\.text)) \(restricted.unreadable)")

        let done = DispatchSemaphore(value: 0)
        let box = CancelledRead()
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try PDFTextReader.read(source) } catch { box.cancelled = error is CancellationError }
            done.signal()
        }
        check(done.wait(timeout: .now() + 20) == .success && box.cancelled, "a cancelled task stops reading")
        task.cancel()
    }

    group("pdf: only what the page shows reaches the AI") {
        for turned in [0, 90, 180, 270] {
            var pdf = RawPDF()
            let page = pdf.reservePages(1)[0]
            var notes: [Int] = []
            // 每种位置、每种标志位各放三样：填好的表单栏、写在页面上的字、便签。
            func add(_ name: String, _ rect: String, _ flags: String = "") {
                for kind in ["/Widget /FT /Tx /T (\(name)) /V (field \(name))", "/FreeText /Contents (typed \(name))", "/Text /T (Clerk) /Contents (note \(name))"] {
                    notes.append(pdf.add("<< /Type /Annot /Subtype \(kind) /DA (/F1 12 Tf 0 g) /Rect [\(rect)] \(flags) >>"))
                }
            }
            add("plain", "110 120 190 140")
            add("locked", "110 120 190 140", "/F 132")
            add("edge", "80 120 160 140", "/F 4")
            add("hidden", "110 120 190 140", "/F 2")
            add("hidden-print", "110 120 190 140", "/F 6")
            add("noview", "110 120 190 140", "/F 32")
            add("noview-print", "110 120 190 140", "/F 36")
            add("outside", "10 20 90 40", "/F 4")
            notes.append(pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T (store) /V (4417) /DA (/F1 12 Tf 0 g) /F 4 /Rect [0 0 0 0] >>"))
            notes.append(pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T (dot) /V (4417) /DA (/F1 12 Tf 0 g) /F 4 /Rect [150 150 150 150] >>"))
            let body = [("Berth list", 120, 250), ("Quay fees", 120, 200), ("Resting on the edge", 120, 101), ("Above", 120, 340),
                        ("Below", 120, 60), ("Left", 20, 200), ("Right", 330, 200)].map { RawPDF.text($0.0, x: $0.1, y: $0.2, size: 12) }.joined()
            pdf.page(page, "/MediaBox [0 0 400 400] /CropBox [100 100 300 300] /Rotate \(turned)", content: body, annotations: notes)
            let model = try PDFTextReader.read(pdf.finish())
            // 字没有跟着页面转，转过的页分段会不一样，这里只管有哪些词。
            func words(_ text: String) -> Set<String> { Set(text.split(whereSeparator: \.isWhitespace).map(String.init)) }
            checkEqual(words(pageBlocks(model)[0].map(\.text).joined(separator: "\n")), words("""
                Berth list Quay fees Resting on the edge typed plain typed locked typed edge \
                Form fields: plain: field plain locked: field locked edge: field edge
                """), "turned \(turned)")
            checkEqual(model.annotations.map(\.text), ["note plain", "note locked", "note edge"], "comments, turned \(turned)")
        }
    }

    group("pdf: radicals that look like ordinary characters are read as those characters") {
        // 字体把三个字形说成 港、⼝（部首）、⻔（部首），和 Mac 重新存过的中文 PDF 一样。
        var pdf = RawPDF()
        let page = pdf.reservePages(1)[0]
        let map = pdf.stream(Data("""
            /CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /Look def /CMapType 2 def
            1 begincodespacerange <00> <FF> endcodespacerange
            3 beginbfchar <41> <6E2F> <42> <2F1D> <43> <2ED4> endbfchar
            endcmap end end
            """.utf8))
        let font = pdf.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /ToUnicode \(map) 0 R >>")
        func hex(_ text: String) -> String { "<FEFF" + text.utf16.map { String(format: "%04X", $0) }.joined() + ">" }
        // 前面的要换；后面这些都不是「看着一样的汉字」，一个也不许动。
        let untouched = "ＡＢ（1）：①㎡ﬁ²⺈⺀㇐〇々", radicals = "⼿写\u{2ECB}牌", normal = "手写车牌"
        let notes = [
            pdf.add("<< /Type /Annot /Subtype /FreeText /DA (/F1 12 Tf 0 g) /F 4 /Rect [20 20 180 40] /Contents \(hex(radicals + untouched)) >>"),
            pdf.add("<< /Type /Annot /Subtype /Text /F 4 /Rect [20 60 40 80] /T \(hex("\u{2EE2}⽅")) /Contents \(hex(radicals + untouched)) >>"),
            pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /DA (/F1 12 Tf 0 g) /F 4 /Rect [60 60 180 80] /T \(hex("⼊\u{2F1D}")) /V \(hex(radicals + untouched)) >>")
        ]
        let content = pdf.stream(Data("BT /R 14 Tf 20 150 Td (ABC) Tj ET".utf8))
        pdf.set(page, """
            << /Type /Page /Parent \(pdf.pageTree) 0 R /MediaBox [0 0 200 200] /Contents \(content) 0 R /Resources << /Font << /R \(font) 0 R >> >> \
            /Annots [\(notes.map { "\($0) 0 R" }.joined(separator: " "))] >>
            """)
        let model = try PDFTextReader.read(pdf.finish())
        checkEqual(pageBlocks(model)[0].map(\.text), ["港口门", normal + untouched, "Form fields:\n入口: \(normal)\(untouched)"])
        checkEqual(pageBlocks(model)[0].first?.markdown, "港口门", "markdown")
        checkEqual(model.annotations.map(\.text), [normal + untouched], "comments")
        checkEqual(model.annotations.map(\.author), ["马方"])

        // 214 个康熙部首都换成常用区的一个字。
        var all = RawPDF()
        let kangxi = String(String.UnicodeScalarView((0x2F00...0x2FD5).compactMap(Unicode.Scalar.init)))
        let one = all.reservePages(1)[0]
        let note = all.add("<< /Type /Annot /Subtype /FreeText /DA (/F1 12 Tf 0 g) /F 4 /Rect [20 20 180 40] /Contents \(hex(kangxi)) >>")
        all.page(one, "/MediaBox [0 0 200 200]", content: "", annotations: [note])
        let read = try pageBlocks(PDFTextReader.read(all.finish()))[0].last?.text ?? ""
        checkEqual(read.unicodeScalars.count, 214)
        check(read.unicodeScalars.allSatisfy { 0x4E00...0x9FFF ~= $0.value } && read.hasPrefix("一丨丶丿乙") && read.hasSuffix("齊齒龍龜龠"), read)

        // 系统重新保存样例：第一页的「港口引航手册」没有加过标注，照样搜得到。
        let saved = PDFDocument(data: try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf")))?.dataRepresentation() ?? Data()
        check(try pageBlocks(PDFTextReader.read(saved))[0].contains { $0.text.contains("港口引航手册") }, "a PDF saved again by the system")

        // 同一个部首在不同字体里可能是不同的字：宋体的「口」存出来是 ⼜，黑体的「广」是 ⼲。一行里混着用也要分清。
        let words = "港口又广干户黑飞飘龍网王目门长民食"
        for names in [["STSong"], ["STHeitiSC-Light"], ["PingFangSC-Regular"], ["STSong", "PingFangSC-Regular", "STHeitiSC-Light"]] {
            let line = NSMutableAttributedString()
            for name in names {
                line.append(NSAttributedString(string: words, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(name as CFString, 12, nil)]))
            }
            let data = NSMutableData()
            var paper = CGRect(x: 0, y: 0, width: 800, height: 100)
            guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &paper, nil) else { return fail("no PDF context") }
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 20, y: 50)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.endPDFPage()
            context.closePDF()
            let saved = PDFDocument(data: data as Data)?.dataRepresentation() ?? Data()
            checkEqual(try pageBlocks(PDFTextReader.read(saved))[0].map(\.text), [String(repeating: words, count: names.count)], names.joined(separator: " + "))
        }
    }
}

/// 每一页标题下面的内容。
private func pageBlocks(_ model: DocumentModel) -> [[DocumentBlock]] {
    model.blocks.indices.filter { model.blocks[$0].kind == .heading }.map { model.section(at: $0).dropFirst().map { model.blocks[$0] } }
}

/// 只在后台写一次，等信号量以后才读。
private final class CancelledRead: @unchecked Sendable { var cancelled = false }
