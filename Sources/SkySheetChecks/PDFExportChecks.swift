import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import SkyPDF

private let magenta = PDFMarkupColor(red: 1, green: 0, blue: 1)

private func textMarkup(_ page: Int, _ string: String, x: CGFloat = 40, y: CGFloat = 60, width: CGFloat = 200, size: CGFloat = 18) -> PDFMarkup {
    let text = PDFMarkupText(string: string, fontSize: size, color: magenta)
    return PDFMarkup(page: page, frame: CGRect(x: x, y: y, width: width, height: PDFTextLayout.height(of: text, width: width)), content: .text(text))
}

private func isMagenta(_ red: Int, _ green: Int, _ blue: Int) -> Bool { red > 180 && blue > 180 && green < 120 }

/// 每一页一种框和旋转。原内容是一块灰底、右下角（转正以后的位置各不相同）一个蓝块和一行字。
private func turnedPages() -> (data: Data, names: [String]) {
    let boxes: [(String, String)] = [0, 90, 180, 270].map { ("rotate \($0), crop, origin off zero", "/MediaBox [50 100 450 700] /CropBox [70 130 430 650] /Rotate \($0)") }
        + [("rotate -90", "/MediaBox [0 0 300 500] /Rotate -90"), ("rotate 450, negative origin", "/MediaBox [-100 -50 200 450] /Rotate 450"),
           ("crop larger than the media box", "/MediaBox [0 0 400 600] /CropBox [-20 -20 380 700]"), ("small page", "/MediaBox [0 0 280 260]")]
    var pdf = RawPDF()
    let pages = pdf.reservePages(boxes.count)
    for (page, box) in zip(pages, boxes) {
        pdf.page(page, box.1, content: "0.9 g -200 -200 1200 1200 re f 0 0 0.8 rg 75 135 60 30 re f 0 g\n" + RawPDF.text("Harbor", x: 80, y: 200, size: 24))
    }
    return (pdf.finish(), boxes.map(\.0))
}

