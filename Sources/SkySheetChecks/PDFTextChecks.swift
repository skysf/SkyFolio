import CoreGraphics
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
        let headings = model.blocks.indices.filter { model.blocks[$0].kind == .heading }
        checkEqual(headings.map { model.blocks[$0].text }, ["Page 1", "Page 2", "Page 3", "Page 4"])
        check(headings.allSatisfy { model.blocks[$0].level == 2 }, "level 2")
        let sections = headings.map { model.section(at: $0).dropFirst().map { model.blocks[$0] } }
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
        checkEqual(comment?.anchors, [model.blocks[headings[0]].id], "comments are anchored to their page")
        checkEqual(Set(model.blocks.map(\.id)).count, model.blocks.count, "unique ids")

        // 导出时加上去的字，AI 也读得到。
        let text = PDFMarkupText(string: "Approved 已批准")
        let marked = try PDFExporter.export(bytes, markups: [PDFMarkup(page: 3, frame: CGRect(x: 40, y: 40, width: 200, height: 22), content: .text(text))])
        check(try PDFTextReader.read(marked).blocks.contains { $0.text.contains("Approved 已批准") }, "exported markup")
    }

    group("pdf: scans, notes on the page, passwords, and cancelling") {
        var pdf = RawPDF()
        let pages = pdf.reservePages(9)
        for (index, page) in pages.enumerated() {
            let note = pdf.add("<< /Type /Annot /Subtype /FreeText /Rect [10 10 90 40] /DA (/F1 12 Tf 0 g) /Contents (Typed on page \(index + 1)) >>")
            let secret = pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /Ff 8192 /T (code) /V (1234) /DA (/F1 12 Tf 0 g) /Rect [10 60 90 80] >>")
            pdf.page(page, "/MediaBox [0 0 200 200]", content: [0, 3].contains(index) ? RawPDF.text("Quay \(index + 1)", x: 20, y: 150, size: 14) : "",
                     annotations: index == 0 ? [note, secret] : [])
        }
        let source = pdf.finish()
        let model = try PDFTextReader.read(source)
        checkEqual(model.unreadable, ["pages 2-3, 5-9: no text layer (scanned, drawn or blank)"])
        check(model.blocks.contains { $0.text == "Typed on page 1" }, "text typed onto the page is page text")
        check(!model.blocks.contains { $0.text.contains("1234") }, "password fields stay hidden")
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
}

/// 只在后台写一次，等信号量以后才读。
private final class CancelledRead: @unchecked Sendable { var cancelled = false }
