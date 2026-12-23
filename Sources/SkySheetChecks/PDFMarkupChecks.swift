import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import SkyPDF

/// 标注画上去的样子：照片的方向和照片信息，被原来的注释、表单栏挡住的情况，小字。位置和旋转在 PDFExportChecks。
@MainActor
func pdfMarkupChecks() {
    group("pdf: photos follow their EXIF orientation") {
        var pdf = RawPDF()
        let page = pdf.reservePages(1)
        pdf.page(page[0], "/MediaBox [0 0 420 260]", content: "")
        let source = pdf.finish()
        let marks = (1...8).map { orientation -> PDFMarkup in
            let column = (orientation - 1) % 4, x = CGFloat(10 + column * 100), y: CGFloat = orientation > 4 ? 120 : 20
            return PDFMarkup(page: 0, frame: CGRect(x: x, y: y, width: 80, height: 40), content: .image(cornerImage(type: "public.jpeg", orientation: UInt32(orientation))))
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

    group("pdf: a damaged photo never falls back to the original with its location") {
        let photo = NSMutableData(), source = CGImageSourceCreateWithData(cornerImage(type: "public.jpeg", width: 400, height: 300) as CFData, nil)!
        let destination = CGImageDestinationCreateWithData(photo, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.5, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "HARBORPLACE"]
        ] as CFDictionary)
        CGImageDestinationFinalize(destination)
        let whole = photo as Data
        check(whole.range(of: Data("HARBORPLACE".utf8)) != nil, "test setup")
        var pdf = RawPDF()
        let page = pdf.reservePages(1)
        pdf.page(page[0], "/MediaBox [0 0 200 200]", content: "")
        let plain = pdf.finish()
        for (name, bytes) in [("whole", whole), ("cut short", whole.prefix(whole.count * 2 / 3)), ("trailing junk", whole + Data(repeating: 7, count: 500)),
                              ("last bytes missing", whole.dropLast(2))] {
            do {
                let result = try PDFExporter.export(plain, markups: [PDFMarkup(page: 0, frame: CGRect(x: 20, y: 20, width: 80, height: 60), content: .image(Data(bytes)))])
                check(result.range(of: Data("HARBORPLACE".utf8)) == nil, "\(name): photo details stay out of the export")
            } catch PDFExportError.renderFailed { /* 解不开就不导出，也对。 */ }
        }
    }

    group("pdf: notes, stamps and shapes never hide markup, and the user hears about it") {
        let white = "1 g 0 0 120 80 re f"
        // 名字、注释的写法、挡不挡得住标注。
        let kinds: [(String, String, Bool)] = [
            ("square", "/Subtype /Square /IC [1 1 1]", true), ("circle", "/Subtype /Circle /IC [1 1 1]", true), ("line", "/Subtype /Line /C [1 1 1] /BS << /W 60 >> /L [40 100 160 100]", true),
            ("ink", "/Subtype /Ink /C [1 1 1] /BS << /W 60 >> /InkList [[40 100 160 100]]", true), ("stamp", "/Subtype /Stamp AP", true),
            ("free text", "/Subtype /FreeText /DA (/F1 12 Tf 0 g) AP", true), ("watermark", "/Subtype /Watermark AP", true), ("highlight with its own look", "/Subtype /Highlight AP", true),
            ("outline only", "/Subtype /Square /C [0 0 0]", false), ("highlight", "/Subtype /Highlight /C [1 1 0] /QuadPoints [40 140 160 140 40 60 160 60]", false),
            ("note icon", "/Subtype /Text /Name /Note", false)
        ]
        for (name, entries, covers) in kinds {
            for rotation in name == "square" ? [0, 90] : [0] {
                var pdf = RawPDF()
                let pages = pdf.reservePages(2), look = pdf.stream(Data(white.utf8), "/Type /XObject /Subtype /Form /BBox [0 0 120 80]")
                let note = pdf.add("<< /Type /Annot /F 4 /Rect [40 60 160 140] /T (Harbor Office) /Contents (Reviewed) "
                    + entries.replacingOccurrences(of: "AP", with: "/AP << /N \(look) 0 R >>") + " >>")
                pdf.page(pages[0], "/MediaBox [0 0 200 200] /Rotate \(rotation)", content: "", annotations: [note])
                pdf.page(pages[1], "/MediaBox [0 0 200 200]", content: "")
                let source = pdf.finish(), mark = textMarkup(0, "Ink", x: 80, y: 88, width: 60)
                // 全部导出时原来的注释一个不动；只导出这一页、要由 PDFKit 重写时，挡着的才画进页面，并且告诉用户。
                for chosen in [nil, [0]] as [[Int]?] {
                    let case_ = "\(name), \(rotation), \(chosen == nil ? "whole" : "one page")", stays = chosen == nil || !covers
                    checkEqual(try PDFExporter.losses(exporting: source, markups: [mark], pages: chosen), stays ? [] : [.annotations], "\(case_): what the user is told")
                    guard let page = try PDFSource.open(PDFExporter.export(source, markups: [mark], pages: chosen)).page(at: 0), let shown = seen(page) else { fail(case_); continue }
                    check(shown.count(in: mark.frame, where: { $0 > 150 && $2 < 256 && $1 < 120 }) > 60, "\(case_): the markup shows")
                    check(page.string?.contains("Ink") == true, "\(case_): and is searchable")
                    checkEqual(page.annotations.contains { $0.contents == "Reviewed" && $0.type != "Popup" }, stays, "\(case_): the note with its comment")
                }
            }
        }
        // 旁边没压着的，一个都不动。
        var pdf = RawPDF()
        let pages = pdf.reservePages(1), look = pdf.stream(Data(white.utf8), "/Type /XObject /Subtype /Form /BBox [0 0 120 80]")
        let stamp = pdf.add("<< /Type /Annot /Subtype /Stamp /F 4 /Rect [40 60 160 140] /T (Harbor Office) /Contents (Approved) /AP << /N \(look) 0 R >> >>")
        pdf.page(pages[0], "/MediaBox [0 0 200 200]", content: "", annotations: [stamp])
        let source = pdf.finish(), aside = [textMarkup(0, "Ink", x: 5, y: 5, width: 60)]
        checkEqual(try PDFExporter.losses(exporting: source, markups: aside), [])
        let kept = try PDFSource.open(PDFExporter.export(source, markups: aside)).page(at: 0)?.annotations.first { $0.type == "Stamp" }
        checkEqual([kept?.userName, kept?.contents], ["Harbor Office", "Approved"], "a stamp out of the way keeps its author and comment")
    }

    group("pdf: raising markup above a stamp keeps the order the user put things in") {
        // 白图章只压着第一项。后面的项目和图章不沾边，但是压在第一项上面：第一项挪到最上层时，它们要跟着，先后不变。
        var pdf = RawPDF()
        let pages = pdf.reservePages(2), look = pdf.stream(Data("1 g 0 0 80 80 re f".utf8), "/Type /XObject /Subtype /Form /BBox [0 0 80 80]")
        let stamp = pdf.add("<< /Type /Annot /Subtype /Stamp /F 4 /Rect [40 240 120 320] /AP << /N \(look) 0 R >> >>")
        pdf.page(pages[0], "/MediaBox [0 0 400 400]", content: "", annotations: [stamp])
        pdf.page(pages[1], "/MediaBox [0 0 400 400]", content: "")
        let source = pdf.finish(), photo = PDFMarkup(page: 0, frame: CGRect(x: 60, y: 80, width: 300, height: 100), content: .image(cornerImage(type: "public.png")))
        let caption = textMarkup(0, "Ink", x: 260, y: 100, width: 60, size: 30), aside = textMarkup(0, "Ink", x: 260, y: 300, width: 60, size: 30)
        for pages in [nil, [0]] as [[Int]?] {
            let name = pages == nil ? "whole" : "one page"
            for (marks, readable) in [([photo, caption, aside], true), ([caption, photo, aside], false)] {
                checkEqual(try PDFExporter.losses(exporting: source, markups: marks, pages: pages), pages == nil ? [] : [.annotations], "\(name): what the user is told")
                let result = try PDFExporter.export(source, markups: marks, pages: pages)
                guard let page = try PDFSource.open(result).page(at: 0), let shown = seen(page) else { fail(name); continue }
                checkEqual(result.starts(with: source), pages == nil, "\(name): route")
                check(shown.isClose(80, 90, [255, 0, 0]) && shown.isClose(80, 160, [0, 0, 255]), "\(name): the photo is above the stamp")
                let ink = shown.count(in: caption.frame, where: isMagenta)
                check(readable ? ink > 100 : ink == 0, "\(name), the caption \(readable ? "above" : "below") the photo: \(ink) pixels show")
                check(shown.count(in: aside.frame, where: isMagenta) > 100, "\(name): the one beside it")
                // 不相干的留在页面内容里，不要整页都变成注释。
                if pages == nil { checkEqual(page.annotations.count, readable ? 3 : 2, "only what has to be raised is") }
            }
        }
    }

    group("pdf: many small notes that hide markup together are noticed") {
        // 十二条白条，每条只盖住图片的百分之八，合起来全盖住。一次用方框，一次用表单栏。
        let look = "1 g 0 0 10 100 re f"
        for (name, entries) in [("squares", "/Subtype /Square /IC [1 1 1]"), ("fields", "/Subtype /Widget /FT /Tx /DA (/F1 9 Tf 0 g) /T (fINDEX) AP")] {
            var pdf = RawPDF()
            let pages = pdf.reservePages(2), form = pdf.stream(Data(look.utf8), "/Type /XObject /Subtype /Form /BBox [0 0 10 100]")
            let strips = (0..<12).map { index in
                pdf.add("<< /Type /Annot /F 4 /Rect [\(40 + index * 10) 40 \(50 + index * 10) 140] "
                    + entries.replacingOccurrences(of: "INDEX", with: "\(index)").replacingOccurrences(of: "AP", with: "/AP << /N \(form) 0 R >>") + " >>")
            }
            pdf.page(pages[0], "/MediaBox [0 0 200 200]", content: "", annotations: strips)
            pdf.page(pages[1], "/MediaBox [0 0 200 200]", content: "")
            let fields = name == "fields" ? strips.map { "\($0) 0 R" }.joined(separator: " ") : ""
            let source = pdf.finish(catalog: "/AcroForm << /Fields [\(fields)] /DR << \(pdf.fonts) >> >>")
            let photo = PDFMarkup(page: 0, frame: CGRect(x: 40, y: 60, width: 120, height: 100), content: .image(cornerImage(type: "public.png")))
            for pages in [nil, [0]] as [[Int]?] {
                let case_ = "\(name), \(pages == nil ? "whole" : "one page")"
                checkEqual(try PDFExporter.losses(exporting: source, markups: [photo], pages: pages), name == "squares" && pages != nil ? [.annotations] : [], "\(case_): what the user is told")
                guard let page = try PDFSource.open(PDFExporter.export(source, markups: [photo], pages: pages)).page(at: 0), let shown = seen(page) else { fail(case_); continue }
                check(shown.isClose(55, 75, [255, 0, 0]) && shown.isClose(145, 75, [0, 200, 0]) && shown.isClose(55, 145, [0, 0, 255]), "\(case_): the photo shows")
                if name == "fields" { checkEqual(page.annotations.count { $0.type == "Widget" }, 12, "\(case_): the fields are still there") }
            }
        }
    }

    group("pdf: a small mark a note covers is noticed next to a large one it barely touches") {
        var pdf = RawPDF()
        let pages = pdf.reservePages(2), note = pdf.add("<< /Type /Annot /F 4 /Subtype /Square /IC [1 1 1] /Rect [180 180 220 220] >>")
        pdf.page(pages[0], "/MediaBox [0 0 400 400]", content: "", annotations: [note])
        pdf.page(pages[1], "/MediaBox [0 0 400 400]", content: "")
        let source = pdf.finish(), photo = PDFMarkup(page: 0, frame: CGRect(x: 5, y: 215, width: 390, height: 180), content: .image(cornerImage(type: "public.png")))
        let small = textMarkup(0, "Ink", x: 184, y: 186, width: 34, size: 16)
        for pages in [nil, [0]] as [[Int]?] {
            guard let page = try PDFSource.open(PDFExporter.export(source, markups: [photo, small], pages: pages)).page(at: 0), let shown = seen(page) else { fail("no page"); continue }
            let ink = shown.count(in: small.frame, where: isMagenta)
            check(ink > 40, "\(pages == nil ? "whole" : "one page"): \(ink) pixels of the small mark show")
        }
    }

    group("pdf: markup over a form field stays visible, and the field stays a field") {
        for (rotation, box, origin, chosen) in [(0, "[0 0 300 300]", 0, nil), (90, "[0 0 300 300]", 0, nil), (270, "[40 40 340 340]", 40, nil),
                                                (0, "[0 0 300 300]", 0, [0]), (270, "[40 40 340 340]", 40, [0])] as [(Int, String, Int, [Int]?)] {
            var pdf = RawPDF()
            let pages = pdf.reservePages(2)
            pdf.page(pages[1], "/MediaBox [0 0 300 300]", content: "")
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
            checkEqual(try PDFExporter.losses(exporting: source, markups: marks, pages: chosen), [], "rotate \(rotation): nothing is lost")
            let result = try PDFExporter.export(source, markups: marks, pages: chosen), exported = try PDFSource.open(result)
            checkEqual(result.starts(with: source), chosen == nil, "rotate \(rotation): route")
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
}