@MainActor
func pdfExportChecks() {
    group("pdf: markup lands where the user put it, for every rotation and box") {
        let (source, names) = turnedPages()
        let before = source
        let image = cornerImage(type: "public.png", transparent: true)
        let marks = names.indices.flatMap { page in
            [textMarkup(page, "Pilot 港口引航 wraps here"),
             PDFMarkup(page: page, frame: CGRect(x: 150, y: 150, width: 80, height: 40), content: .image(image))]
        }
        let result = try PDFExporter.export(source, markups: marks)
        checkEqual(source, before, "source bytes")
        let original = try PDFSource.open(source), exported = try PDFSource.open(result)
        checkEqual(exported.pageCount, names.count)
        for (index, name) in names.enumerated() {
            guard let old = original.page(at: index), let new = exported.page(at: index),
                  let was = ShownPicture(old), let now = ShownPicture(new), let content = new.pageRef else { fail(name); continue }
            checkEqual(new.rotation, old.rotation, "\(name): rotation")
            checkEqual(new.bounds(for: .mediaBox).size, old.bounds(for: .mediaBox).size, "\(name): media box")
            checkEqual(new.bounds(for: .cropBox).size, old.bounds(for: .cropBox).size, "\(name): crop box")
            let size = PDFPageGeometry(old).size
            checkEqual(size, ShownPicture.size(content), "\(name): shown size")

            let text = marks[index * 2], frame = text.frame
            let ink = now.bounds(where: isMagenta)
            check(frame.insetBy(dx: -1.5, dy: -1.5).contains(ink), "\(name): text ink \(ink) stays in \(frame)")
            check(ink.minX < frame.minX + 4 && ink.minY < frame.minY + 8 && ink.maxY > frame.maxY - 10, "\(name): text fills its box \(ink)")
            // 屏幕上怎么画（同一份排版直接画），导出的就该长什么样：换行、位置都一样。
            func screen(shifted: CGFloat = 0) -> ShownPicture? {
                ShownPicture(size: size) { context in
                    context.saveGState()
                    if let page = old.pageRef {
                        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
                        context.drawPDFPage(page)
                    }
                    context.restoreGState()
                    context.translateBy(x: shifted, y: size.height)
                    context.scaleBy(x: 1, y: -1)
                    marks[index * 2].draw(in: context)
                    marks[index * 2 + 1].draw(in: context)
                }
            }
            let different = screen()?.differences(from: now) ?? .max
            check(different <= 30, "\(name): export matches the screen, \(different) pixels differ")
            check(screen(shifted: 3)?.differences(from: now) ?? 0 > 200, "\(name): a 3 pt shift would be noticed")

            check(now.isClose(170, 160, [255, 0, 0]) && now.isClose(210, 160, [0, 200, 0]) && now.isClose(170, 180, [0, 0, 255]),
                  "\(name): image upright \([now.color(170, 160), now.color(210, 160), now.color(170, 180)])")
            checkEqual(now.color(210, 180), was.color(210, 180), "\(name): transparent corner shows the page")

            // 搜得到，选区落在文字框里。
            for word in ["Pilot", "港口"] {
                let found = exported.findString(word, withOptions: []).first { $0.pages.first === new }
                let area = found.map { PDFPageGeometry(new).shownRect($0.bounds(for: new)) } ?? .null
                check(frame.insetBy(dx: -4, dy: -6).contains(area), "\(name): \(word) is found at \(area)")
            }
            check(new.string?.contains("Harbor") == true, "\(name): original text still there")
        }
    }

    group("pdf: photos follow their EXIF orientation") {
        var pdf = RawPDF()
        let page = pdf.reservePages(1)
        pdf.page(page[0], "/MediaBox [0 0 420 260]", content: "")
        let source = pdf.finish()
        let marks = (1...8).map { orientation in
            PDFMarkup(page: 0, frame: CGRect(x: 10 + CGFloat((orientation - 1) % 4) * 100, y: orientation > 4 ? 120 : 20, width: 80, height: 40),
                      content: .image(cornerImage(type: "public.jpeg", orientation: UInt32(orientation))))
        }
        let exported = try PDFSource.open(PDFExporter.export(source, markups: marks))
        guard let picture = exported.page(at: 0).flatMap(ShownPicture.init) else { return fail("cannot draw") }
        for (index, mark) in marks.enumerated() {
            guard case .image(let data) = mark.content else { continue }
            checkEqual(PDFMarkupImage(data)?.size, CGSize(width: 80, height: 40), "orientation \(index + 1): upright size")
            let left = mark.frame.minX + 20, right = mark.frame.minX + 60, top = mark.frame.minY + 10, bottom = mark.frame.minY + 30
            check(picture.isClose(left, top, [255, 0, 0]) && picture.isClose(right, top, [0, 200, 0])
                && picture.isClose(left, bottom, [0, 0, 255]) && picture.isClose(right, bottom, [255, 220, 0]), "orientation \(index + 1)")
        }
    }

    group("pdf: a photo's location does not travel with the exported PDF") {
        let plain = cornerImage(type: "public.jpeg", orientation: 6), photo = NSMutableData()
        let source = CGImageSourceCreateWithData(plain as CFData, nil)!, destination = CGImageDestinationCreateWithData(photo, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImageFromSource(destination, source, 0, [kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSLatitude: 1.5, kCGImagePropertyGPSLatitudeRef: "N", kCGImagePropertyGPSLongitude: 2.5, kCGImagePropertyGPSLongitudeRef: "E"
        ]] as CFDictionary)
        CGImageDestinationFinalize(destination)
        /// 数据里第一张 JPEG 的 (位置, 方向)。
        func details(_ data: Data) -> (gps: Bool, orientation: Int?)? {
            guard let start = data.range(of: Data([0xFF, 0xD8, 0xFF])),
                  let source = CGImageSourceCreateWithData(Data(data[start.lowerBound...]) as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
            return (properties[kCGImagePropertyGPSDictionary] != nil, properties[kCGImagePropertyOrientation] as? Int)
        }
        checkEqual(details(photo as Data)?.gps, true, "test setup: the photo has a location")
        var pdf = RawPDF()
        let page = pdf.reservePages(1)
        pdf.page(page[0], "/MediaBox [0 0 200 200]", content: "")
        let exported = try PDFExporter.export(pdf.finish(), markups: [
            PDFMarkup(page: 0, frame: CGRect(x: 20, y: 20, width: 80, height: 40), content: .image(photo as Data))
        ])
        checkEqual(details(exported)?.gps, false, "no location in the export")
        let picture = try PDFSource.open(exported).page(at: 0).flatMap(ShownPicture.init)
        check(picture?.isClose(40, 30, [255, 0, 0]) == true && picture?.isClose(80, 30, [0, 200, 0]) == true, "still upright")
    }

    group("pdf: links, form values and outline survive a full export") {
        let url = fixtureURL("Documents/HarborGuide.pdf")
        let source = try Data(contentsOf: url)
        let result = try PDFExporter.export(source, markups: (0..<4).map { textMarkup($0, "Checked 已核对") })
        checkEqual(try Data(contentsOf: url), source, "sample file bytes")
        let exported = try PDFSource.open(result)
        checkEqual(outline(exported), ["Cover>0", "Berth schedule>1", "Signal stations>2", " Fog signals>2", "Harbor chart>3"])
        checkEqual(links(exported), ["0:https://example.com/harbor", "0:>2", "2:>0"])
        // 第 3 页的原点不在 0：链接的框、目标点都要跟着内容走，还在页面上原来的地方。
        func places(_ document: PDFDocument) -> [CGRect] {
            guard let first = document.page(at: 0), let third = document.page(at: 2) else { return [] }
            let points = [document.outlineRoot?.child(at: 2)?.destination, first.annotations.first { $0.type == "Link" && $0.url == nil }?.destination]
                .compactMap { $0.map { CGRect(origin: $0.point, size: .zero) } }
            return (points + third.annotations.map(\.bounds)).map(PDFPageGeometry(third).shownRect)
        }
        checkEqual(places(exported), [CGRect(x: 0, y: 0, width: 0, height: 0), CGRect(x: 0, y: 0, width: 0, height: 0),
                                      CGRect(x: 30, y: 252, width: 140, height: 18)], "destinations and links stay put on a page with an offset origin")
        let annotations = exported.page(at: 0)?.annotations ?? []
        checkEqual(annotations.first { $0.type == "Widget" }?.widgetStringValue, "MV Lantern", "form value")
        checkEqual(annotations.first { $0.type == "Widget" }?.fieldName, "vessel", "form field name")
        check(annotations.contains { $0.type == "Text" && $0.contents == "Check the tide table before printing." }, "comment")
        checkEqual(exported.findString("已核对", withOptions: []).count, 4, "Chinese markup is searchable on every page")
        checkEqual((0..<4).map { exported.page(at: $0)?.rotation }, [0, 90, 0, 0])
        let original = try PDFSource.open(source)
        for index in 0..<4 {
            guard let old = original.page(at: index).flatMap(ShownPicture.init), let new = exported.page(at: index).flatMap(ShownPicture.init) else {
                fail("page \(index + 1)"); continue
            }
            let frame = textMarkup(index, "Checked 已核对").frame.insetBy(dx: -2, dy: -2)
            let different = old.differences(from: new, outside: frame)
            check(different <= 20, "page \(index + 1) looks the same outside the markup, \(different) pixels differ")
        }
    }

    group("pdf: markup over a form field stays visible, and the field stays a field") {
        for (rotation, box, origin) in [(0, "[0 0 300 300]", 0), (90, "[0 0 300 300]", 0), (270, "[40 40 340 340]", 40)] {
            var pdf = RawPDF()
            let pages = pdf.reservePages(1)
            func look(_ body: String) -> Int { pdf.stream(Data(body.utf8), "/Type /XObject /Subtype /Form /BBox [0 0 80 60]") }
            func place(_ x: Int, _ y: Int) -> String { "/Rect [\(x + origin) \(y + origin) \(x + origin + 80) \(y + origin + 60)]" }
            func text(_ name: String, _ x: Int, _ y: Int, value: String, body: String) -> Int {
                let look = look(body)
                return pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T (\(name)) /V (\(value)) /F 4 /DA (/F1 12 Tf 0 g) \(place(x, y)) /AP << /N \(look) 0 R >> >>")
            }
            let white = "1 g 0 0 80 60 re f", outlineOnly = "0 G 1 1 78 58 re s"
            let empty = text("empty", 20, 20, value: "", body: white), filled = text("filled", 20, 200, value: "MV Heron", body: white)
            let clear = text("clear", 200, 200, value: "", body: outlineOnly), untouched = text("untouched", 200, 20, value: "Kept", body: white)
            let on = look(white + " 0 g 20 20 20 20 re f"), off = look(white)
            let tick = pdf.add("<< /Type /Annot /Subtype /Widget /FT /Btn /T (aboard) /V /Yes /AS /Yes /F 4 \(place(110, 110)) /AP << /N << /Yes \(on) 0 R /Off \(off) 0 R >> >> >>")
            let all = [empty, filled, clear, untouched, tick]
            pdf.page(pages[0], "/MediaBox \(box) /Rotate \(rotation)", content: "0.8 g 0 0 400 400 re f", annotations: all)
            let source = pdf.finish(catalog: "/AcroForm << /Fields [\(all.map { "\($0) 0 R" }.joined(separator: " "))] /DR << \(pdf.fonts) >> /DA (/F1 12 Tf 0 g) >>")

            guard let page = try PDFSource.open(source).page(at: 0) else { fail("setup"); continue }
            let spots = Dictionary(uniqueKeysWithValues: page.annotations.map { ($0.fieldName ?? "", PDFPageGeometry(page).shownRect($0.bounds)) })
            let marks = ["empty", "filled", "clear", "aboard"].map { textMarkup(0, "Ink", x: spots[$0]!.minX + 30, y: spots[$0]!.minY + 34, width: 26, size: 14) }
            let exported = try PDFSource.open(PDFExporter.export(source, markups: marks))
            guard let new = exported.page(at: 0), let content = ShownPicture(new),
                  // 连注释一起画，和阅读器里看到的一样。
                  let seen = ShownPicture(size: PDFPageGeometry(new).size, draw: { new.draw(with: .cropBox, to: $0) }) else { fail("no page"); continue }
            for (name, mark) in zip(["empty", "filled", "clear", "aboard"], marks) {
                let below = content.count(in: mark.frame, where: isMagenta), above = seen.count(in: mark.frame, where: isMagenta)
                // 栏还在原处，它自己的勾和字画在标注上面，会压住几笔。
                check(below > 30 && above * 4 >= below * 3, "rotate \(rotation), \(name): \(above) of \(below) markup pixels show")
            }
            let fields = Dictionary(uniqueKeysWithValues: new.annotations.map { ($0.fieldName ?? "", $0) })
            checkEqual(fields.keys.sorted(), ["aboard", "clear", "empty", "filled", "untouched"], "rotate \(rotation): every field is still there")
            checkEqual(fields["filled"]?.widgetStringValue, "MV Heron", "rotate \(rotation): covered value")
            checkEqual(fields["untouched"]?.widgetStringValue, "Kept", "rotate \(rotation): other value")
            checkEqual(fields["aboard"]?.buttonWidgetState, .onState, "rotate \(rotation): still ticked")
            check(fields.values.allSatisfy { !$0.isReadOnly }, "rotate \(rotation): still fillable")
            for name in ["empty", "filled", "aboard", "untouched"] {
                guard let spot = spots[name] else { continue }
                check(seen.isClose(spot.maxX - 5, spot.minY + 5, [255, 255, 255]), "rotate \(rotation), \(name): white background kept")
            }
            // 真的还能填：填一个值、存、再打开。
            fields["empty"]?.widgetStringValue = "Typed later"
            let saved = exported.dataRepresentation().flatMap(PDFDocument.init(data:))
            checkEqual(saved?.page(at: 0)?.annotations.first { $0.fieldName == "empty" }?.widgetStringValue, "Typed later", "rotate \(rotation): fill it in later")
        }
    }

    group("pdf: unusual links and form fields still export, whole or in part") {
        var pdf = RawPDF()
        let pages = pdf.reservePages(3)
        let actions = [
            "/A << /S /URI /URI (www.example.com/no scheme) >>", "/A << /S /URI /URI (mailto:pilot@example.com?subject=Tide \\(high\\)) >>",
            "/A << /S /URI /URI (https://example.com/\\346\\270\\257?q=a%20b#c) >>", "/A << /S /URI /URI () >>", "/Dest (missing)", "/Dest /Gone", "",
            "/A << /S /GoToR /F (other.pdf) /D [0 /Fit] >>", "/A << /S /Launch /F (tool) >>", "/A << /S /Named /N /NextPage >>",
            "/A << /S /JavaScript /JS (app.beep\\(\\)) >>", "/Dest [\(pages[1]) 0 R /FitR 10 10 90 90]", "/Dest [\(pages[2]) 0 R /FitH null]", "/Dest [1 /Fit]"
        ]
        let linked = actions.enumerated().map { index, action in
            pdf.add("<< /Type /Annot /Subtype /Link /Rect [10.25 \(10 + index * 12).5 60.75 \(20 + index * 12).005] /Border [0 0 0] \(action) >>")
        }
        let fields = [
            "/FT /Ch /Ff 131072 /T (berth) /Opt [(North) (East)] /V (East)", "/FT /Ch /Ff 2097152 /T (days) /Opt [(Mon) (Tue) (Wed)] /V [(Mon) (Wed)]",
            "/FT /Tx /Ff 4096 /T (notes) /V (First line\\nSecond line)", "/FT /Tx /T (<FEFF6E2F53E3>) /V <FEFF5F1582EA>", "/FT /Tx /Ff 16777216 /MaxLen 6 /T (code) /V (A1B2)",
            "/FT /Btn /T (bare) /V /Yes /AS /Yes", "/FT /Btn /Ff 65536 /T (send) /MK << /CA (Send) >>", "/FT /Sig /T (sign)", "/FT /Tx /T (none)", "/FT /Tx /T (none) /V (twin)",
            "/FT /Tx /Ff 4096 /T (lines) /V (One\\rTwo\\r\\nThree  )", "/FT /Btn /Ff 49152 /T (tide) /V /High /AS /High"
        ].enumerated().map { index, field in
            pdf.add("<< /Type /Annot /Subtype /Widget /F 4 /DA (/F1 10 Tf 0 g) /Rect [120 \(10 + index * 24) 260 \(30 + index * 24)] \(field) >>")
        }
        pdf.page(pages[0], "/MediaBox [0 0 300 300.125]", content: "", annotations: linked + fields)
        pdf.page(pages[1], "/MediaBox [0 0 595.276 841.89]", content: "")
        pdf.page(pages[2], "/MediaBox [0.5 0.5 595.75 842.35]", content: "")
        let source = pdf.finish(catalog: "/AcroForm << /Fields [\(fields.map { "\($0) 0 R" }.joined(separator: " "))] /DR << \(pdf.fonts) >> /DA (/F1 0 Tf 0 g) >>")
        for (name, marks, kept) in [("marked", [textMarkup(0, "Over a field", x: 110, y: 40)], nil), ("other page marked", [textMarkup(1, "Aside")], nil),
                                    ("some pages", [textMarkup(0, "Over a field", x: 110, y: 40)], [0, 2])] as [(String, [PDFMarkup], [Int]?)] {
            do {
                let exported = try PDFSource.open(PDFExporter.export(source, markups: marks, pages: kept))
                let widgets = exported.page(at: 0)?.annotations.filter { $0.type == "Widget" } ?? []
                checkEqual(widgets.count, fields.count, "\(name): fields")
                checkEqual(widgets.first { $0.fieldName == "berth" }?.widgetStringValue, "East", "\(name): choice")
            } catch { fail("\(name): \(error)") }
        }
    }

    group("pdf: small and dense markup passes the export's own check") {
        var pdf = RawPDF()
        let pages = pdf.reservePages(1)
        pdf.page(pages[0], "/MediaBox [0 0 595 842]", content: "")
        let source = pdf.finish(), words = String(repeating: "Harbor pilot notes 港口引航记录，潮汐与泊位。", count: 24)
        for (size, color) in [(8, PDFMarkupColor.black), (9.5, PDFMarkupColor(red: 0.9, green: 0.8, blue: 0.1)), (120, .black)] as [(CGFloat, PDFMarkupColor)] {
            let text = PDFMarkupText(string: size > 100 ? "Aa港" : words, fontSize: size, color: color)
            for x in [30, 30.37, 31.5] as [CGFloat] {
                let mark = PDFMarkup(page: 0, frame: CGRect(x: x, y: 41.3, width: 480, height: 100), content: .text(text))
                check(try PDFSource.open(PDFExporter.export(source, markups: [mark])).pageCount == 1, "\(size) pt at \(x)")
            }
        }
    }

    group("pdf: exporting some pages never leaves a link or outline entry on the wrong page") {
        let source = try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf"))
        let marks = [textMarkup(1, "Moved"), textMarkup(3, "Chart")]
        func export(_ pages: [Int], _ markups: [PDFMarkup]) throws -> PDFDocument {
            try PDFSource.open(PDFExporter.export(source, markups: markups, pages: pages))
        }
        for markups in [[], marks] {
            let tail = try export([1, 2, 3], markups)
            checkEqual(tail.pageCount, 3)
            checkEqual((0..<3).map { tail.page(at: $0)?.rotation }, [90, 0, 0])
            checkEqual(outline(tail), ["Berth schedule>0", "Signal stations>1", " Fog signals>1", "Harbor chart>2"], "first page dropped")
            checkEqual(links(tail), [], "the link back to the dropped cover is gone")
            let ends = try export([3, 0], markups)
            checkEqual(outline(ends), ["Cover>0", "Harbor chart>1"], "middle pages dropped, order kept")
            checkEqual(links(ends), ["0:https://example.com/harbor"], "the web link stays")
            checkEqual(ends.page(at: 0)?.annotations.first { $0.type == "Widget" }?.widgetStringValue, "MV Lantern")
            checkEqual(outline(try export([1], markups)), ["Berth schedule>0"], "one page")
        }
        let onlyChart = try export([3], marks)
        check(onlyChart.findString("Chart", withOptions: []).count == 1 && onlyChart.findString("Moved", withOptions: []).isEmpty,
              "only this page's markup")
    }

    group("pdf: a chapter whose first page is dropped points at its first kept section") {
        var pdf = RawPDF()
        let pages = pdf.reservePages(3)
        for page in pages { pdf.page(page, "/MediaBox [0 0 200 200]", content: "") }
        let root = pdf.add(), items = (0..<4).map { _ in pdf.add() }
        pdf.set(root, "<< /Type /Outlines /First \(items[0]) 0 R /Last \(items[2]) 0 R /Count 3 >>")
        pdf.set(items[0], "<< /Title (Quay) /Parent \(root) 0 R /Next \(items[2]) 0 R /First \(items[1]) 0 R /Last \(items[1]) 0 R /Count 1 /Dest [\(pages[0]) 0 R /Fit] >>")
        pdf.set(items[1], "<< /Title (Cranes) /Parent \(items[0]) 0 R /Dest [\(pages[2]) 0 R /Fit] >>")
        pdf.set(items[2], "<< /Title (Part) /Parent \(root) 0 R /Prev \(items[0]) 0 R /First \(items[3]) 0 R /Last \(items[3]) 0 R /Count 1 >>")
        pdf.set(items[3], "<< /Title (Gone) /Parent \(items[2]) 0 R /Dest [\(pages[1]) 0 R /Fit] >>")
        let source = pdf.finish(catalog: "/Outlines \(root) 0 R")
        checkEqual(outline(try PDFSource.open(PDFExporter.export(source, markups: [], pages: [2]))), ["Quay>0", " Cranes>0"])
        checkEqual(try PDFSource.open(PDFExporter.export(source, markups: [], pages: [0])).outlineRoot?.numberOfChildren, 1, "empty headings go away")
    }

    group("pdf: a kept section is found anywhere below a dropped chapter") {
        // 第一章 → 第 1 页；它的第一个子项只是分组，下面才有留下来的；另有一个子项指向第 3 页。
        var pdf = RawPDF()
        let pages = pdf.reservePages(3)
        for page in pages { pdf.page(page, "/MediaBox [0 0 200 200]", content: "") }
        let root = pdf.add(), chapter = pdf.add(), section = pdf.add(), steps = pdf.add(), care = pdf.add(), web = pdf.add(), site = pdf.add()
        pdf.set(root, "<< /Type /Outlines /First \(chapter) 0 R /Last \(web) 0 R /Count 6 >>")
        pdf.set(chapter, "<< /Title (Chapter) /Parent \(root) 0 R /Next \(web) 0 R /First \(section) 0 R /Last \(care) 0 R /Count 3 /Dest [\(pages[0]) 0 R /Fit] >>")
        pdf.set(section, "<< /Title (Section) /Parent \(chapter) 0 R /Next \(care) 0 R /First \(steps) 0 R /Last \(steps) 0 R /Count 1 >>")
        pdf.set(steps, "<< /Title (Steps) /Parent \(section) 0 R /Dest [\(pages[1]) 0 R /XYZ 10 150 0] >>")
        pdf.set(care, "<< /Title (Care) /Parent \(chapter) 0 R /Prev \(section) 0 R /Dest [\(pages[2]) 0 R /Fit] >>")
        pdf.set(web, "<< /Title (Links) /Parent \(root) 0 R /Prev \(chapter) 0 R /First \(site) 0 R /Last \(site) 0 R /Count 1 /Dest [\(pages[0]) 0 R /Fit] >>")
        pdf.set(site, "<< /Title (Site) /Parent \(web) 0 R /A << /S /URI /URI (https://example.com) >> >>")
        let source = pdf.finish(catalog: "/Outlines \(root) 0 R")
        for marks in [[], [textMarkup(1, "Ink", x: 5, y: 5, width: 90)]] {
            func result(_ pages: [Int]) throws -> [String] { outline(try PDFSource.open(PDFExporter.export(source, markups: marks, pages: pages))) }
            checkEqual(try result([1, 2]), ["Chapter>0", " Section>-", "  Steps>0", " Care>1", "Links>-", " Site>-"], "two pages kept")
            checkEqual(try result([2]), ["Chapter>0", " Care>0", "Links>-", " Site>-"], "the empty group goes, its sibling stays")
            checkEqual(try result([0]), ["Chapter>0", "Links>0", " Site>-"], "only the chapter's own page")
        }
    }

    group("pdf: broken outlines and boxes neither crash nor stop an export") {
        func nested(_ levels: Int, looping: Bool) -> Data {
            var pdf = RawPDF()
            let pages = pdf.reservePages(2)
            for page in pages { pdf.page(page, "/MediaBox [0 0 200 200]", content: "") }
            let root = pdf.add(), items = (0..<levels).map { _ in pdf.add() }
            pdf.set(root, "<< /Type /Outlines /First \(items[0]) 0 R /Last \(items[0]) 0 R /Count 1 >>")
            for (index, item) in items.enumerated() {
                let child = index + 1 < levels ? items[index + 1] : looping ? items[0] : nil
                pdf.set(item, "<< /Title (Level \(index)) /Parent \(index == 0 ? root : items[index - 1]) 0 R /Dest [\(pages[1]) 0 R /Fit] "
                    + (child.map { "/First \($0) 0 R /Last \($0) 0 R /Count 1" } ?? "") + " >>")
            }
            return pdf.finish(catalog: "/Outlines \(root) 0 R")
        }
        for (name, source) in [("20,000 levels", nested(20_000, looping: false)), ("a loop", nested(3, looping: true))] {
            for pages in [[0, 1], [1]] {
                let exported = try PDFSource.open(PDFExporter.export(source, markups: [textMarkup(1, "Ink", x: 5, y: 5, width: 90)], pages: pages))
                checkEqual(exported.outlineRoot?.child(at: 0)?.label, "Level 0", "\(name), pages \(pages)")
            }
        }

        var pdf = RawPDF()
        let page = pdf.reservePages(1), huge = "1" + String(repeating: "0", count: 30)
        let look = pdf.stream(Data("1 g 0 0 10 10 re f".utf8), "/Type /XObject /Subtype /Form /BBox [0 0 10 10]")
        let boxes = ["-\(huge) -\(huge) \(huge) \(huge)", "0 0 \(huge) 50", "10 10 10 10", "50 90 10 20"].enumerated().map { index, box in
            pdf.add("<< /Type /Annot /Subtype /\(index % 2 == 0 ? "Widget /FT /Tx /T (f\(index)) /DA (/F1 9 Tf 0 g)" : "Stamp") /F 4 /Rect [\(box)] /AP << /N \(look) 0 R >> >>")
        }
        pdf.page(page[0], "/MediaBox [0 0 200 200]", content: "", annotations: boxes)
        let exported = try PDFSource.open(PDFExporter.export(pdf.finish(), markups: [textMarkup(0, "Ink", x: 5, y: 120, width: 90)]))
        checkEqual(exported.pageCount, 1, "boxes far beyond the page")
    }

    group("pdf: a cancelled export stops, whatever there is to do") {
        let source = try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf")), mark = textMarkup(0, "Ink")
        let jobs: [(String, @Sendable () throws -> Void)] = [
            ("nothing to change", { _ = try PDFExporter.export(source, markups: []) }), ("pages only", { _ = try PDFExporter.export(source, markups: [], pages: [1]) }),
            ("markup", { _ = try PDFExporter.export(source, markups: [mark]) }), ("losses", { _ = try PDFExporter.losses(exporting: source, markups: [mark]) })
        ]
        for (name, job) in jobs {
            let done = DispatchSemaphore(value: 0), stopped = Flag()
            Task.detached {
                withUnsafeCurrentTask { $0?.cancel() }
                do { try job() } catch { stopped.value = error is CancellationError }
                done.signal()
            }
            check(done.wait(timeout: .now() + 20) == .success && stopped.value, name)
        }
    }

    group("pdf: nothing to change hands back the original bytes; bad input says why") {
        let source = try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf"))
        checkEqual(try PDFExporter.export(source, markups: []), source, "no markup")
        checkEqual(try PDFExporter.export(source, markups: [textMarkup(0, "  \n")], pages: [0, 1, 2, 3]), source, "blank text draws nothing")
        // 原 PDF 被换成页数更少的一份：画不上去，但不能不说。
        checkEqual(try PDFExporter.export(source, markups: [textMarkup(99, "Nowhere")]), source, "markup on a page that is gone cannot be drawn")
        checkEqual(try PDFExporter.losses(exporting: source, markups: [textMarkup(99, "Nowhere")]), [.missingPages], "and the user is told")
        checkEqual(try PDFExporter.losses(exporting: source, markups: [textMarkup(0, "Here"), textMarkup(4, "Nowhere")], pages: [0]), [.missingPages])
        checkEqual(try PDFExporter.losses(exporting: source, markups: [textMarkup(0, "Here"), textMarkup(3, "Not chosen")], pages: [0]), [],
                   "pages the user left out are not missing")
        checkEqual(try PDFExporter.losses(exporting: source, markups: [textMarkup(99, " ")]), [], "blank text is not markup")
        checkThrows(PDFExportError.noPages) { try PDFExporter.export(source, markups: [], pages: []) }
        checkThrows(PDFExportError.noPages) { try PDFExporter.export(source, markups: [], pages: [9]) }
        checkThrows(PDFExportError.renderFailed(page: 2)) {
            try PDFExporter.export(source, markups: [PDFMarkup(page: 1, frame: CGRect(x: 0, y: 0, width: 9, height: 9), content: .image(Data("no".utf8)))])
        }
        checkThrows(PDFSourceError.unreadable) { try PDFExporter.export(Data("not a pdf".utf8), markups: []) }
        checkThrows(PDFSourceError.passwordProtected) { try PDFSource.open(lockedPDF(user: "tide", owner: "quay")) }
        // 只限制了权限、不要密码就能打开的，照样能加标注。
        let restricted = lockedPDF(user: nil, owner: "quay")
        let opened = try PDFSource.open(PDFExporter.export(restricted, markups: [textMarkup(0, "Allowed")]))
        checkEqual(opened.findString("Allowed", withOptions: []).count, 1, "owner-restricted PDF")
    }

    group("pdf: signatures and attachments are reported only when an export would lose them") {
        func form(_ fields: String) -> Data {
            var pdf = RawPDF()
            let page = pdf.reservePages(1)
            pdf.page(page[0], "/MediaBox [0 0 200 200]", content: "")
            return pdf.finish(catalog: "/AcroForm << /SigFlags 3 /Fields [\(fields)] >>")
        }
        let value = "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 0 0 0] /Contents <00> >>"
        let signed = form("<< /FT /Sig /T (Approval) /V \(value) >>")
        let mark = [textMarkup(0, "After signing", x: 5, y: 5, width: 150)]
        checkEqual(try PDFExporter.losses(exporting: signed, markups: mark), [.signature])
        checkEqual(try PDFExporter.losses(exporting: signed, markups: []), [], "an untouched copy keeps its signature")
        checkEqual(try PDFExporter.losses(exporting: form("<< /T (Group) /FT /Sig /Kids [<< /T (Inner) /V \(value) >>] >>"), markups: mark), [.signature],
                   "type inherited from the parent field")
        checkEqual(try PDFExporter.losses(exporting: form("<< /FT /Sig /T (Empty) >>"), markups: mark), [], "an unsigned field")
        checkEqual(try PDFExporter.losses(exporting: form("<< /FT /Tx /T (Name) /V (MV Lantern) >>"), markups: mark), [], "a text field")
        check(try PDFSource.open(PDFExporter.export(signed, markups: mark)).pageCount == 1, "a signed PDF still exports")

        var pdf = RawPDF()
        let page = pdf.reservePages(1), file = pdf.stream(Data("tide".utf8), "/Type /EmbeddedFile")
        pdf.page(page[0], "/MediaBox [0 0 200 200]", content: "")
        let attached = pdf.finish(catalog: "/Names << /EmbeddedFiles << /Names [(tide.txt) << /Type /Filespec /F (tide.txt) /EF << /F \(file) 0 R >> >>] >> >>")
        checkEqual(try PDFExporter.losses(exporting: attached, markups: mark), [.attachments])
        checkEqual(try PDFExporter.losses(exporting: attached, markups: []), [], "an untouched copy keeps its attachments")
        checkEqual(try PDFExporter.losses(exporting: attached, markups: [], pages: [0]), [], "picking every page changes nothing")
    }

    group("pdf: writing refuses to replace the original") {
        let folder = try makeTemporaryDirectory(), source = folder.appendingPathComponent("Guide.pdf")
        let bytes = Data("original".utf8), other = folder.appendingPathComponent("Copy.pdf")
        try bytes.write(to: source)
        let link = folder.appendingPathComponent("Link.pdf"), twin = folder.appendingPathComponent("Twin.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        try FileManager.default.linkItem(at: source, to: twin)
        for target in [source, link, twin, folder.appendingPathComponent("sub/../Guide.pdf"), folder.appendingPathComponent("guide.PDF")] {
            check(PDFExporter.isSource(target, source: source), "\(target.lastPathComponent) is the original")
            checkThrows(PDFExportError.wouldReplaceSource) { try PDFExporter.write(Data("new".utf8), to: target, source: source) }
        }
        check(!PDFExporter.isSource(other, source: source), "a new name is fine")
        checkEqual(try Data(contentsOf: source), bytes)
        try PDFExporter.write(Data("new".utf8), to: other, source: source)
        checkEqual(try Data(contentsOf: other), Data("new".utf8))
        checkThrows(PDFExportError.writeFailed) { try PDFExporter.write(bytes, to: folder.appendingPathComponent("missing/Out.pdf"), source: source) }
    }
}

@MainActor
func checkThrows<E: Error & Equatable, T>(_ expected: E, file: StaticString = #fileID, line: UInt = #line, _ body: () throws -> T) {
    do {
        _ = try body()
        fail("expected \(expected)", file: file, line: line)
    } catch {
        checkEqual(error as? E, expected, "threw \(error);", file: file, line: line)
    }
}

/// 「标题>页码」，每深一层多一个空格。没有目标的写成 >-。
private func outline(_ document: PDFDocument) -> [String] {
    func walk(_ item: PDFOutline, _ depth: Int) -> [String] {
        (0..<item.numberOfChildren).compactMap(item.child(at:)).flatMap { child in
            let page = child.destination?.page.map { String(document.index(for: $0)) } ?? "-"
            return [String(repeating: " ", count: depth) + (child.label ?? "") + ">" + page] + walk(child, depth + 1)
        }
    }
    return document.outlineRoot.map { walk($0, 0) } ?? []
}

/// 「所在页:网址」或「所在页:>目标页」。
private func links(_ document: PDFDocument) -> [String] {
    (0..<document.pageCount).flatMap { index in
        (document.page(at: index)?.annotations ?? []).filter { $0.type == "Link" }.map { link in
            if let url = link.url { return "\(index):\(url.absoluteString)" }
            let destination = link.destination ?? (link.action as? PDFActionGoTo)?.destination
            return "\(index):>" + (destination?.page.map { String(document.index(for: $0)) } ?? "-")
        }
    }
}

/// 只在后台写一次，等信号量以后才读。
private final class Flag: @unchecked Sendable { var value = false }

private func lockedPDF(user: String?, owner: String) -> Data {
    let output = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 300, height: 300)
    var options: [CFString: Any] = [kCGPDFContextOwnerPassword: owner, kCGPDFContextAllowsCopying: false, kCGPDFContextAllowsPrinting: false]
    options[kCGPDFContextUserPassword] = user
    let context = CGContext(consumer: CGDataConsumer(data: output)!, mediaBox: &box, options as CFDictionary)!
    context.beginPDFPage(nil)
    context.fill(CGRect(x: 200, y: 20, width: 40, height: 40))
    context.endPDFPage()
    context.closePDF()
    return output as Data
}
