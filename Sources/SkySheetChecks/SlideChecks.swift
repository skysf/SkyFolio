import Foundation
import SkyDocs
@testable import SkyOPC
@testable import SkySlides
import SkyZip

/// 改 PPT：没碰的地方一个字节不变，碰过的读回来和改出来的一样。
@MainActor
func slideChecks() {
    group("slides: a new presentation") {
        let blank = try BlankPresentation.data()
        let file = try SlideFile(blank)
        checkEqual(file.lock, nil)
        checkEqual(file.slides.count, 1)
        check(file.isBlank, "nothing written yet")
        checkEqual(file.size.width, 960)
        checkEqual(try file.encoded(), blank, "unchanged is the same file")
        checkEqual(file.layouts.map(\.type), ["title", "obj", "secHead", "twoObj", "titleOnly", "blank"])
        checkEqual(try file.model().blocks.map(\.text), ["Slide 1", "", ""], "empty places to write are listed")
        check(try file.model().blocks[1].shape?.hasSuffix("title “Title 1”, empty") == true, "and named")

        var deck = SlideDoc(try SlideFile(BlankPresentation.data(markdown: """
            # Plan
            Ready for **review**

            ## Goals
            - one
              - deeper
            - two

            Plain line with a [link](https://example.com)

            ## Costs
            | Item | Cost |
            |---|---|
            | Desk | 100 |

            ## Steps
            1. first
            2. second
            """)))
        checkEqual(deck.outline, ["# Slide 1: Plan", "Plan", "Ready for review", "# Slide 2: Goals", "Goals", "• one", "  • deeper", "• two", "Plain line with a link",
                                  "# Slide 3: Costs", "Costs", "Item | Cost\nDesk | 100", "# Slide 4: Steps", "Steps", "1. first", "2. second"])
        let model = try deck.file.model()
        checkEqual(model.blocks[2].markdown, "Ready for **review**")
        checkEqual(model.blocks[8].markdown, "Plain line with a [link](<https://example.com>)")
        checkEqual(model.blocks.first { $0.table != nil }?.table?.headerRows, 1)
        checkEqual(deck.file.slides.map { deck.layoutType($0) }, ["title", "obj", "titleOnly", "obj"], "the layout suits what is on it")
        try deck.verify("markdown")
        for odd in ["", "just text", "- a\n- b", "| a |\n|---|\n| b |", "\\newpage", "### small\n\ntext"] {
            check(try SlideFile(BlankPresentation.data(markdown: odd)).slides.count >= 1, "opens: \(odd)")
        }
    }

    group("slides: typing") {
        let plain = "<a:pPr marL=\"0\" indent=\"0\"><a:buNone/></a:pPr>"
        var deck = try SlideDoc.body("<a:p>\(plain)<a:r><a:rPr lang=\"en-US\" b=\"1\"/><a:t>Bold</a:t></a:r><a:r><a:rPr lang=\"en-US\"/><a:t> plain</a:t></a:r><a:br/><a:fld id=\"{0}\" type=\"slidenum\"><a:t>7</a:t></a:fld></a:p><a:p><a:pPr lvl=\"1\" marL=\"0\" indent=\"0\"><a:buNone/></a:pPr><a:r><a:t>second</a:t></a:r></a:p><a:p><a:endParaRPr sz=\"3200\" i=\"1\"/></a:p>")
        checkEqual(deck.texts, ["Bold plain\n\u{FFFC}", "second", ""])
        deck.type("er", 0, 4)
        check(deck.xml(0).contains("b=\"1\"/><a:t>Bolder</a:t>"), "continues the bold run: \(deck.xml(0))")
        deck.type("X", 0, 0)
        checkEqual(deck.texts[0], "XBolder plain\n\u{FFFC}")
        deck.type("你\u{1F600}好\u{0}\u{FFFE}", 0, 7, 13)
        checkEqual(deck.texts[0], "XBolder你\u{1F600}好\n\u{FFFC}")
        deck.delete(0, 8, 0, 9)
        checkEqual(deck.texts[0], "XBolder你\u{1F600}好\n\u{FFFC}".replacingOccurrences(of: "\u{1F600}", with: ""), "an emoji goes as a whole")
        check(deck.xml(0).contains("type=\"slidenum\""), "the page number is kept")
        deck.type("a\nb", 2, 0)
        check(deck.xml(2).contains("<a:r><a:rPr sz=\"3200\" i=\"1\"/><a:t>a</a:t></a:r><a:br><a:rPr sz=\"3200\" i=\"1\"/></a:br>"), "an empty paragraph types in its own format: \(deck.xml(2))")
        deck.enter(1, 3)
        checkEqual(deck.texts, ["XBolder你好\n\u{FFFC}", "sec", "ond", "a\nb"])
        check(deck.xml(2).contains("lvl=\"1\""), "the new paragraph stays on the same level")
        let id = deck.ids[1]
        deck.enter(1, 0)
        checkEqual(deck.ids[2], id, "the text keeps its identity when a line is added above")
        checkEqual(deck.backspace(2), RichPoint(paragraph: id, offset: 0), "an empty line above goes")
        checkEqual(deck.backspace(2).offset, 3, "and then the paragraphs join")
        checkEqual(deck.texts, ["XBolder你好\n\u{FFFC}", "second", "a\nb"])
        deck.delete(0, 3, 2, 1)
        checkEqual(deck.texts, ["XBo\nb"], "deleting across paragraphs")
        check(!deck.xml(0).contains("slidenum"), "what was in between is gone")
        deck.delete(0, 0, 0, 5)
        checkEqual(deck.texts, [""])
        deck.type("again", 0, 0)
        check(deck.xml(0).contains("b=\"1\""), "a cleared line keeps its format: \(deck.xml(0))")
        try deck.verify("typing")
    }

    group("slides: formats, lists and links") {
        var deck = try SlideDoc.body("<a:p><a:r><a:t>one two</a:t></a:r></a:p><a:p><a:r><a:t>next</a:t></a:r></a:p>")
        deck.format(0, 0, 0, 3, .bold(true))
        deck.format(0, 0, 0, 3, .color("c00000"))
        deck.format(0, 0, 0, 3, .size(32))
        deck.format(0, 0, 0, 3, .font("Arial"))
        deck.format(0, 0, 0, 3, .highlight("yellow"))
        check(deck.xml(0).contains("<a:rPr b=\"1\" sz=\"3200\"><a:solidFill><a:srgbClr val=\"C00000\"/></a:solidFill><a:highlight><a:srgbClr val=\"FFFF00\"/></a:highlight><a:latin typeface=\"Arial\"/><a:ea typeface=\"Arial\"/><a:cs typeface=\"Arial\"/></a:rPr><a:t>one</a:t>"), "in the order the format wants: \(deck.xml(0))")
        try deck.verify("formats")
        deck.format(0, 0, 0, 3, .plain)
        checkEqual(deck.xml(0), "<a:p><a:r><a:t>one two</a:t></a:r></a:p>", "cleared, and in one piece again")
        try deck.file.setLink("https://example.com/?a=1&b=2", in: deck.selection(0, 4, 0, 7))
        checkEqual(try deck.file.model().blocks.first { $0.text == "• one two" }?.markdown, "• one [two](<https://example.com/?a=1&b=2>)")
        deck.type("!", 0, 7)
        check(!deck.xml(0).contains("two!"), "typing after a link is not part of it: \(deck.xml(0))")
        checkEqual(deck.file.format(at: deck.selection(0, 5, 0, 5), pending: [])?.link, "https://example.com/?a=1&b=2")
        check((try? deck.file.setLink("javascript:alert(1)", in: deck.selection(0, 0, 0, 3))) == nil, "only web and mail links")
        checkEqual(deck.file.format(at: deck.selection(0, 0, 0, 0), pending: [])?.list, .bullet, "the bullet comes from the master")
        try deck.file.setList(nil, in: deck.selection(0, 0, 0, 0))
        check(deck.xml(0).contains("<a:pPr marL=\"0\" indent=\"0\"><a:buNone/></a:pPr>"), "\(deck.xml(0))")
        try deck.file.setList(.numbered, in: deck.selection(0, 0, 1, 0))
        checkEqual(deck.outline.suffix(2), ["1. one two!", "2. next"])
        try deck.file.indent(deck.selection(1, 0, 1, 0), by: 1)
        checkEqual(deck.outline.suffix(1), ["  1. next"], "another level counts on its own")
        try deck.file.setList(.bullet, in: deck.selection(0, 0, 0, 0))
        checkEqual(deck.xml(0).contains("buNone") || deck.xml(0).contains("buAutoNum"), false, "back to what the master says")
        try deck.file.align(deck.selection(0, 0, 0, 0), "center")
        checkEqual(deck.file.format(at: deck.selection(0, 0, 0, 0), pending: [.italic(true)]).map { "\($0.align) \($0.italic)" }, "center true")
        try deck.file.align(deck.selection(0, 0, 0, 0), "left")
        check(!deck.xml(0).contains("algn"), "nothing left when it is the default")
        checkEqual(deck.backspace(0), RichPoint(paragraph: deck.ids[0], offset: 0))
        check(deck.xml(0).contains("buNone"), "backspace first takes the bullet away")
        try deck.verify("lists")
        let new = try deck.file.insert([.paragraph(.heading(2), [RichRun("Head")]), .paragraph(.bullet(1), [RichRun("x "), RichRun("y", bold: true)]), .table([[[RichRun("c")], [RichRun("d")]]], hasHeader: false)], in: deck.selection(0, 3, 0, 3))
        checkEqual(deck.texts, ["one", "Head", "x y", "c\td", " two!", "next"])
        checkEqual(new.offset, 3)
        checkEqual(try deck.file.insert(lines: "1\r\n2", in: deck.selection(5, 0, 5, 4)).offset, 1)
        checkEqual(deck.texts.suffix(2), ["1", "2"])
        try deck.verify("paste")
    }

    group("slides: tables") {
        func cell(_ text: String, _ attributes: String = "") -> String { "<a:tc\(attributes)><a:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr b=\"1\"/><a:t>\(text)</a:t></a:r></a:p></a:txBody><a:tcPr/></a:tc>" }
        let table = "<a:tbl><a:tblPr firstRow=\"1\"/><a:tblGrid><a:gridCol w=\"1000000\"/><a:gridCol w=\"1000000\"/><a:gridCol w=\"1000000\"/></a:tblGrid>"
            + "<a:tr h=\"370840\">\(cell("wide", " gridSpan=\"2\""))\(cell("", " hMerge=\"1\""))\(cell("tall", " rowSpan=\"2\""))</a:tr><a:tr h=\"370840\">\(cell("a"))\(cell("b"))\(cell("", " vMerge=\"1\""))</a:tr></a:tbl>"
        func fresh() throws -> SlideDoc { try SlideDoc.table(table) }
        func rows(_ deck: SlideDoc) throws -> [[String]] { try deck.file.model().blocks.first { $0.table != nil }?.table?.rows ?? [] }
        func merged(_ deck: SlideDoc) throws -> [String] { try deck.file.model().blocks.first { $0.table != nil }?.table?.merged.map { "\($0.row),\($0.column) \($0.rows)x\($0.columns)" }.sorted() ?? [] }
        var deck = try fresh()
        checkEqual(try rows(deck), [["wide", "", "tall"], ["a", "b", ""]])
        try deck.file.changeTable(at: deck.ids[0], .addRow(above: false))
        checkEqual(try rows(deck), [["wide", "", "tall"], ["", "", ""], ["a", "b", ""]])
        checkEqual(try merged(deck), ["0,0 1x2", "0,2 3x1"], "a row inside a tall cell joins it")
        try deck.verify("table row")
        // 列上带着扩展标记的，加减列以后还在。
        deck = try SlideDoc.table(table.replacingOccurrences(of: "<a:gridCol w=\"1000000\"/><a:gridCol w=\"1000000\"/>", with: "<a:gridCol w=\"1000000\"><a:extLst><a:ext uri=\"{9D8B030D-6E8A-4147-A177-3AD203B41FA5}\"><a16:colId xmlns:a16=\"http://schemas.microsoft.com/office/drawing/2014/main\" val=\"77\"/></a:ext></a:extLst></a:gridCol><a:gridCol w=\"1000000\"/>"))
        try deck.file.changeTable(at: deck.id(of: "b"), .addColumn(before: false))
        check(deck.file.draft.root(deck.file.slides[0].part)!.xml.contains("val=\"77\""), "a column keeps its own marks")
        try deck.verify("table marks")
        deck = try fresh()
        let caret = try deck.file.changeTable(at: deck.id(of: "a"), .addColumn(before: false))
        checkEqual(try rows(deck), [["wide", "", "", "tall"], ["a", "", "b", ""]])
        checkEqual(try merged(deck), ["0,0 1x3", "0,3 2x1"])
        deck.type("new", id: caret!.paragraph)
        check(deck.file.place(of: caret!.paragraph)!.element.xml.contains("b=\"1\"/><a:t>new"), "typed like the column it came from")
        try deck.verify("table column")
        deck = try fresh()
        try deck.file.changeTable(at: deck.id(of: "wide"), .deleteRow)
        checkEqual(try rows(deck), [["a", "b", "tall"]], "the tall cell keeps its text")
        try deck.verify("table delete row")
        deck = try fresh()
        try deck.file.changeTable(at: deck.id(of: "a"), .deleteColumn)
        checkEqual(try rows(deck), [["wide", "tall"], ["b", ""]])
        try deck.verify("table delete column")
        try deck.file.changeTable(at: deck.id(of: "wide"), .deleteColumn)
        try deck.file.changeTable(at: deck.id(of: "tall"), .deleteColumn)
        checkEqual(try deck.file.model().blocks.filter { $0.table != nil }.count, 0, "the last column takes the table with it")
        try deck.verify("table gone")
        deck = try fresh()
        let shape = deck.file.place(of: deck.id(of: "a"))!.shape!.id
        _ = try deck.file.setCell(deck.file.cellParagraphs(in: shape, row: 1, column: 1)!, to: "**x**\ny")
        checkEqual(try rows(deck)[1], ["a", "x\ny", ""])
        check(deck.file.cellParagraphs(in: shape, row: 0, column: 1) == nil, "a covered cell has nothing of its own")
        try deck.file.insertRow(beside: deck.file.rowElement(in: shape, row: 1)!, above: false, cells: ["1", "2", "3"])
        try deck.file.deleteRow(deck.file.rowElement(in: shape, row: 0)!)
        checkEqual(try rows(deck), [["a", "x\ny", "tall"], ["1", "2", "3"]])
        checkEqual(deck.file.cells(around: deck.id(of: "1")).map { "\($0.first.count) \($0.index)" }, "6 3")
        // 按行号插：就在那一行后面，合并的格子跟着变高；字没地方放就不做。
        deck = try fresh()
        let merged3 = deck.file.place(of: deck.id(of: "a"))!.shape!.id
        var refused = deck.file
        do { _ = try refused.insertRow(beside: refused.rowElement(in: merged3, row: 0)!, above: false, cells: ["1", "2", "3"]); fail("text for a covered cell was dropped") } catch { checkEqual(error as? EditError, .mergedCell(2)) }
        try deck.file.insertRow(beside: deck.file.rowElement(in: merged3, row: 0)!, above: false, cells: ["1", "2"])
        checkEqual(try rows(deck), [["wide", "", "tall"], ["1", "2", ""], ["a", "b", ""]])
        checkEqual(try merged(deck), ["0,0 1x2", "0,2 3x1"])
        try deck.verify("table by number")
    }

    group("slides: shapes") {
        var deck = SlideDoc(try SlideFile(BlankPresentation.data(markdown: "# Cover\n\n## Page\n- body")))
        let slide = deck.file.slides[1].id
        let body = deck.file.place(of: deck.id(of: "body"))!.shape!.id
        checkEqual(deck.file.frame(of: body).map { [$0.x, $0.y, $0.width, $0.height].map { ($0 * 10).rounded() / 10 } }, [66, 143.8, 828, 342.6], "the place comes from the master")
        try deck.file.setFrame(body, SlideFrame(x: 100, y: 200, width: 300, height: 100))
        checkEqual(deck.file.frame(of: body), SlideFrame(x: 100, y: 200, width: 300, height: 100))
        check(deck.file.place(of: body)!.element.xml.contains("<p:spPr><a:xfrm><a:off x=\"1270000\" y=\"2540000\"/><a:ext cx=\"3810000\" cy=\"1270000\"/></a:xfrm></p:spPr>"), "written as its own place")
        let paragraph = try deck.file.addTextBox(to: slide, blocks: [.paragraph(.body, [RichRun("Boxed")]), .paragraph(.numbered(0), [RichRun("n")])])
        checkEqual(deck.file.slide(containing: paragraph)?.id, slide)
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
        let picture = try deck.file.addPicture(png, description: "A \"dot\" & more", to: slide)
        check((try? deck.file.addPicture(Data("no".utf8), description: "", to: slide)) == nil, "other data is refused")
        let table = try deck.file.addTable([[[RichRun("h")], [RichRun("i")]], [[RichRun("j")]]], to: slide)
        checkEqual(try deck.file.model().blocks.suffix(5).map(\.text), ["• body", "Boxed", "1. n", "[Picture: A \"dot\" & more]", "h | i\nj | "])
        try deck.verify("shapes")
        let before = deck.file.frame(of: table)!
        try deck.file.setFrame(table, SlideFrame(x: 0, y: 0, width: before.width * 2, height: before.height * 2))
        check(deck.file.place(of: table)!.element.xml.contains("<a:tr h=\"741680\">"), "a table grows with its rows")
        let copy = try deck.file.duplicateShape(picture)
        checkEqual(deck.file.frame(of: copy)!.x, deck.file.frame(of: picture)!.x + 14)
        try deck.file.arrange(copy, toFront: false)
        checkEqual(deck.shapes(1).first, copy, "sent to the back")
        try deck.file.arrange(copy, toFront: true)
        checkEqual(deck.shapes(1).last, copy)
        let numbers = deck.file.place(of: table)!.parent.family.compactMap { $0.local == "cNvPr" ? $0["id"] : nil }
        checkEqual(Set(numbers).count, numbers.count, "every shape has its own number")
        try deck.verify("shapes moved")
        for id in [copy, picture] { try deck.file.deleteShape(id) }
        let data = try deck.verify("shapes deleted")
        check(try ZipArchive(data: data).entries.allSatisfy { !$0.name.contains("media") }, "a deleted picture is not left in the file")
    }

    group("slides: animations and connectors of a deleted shape") {
        let shapes = (2...4).map { "<p:sp><p:nvSpPr><p:cNvPr id=\"\($0)\" name=\"S\($0)\"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"\($0)00000\" y=\"0\"/><a:ext cx=\"90000\" cy=\"90000\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></p:spPr></p:sp>" }.joined()
            + "<p:cxnSp><p:nvCxnSpPr><p:cNvPr id=\"9\" name=\"Line\"/><p:cNvCxnSpPr><a:stCxn id=\"2\" idx=\"3\"/><a:endCxn id=\"3\" idx=\"1\"/></p:cNvCxnSpPr><p:nvPr/></p:nvCxnSpPr><p:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"9\" cy=\"9\"/></a:xfrm><a:prstGeom prst=\"line\"><a:avLst/></a:prstGeom></p:spPr></p:cxnSp>"
        func effect(_ id: Int, _ shape: Int) -> String {
            "<p:par><p:cTn id=\"\(id)\" fill=\"hold\"><p:stCondLst><p:cond delay=\"indefinite\"/></p:stCondLst><p:childTnLst><p:par><p:cTn id=\"\(id + 1)\" fill=\"hold\"><p:stCondLst><p:cond delay=\"0\"/></p:stCondLst><p:childTnLst>"
                + "<p:par><p:cTn id=\"\(id + 2)\" presetID=\"1\" presetClass=\"entr\" presetSubtype=\"0\" fill=\"hold\" grpId=\"0\" nodeType=\"clickEffect\"><p:stCondLst><p:cond delay=\"0\"/></p:stCondLst><p:childTnLst><p:set><p:cBhvr><p:cTn id=\"\(id + 3)\" dur=\"1\" fill=\"hold\"><p:stCondLst><p:cond delay=\"0\"/></p:stCondLst></p:cTn>"
                + "<p:tgtEl><p:spTgt spid=\"\(shape)\"/></p:tgtEl><p:attrNameLst><p:attrName>style.visibility</p:attrName></p:attrNameLst></p:cBhvr><p:to><p:strVal val=\"visible\"/></p:to></p:set></p:childTnLst></p:cTn></p:par></p:childTnLst></p:cTn></p:par></p:childTnLst></p:cTn></p:par>"
        }
        let timing = "<p:timing><p:tnLst><p:par><p:cTn id=\"1\" dur=\"indefinite\" restart=\"never\" nodeType=\"tmRoot\"><p:childTnLst><p:seq concurrent=\"1\" nextAc=\"seek\"><p:cTn id=\"2\" dur=\"indefinite\" nodeType=\"mainSeq\"><p:childTnLst>\(effect(3, 2))\(effect(7, 3))</p:childTnLst></p:cTn>"
            + "<p:prevCondLst><p:cond evt=\"onPrev\" delay=\"0\"><p:tgtEl><p:sldTgt/></p:tgtEl></p:cond></p:prevCondLst><p:nextCondLst><p:cond evt=\"onNext\" delay=\"0\"><p:tgtEl><p:sldTgt/></p:tgtEl></p:cond></p:nextCondLst></p:seq></p:childTnLst></p:cTn></p:par></p:tnLst>"
            + "<p:bldLst><p:bldP spid=\"2\" grpId=\"0\" animBg=\"1\"/><p:bldP spid=\"3\" grpId=\"0\" animBg=\"1\"/></p:bldLst></p:timing>"
        var deck = try SlideDoc.shapes(shapes, after: timing)
        func root() -> String { deck.file.draft.root(deck.file.slides[0].part)!.xml }
        try deck.file.deleteShape(deck.shapes(0)[0])
        check(!root().contains("spid=\"2\"") && root().contains("spid=\"3\"") && root().contains("bldP spid=\"3\""), "only its own animation goes: \(root())")
        check(!root().contains("<a:stCxn id=\"2\"") && root().contains("<a:endCxn id=\"3\""), "and its end of the connector")
        try deck.verify("animation kept")
        try deck.file.deleteShape(deck.shapes(0)[0])
        check(!root().contains("timing"), "nothing left to animate: \(root())")
        try deck.verify("animation gone")
    }

    group("slides: conditions in animations") {
        func shape(_ id: Int) -> String { "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"S\(id)\"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"90000\" cy=\"90000\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></p:spPr></p:sp>" }
        func step(_ id: Int, _ target: Int, start: String, end: String = "") -> String {
            "<p:par><p:cTn id=\"\(id)\" fill=\"hold\"><p:stCondLst>\(start)</p:stCondLst>\(end)<p:childTnLst><p:set><p:cBhvr><p:cTn id=\"\(id + 1)\" dur=\"1\"/><p:tgtEl><p:spTgt spid=\"\(target)\"/></p:tgtEl><p:attrNameLst><p:attrName>style.visibility</p:attrName></p:attrNameLst></p:cBhvr><p:to><p:strVal val=\"visible\"/></p:to></p:set></p:childTnLst></p:cTn></p:par>"
        }
        // 2 号的动画靠点 3 号结束；4 号的跟在 3 号那一步后面开始；5 号的靠点 3 号开始。
        let click = "<p:cond evt=\"onClick\" delay=\"0\"><p:tgtEl><p:spTgt spid=\"3\"/></p:tgtEl></p:cond>"
        let timing = "<p:timing><p:tnLst><p:par><p:cTn id=\"1\" dur=\"indefinite\" nodeType=\"tmRoot\"><p:childTnLst>\(step(2, 2, start: "<p:cond delay=\"0\"/>", end: "<p:endCondLst>\(click)</p:endCondLst>"))\(step(4, 3, start: "<p:cond delay=\"0\"/>"))"
            + "\(step(6, 4, start: "<p:cond evt=\"onEnd\" delay=\"0\"><p:tn val=\"4\"/></p:cond>"))\(step(8, 5, start: click))</p:childTnLst></p:cTn></p:par></p:tnLst></p:timing>"
        var deck = try SlideDoc.shapes([2, 3, 4, 5].map(shape).joined(), after: timing)
        try deck.verify("conditions before")
        try deck.file.deleteShape(deck.shapes(0)[1])
        let xml = deck.file.draft.root(deck.file.slides[0].part)!.xml
        check(!xml.contains("spid=\"3\"") && !xml.contains("endCondLst") && !xml.contains("<p:tn val=\"4\"/>"), "nothing points at the deleted shape or its steps: \(xml)")
        check(xml.contains("spid=\"2\"") && xml.contains("spid=\"4\"") && !xml.contains("spid=\"5\""), "the other steps stay; the one it started goes: \(xml)")
        try deck.verify("conditions")
    }

    group("slides: copying connected shapes") {
        func shape(_ id: Int, _ x: Int) -> String { "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"S\(id)\"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"\(x)\" y=\"0\"/><a:ext cx=\"90000\" cy=\"90000\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></p:spPr></p:sp>" }
        func line(_ id: Int, _ from: Int, _ to: Int) -> String { "<p:cxnSp><p:nvCxnSpPr><p:cNvPr id=\"\(id)\" name=\"L\"/><p:cNvCxnSpPr><a:stCxn id=\"\(from)\" idx=\"3\"/><a:endCxn id=\"\(to)\" idx=\"1\"/></p:cNvCxnSpPr><p:nvPr/></p:nvCxnSpPr><p:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"9\" cy=\"9\"/></a:xfrm><a:prstGeom prst=\"line\"><a:avLst/></a:prstGeom></p:spPr></p:cxnSp>" }
        let transform = "<p:grpSpPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"900000\" cy=\"900000\"/><a:chOff x=\"0\" y=\"0\"/><a:chExt cx=\"900000\" cy=\"900000\"/></a:xfrm></p:grpSpPr>"
        var deck = try SlideDoc.shapes("<p:grpSp><p:nvGrpSpPr><p:cNvPr id=\"5\" name=\"G\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>\(transform)\(shape(6, 0))\(shape(7, 400_000))\(line(8, 6, 7))\(line(9, 6, 20))</p:grpSp>\(shape(20, 800_000))")
        let copy = try deck.file.duplicateShape(deck.shapes(0)[0])
        let own = deck.file.place(of: copy)!.element.family.filter { $0.local == "cNvPr" }.map { $0["id"]! }
        checkEqual(own, ["21", "22", "23", "24", "25"])
        checkEqual(deck.file.place(of: copy)!.element.family.filter { $0.local.hasSuffix("Cxn") }.map { "\($0.local) \($0["id"]!)" }, ["stCxn 22", "endCxn 23", "stCxn 22"], "lines join the copies; the end that leaves the group is let go")
        try deck.verify("connected copy")
    }

    group("slides: one drawing for new programs, one for old") {
        func shape(_ id: Int) -> String { "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"S\(id)\"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"1270000\" cy=\"1270000\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></p:spPr></p:sp>" }
        func either(_ new: String, _ old: String) -> String { "<mc:AlternateContent xmlns:mc=\"http://schemas.openxmlformats.org/markup-compatibility/2006\"><mc:Choice xmlns:a14=\"http://schemas.microsoft.com/office/drawing/2010/main\" Requires=\"a14\">\(new)</mc:Choice><mc:Fallback>\(old)</mc:Fallback></mc:AlternateContent>" }
        var deck = try SlideDoc.shapes(either(shape(2), shape(3)) + either(shape(4) + shape(5), shape(6)))
        checkEqual(deck.shapes(0).count, 3)
        try deck.file.setFrame(deck.shapes(0)[0], SlideFrame(x: 10, y: 20, width: 30, height: 40))
        checkEqual(deck.file.draft.root(deck.file.slides[0].part)!.xml.components(separatedBy: "<a:off x=\"127000\" y=\"254000\"/>").count, 3, "both versions move")
        for index in [1, 2] {
            check((try? deck.file.deleteShape(deck.shapes(0)[index])) == nil, "one of several can't be told apart in the other version")
            check((try? deck.file.setFrame(deck.shapes(0)[index], SlideFrame())) == nil, "nor moved")
        }
        checkEqual(deck.shapes(0).count, 3, "nothing else was taken along")
        try deck.file.deleteShape(deck.shapes(0)[0])
        checkEqual(deck.shapes(0).count, 2)
        check(!deck.file.draft.root(deck.file.slides[0].part)!.xml.contains("name=\"S3\""), "the old version goes with it")
        try deck.verify("alternates")
    }

    group("slides: parts that are shared, left over or named twice") {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
        // 两页引用同一张图，一页大写一页小写：删掉一页，图还得在。
        var deck = SlideDoc(try SlideFile(BlankPresentation.data(markdown: "# A\n\n## B\n\n## C")))
        for slide in deck.file.slides.prefix(2) { try deck.file.addPicture(png, description: "", to: slide.id) }
        let zip = try ZipArchive(data: deck.file.encoded())
        var writer = ZipWriter()
        for entry in zip.entries where entry.name != "ppt/media/image-skyfolio2.png" {
            var bytes = try zip.contents(of: entry)
            if entry.name == "ppt/slides/_rels/slide2.xml.rels" { bytes = Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "image-skyfolio2.png", with: "Image-SkyFolio1.PNG").utf8) }
            try writer.addFile(entry.name, contents: bytes)
        }
        deck = SlideDoc(try SlideFile(writer.finished()))
        let picture = deck.file.slides[1]
        try deck.file.deleteSlide(deck.file.slides[0].id)
        let saved = try SlideFile(deck.verify("shared picture"))
        checkEqual(saved.image(saved.draft.relationships(of: saved.slides[0].part).first { $0.hasType("image") }!.id, in: picture.part), png, "the picture the other page uses is still there")
        // 加一页又删掉：类型登记里不留它，重开以后再加也不会登记两次。
        func registered(_ data: Data) throws -> [String] {
            String(decoding: try ZipArchive(data: data).contents(ofEntryNamed: "[Content_Types].xml")!, as: UTF8.self).components(separatedBy: "PartName=\"").dropFirst().map { String($0.prefix { $0 != "\"" }) }
        }
        deck = SlideDoc(try SlideFile(BlankPresentation.data()))
        let new = try deck.file.addSlide(after: nil)
        try deck.file.setNotes(of: new, to: "gone")
        try deck.file.deleteSlide(new)
        var data = try deck.verify("added and removed")
        let names = Set(try ZipArchive(data: data).entries.map { "/" + $0.name })
        checkEqual(try registered(data).filter { !names.contains($0) }, [], "nothing is registered that isn't there")
        deck = SlideDoc(try SlideFile(data))
        try deck.file.addSlide(after: nil)
        data = try deck.verify("added again")
        checkEqual(Set(try registered(data)).count, try registered(data).count, "and nothing twice")
        // 主题里带着图片：备注母版自己的那份主题也得连得上它。
        deck = SlideDoc(try SlideFile(BlankPresentation.data()))
        let theme = "ppt/theme/theme1.xml"
        deck.file.draft.add(png, as: "ppt/media/texture.png")
        try deck.file.draft.declare("image/png", for: "ppt/media/texture.png", byExtension: true)
        let link = try deck.file.draft.connect(theme, to: "ppt/media/texture.png", type: "image")
        let root = deck.file.draft.root(theme)!, list = root.family.first { $0.local == "bgFillStyleLst" }!, last = list.elements.last!
        let fill = try MarkupTree(Data("<a:blipFill xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><a:blip r:embed=\"\(link)\"/><a:tile/></a:blipFill>".utf8)).root
        deck.file.draft.setRoot(root.replacing(last.id, with: [.element(fill)])!, of: theme)
        try deck.file.setNotes(of: deck.file.slides[0].id, to: "note")
        let written = try SlideFile(deck.verify("theme with a picture"))
        let themes = written.draft.loadedParts.filter { $0.contains("/theme/") }
        checkEqual(themes.count, 2)
        check(themes.allSatisfy { written.image(link, in: $0) == png }, "both themes find their picture")
    }

    group("slides: pages") {
        var deck = SlideDoc(try SlideFile(BlankPresentation.data(markdown: "# A\n\n## B\n- b\n\n## C\n- c\n\n## D\n- d")))
        func order() -> [String] { (try? deck.file.model().blocks.filter { $0.kind == .slide }.map(\.text)) ?? [] }
        let ids = deck.file.slides.map(\.id)
        // 分节、自定义放映、页与页之间的链接都记着页的编号。
        let numbers = deck.file.draft.root(deck.file.main)!.find("sldIdLst")!.elements.map { $0["id"]! }
        let relations = deck.file.draft.root(deck.file.main)!.find("sldIdLst")!.elements.map { $0.attribute("id", .relationships)! }
        let extra = "<x xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><p:custShowLst><p:custShow name=\"Short\" id=\"0\"><p:sldLst><p:sld r:id=\"\(relations[0])\"/><p:sld r:id=\"\(relations[2])\"/></p:sldLst></p:custShow></p:custShowLst>"
            + "<p:extLst><p:ext uri=\"{521415D9-36F7-43E2-AB2F-B90AF26B5E84}\"><p14:sectionLst xmlns:p14=\"http://schemas.microsoft.com/office/powerpoint/2010/main\"><p14:section name=\"First\" id=\"{A0000000-0000-0000-0000-000000000001}\"><p14:sldIdLst><p14:sldId id=\"\(numbers[0])\"/><p14:sldId id=\"\(numbers[1])\"/></p14:sldIdLst></p14:section>"
            + "<p14:section name=\"Second\" id=\"{A0000000-0000-0000-0000-000000000002}\"><p14:sldIdLst><p14:sldId id=\"\(numbers[2])\"/><p14:sldId id=\"\(numbers[3])\"/></p14:sldIdLst></p14:section></p14:sectionLst></p:ext></p:extLst></x>"
        let nodes = try MarkupTree(Data(extra.utf8)).root.elements
        var main = deck.file.draft.root(deck.file.main)!
        let position = main.children.firstIndex { $0.element?.local == "defaultTextStyle" }!
        main = main.with(children: Array(main.children[..<position]) + [.element(nodes[0].copied())] + main.children[position...] + [.element(nodes[1].copied())])
        deck.file.draft.setRoot(main, of: deck.file.main)
        let link = try deck.file.draft.connect(deck.file.slides[0].part, to: deck.file.slides[2].part, type: "slide")
        let first = deck.id(of: "A")
        let place = deck.file.place(of: first)!
        deck.file.replace(place, with: [.element(try MarkupTree(Data("<a:p xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><a:r><a:rPr><a:hlinkClick r:id=\"\(link)\" action=\"ppaction://hlinksldjump\"/></a:rPr><a:t>A</a:t></a:r></a:p>".utf8)).root)])
        try deck.verify("pages set up")
        func sections() -> [Int] { deck.file.draft.root(deck.file.main)!.family.filter { $0.local == "sldIdLst" && $0.namespace == .other }.map(\.elements.count) }
        checkEqual(sections(), [2, 2])
        try deck.file.setNotes(of: ids[2], to: "Say this\nand that")
        checkEqual(deck.file.notesText(of: ids[2]), "Say this\nand that")
        checkEqual(try deck.file.model().annotations.map { "\($0.kind.rawValue) \($0.anchors) \($0.text)" }, ["notes [\"s3\"] Say this\nand that"])
        let notes = try deck.verify("notes")
        check(try ZipArchive(data: notes).entries.contains { $0.name.hasPrefix("ppt/notesMasters/") }, "a notes master is added with the first notes")
        let copy = try deck.file.duplicateSlide(ids[2])
        checkEqual(order(), ["Slide 1: A", "Slide 2: B", "Slide 3: C", "Slide 4: C", "Slide 5: D"])
        checkEqual(sections(), [2, 3], "in the same section")
        checkEqual(deck.file.notesText(of: copy), "Say this\nand that", "with its own notes")
        try deck.file.setNotes(of: copy, to: "")
        checkEqual(deck.file.notesText(of: ids[2]), "Say this\nand that")
        try deck.verify("duplicate")
        try deck.file.moveSlide(ids[0], to: 3)
        checkEqual(order().map { String($0.last!) }, ["B", "C", "C", "A", "D"])
        checkEqual(sections(), [1, 4], "moved with its neighbours' section")
        try deck.file.setHidden(ids[1], true)
        checkEqual(order()[0], "Slide 1: B (hidden)")
        try deck.verify("moved")
        try deck.file.deleteSlide(ids[2])
        let data = try deck.verify("deleted")
        let zip = try ZipArchive(data: data)
        checkEqual(order().map { String($0.prefix(10)) }, ["Slide 1: B", "Slide 2: C", "Slide 3: A", "Slide 4: D"])
        checkEqual(zip.entries.filter { $0.name.hasPrefix("ppt/slides/slide") }.count, 4, "the page is gone from the file")
        for entry in zip.entries where entry.name.hasSuffix(".xml") || entry.name.hasSuffix(".rels") {
            check(!String(decoding: try zip.contents(of: entry), as: UTF8.self).contains("Say this"), "and so are its notes: \(entry.name)")
        }
        check(!deck.file.draft.root(deck.file.main)!.xml.contains("<p:sld r:id=\"\(relations[2])\"/>"), "and from the custom show")
        check(!deck.file.place(of: deck.id(of: "A"))!.element.xml.contains("hlinkClick"), "nothing links to it any more")
        for slide in deck.file.slides.dropLast() { try deck.file.deleteSlide(slide.id) }
        check((try? deck.file.deleteSlide(deck.file.slides[0].id)) == nil, "one page always stays")
        try deck.verify("one left")
        let new = try deck.file.addSlides(RichMarkdown.blocks("# One\n\ntext\n\n# Two"), after: .some(nil))
        checkEqual(order(), ["Slide 1: One", "Slide 2: Two", "Slide 3: D"])
        checkEqual(new.count, 2)
        try deck.verify("added in front")
    }

    group("slides: what is drawn") {
        let deck = SlideDoc(try SlideFile(BlankPresentation.data(markdown: "# T\n\n## P\n- a\n1. b")))
        let html = SlidePage(deck.file).html()
        for piece in ["data-x=\"\(deck.file.slides[1].id)\"", "data-hint=\"Title\"", "data-m=\"•\"", "font-size:44pt", "--w:960pt;--h:540pt"] { check(html.contains(piece), piece) }
        checkEqual(SlideColor(hex: "4472C4").map { $0.adjusted(by: MarkupElement("a:lumMod", .drawing, [MarkupAttribute("val", "75000")])).css }, "#2f5597", "accent 1, darker 25%, as PowerPoint shows it")
        func adjusted(_ hex: String, _ name: String, _ value: String) -> String? { SlideColor(hex: hex)?.adjusted(by: MarkupElement("a:" + name, .drawing, [MarkupAttribute("val", value)])).css }
        checkEqual(adjusted("4F81BD", "shade", "50000"), "#385d8a", "the outline of a default shape")
        checkEqual(adjusted("000000", "tint", "75000"), "#898989", "the grey of a default subtitle")
        checkEqual((1...4).map { SlideScene.numbered("romanUcPeriod", $0) } + [SlideScene.numbered("ea1ChsPeriod", 21), SlideScene.numbered("alphaLcParenBoth", 27)], ["I.", "II.", "III.", "IV.", "二十一、", "(aa)"])
        for name in ["rect", "ellipse", "roundRect", "star5", "rightArrow", "chevron", "wedgeRectCallout", "bentConnector3", "nonsense", "leftRightArrow", "donut"] {
            let shape = try MarkupTree(Data("<p:spPr xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\" xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"><a:prstGeom prst=\"\(name)\"><a:avLst><a:gd name=\"adj\" fmla=\"val 9223372036854775807\"/></a:avLst></a:prstGeom></p:spPr>".utf8)).root
            check(SlideGeometry.path(shape, width: 100, height: 50).path.hasPrefix("M"), name)
            _ = SlideGeometry.path(shape, width: 0, height: 0)
        }
        let styled = try SlideDoc.shapes("<p:sp><p:nvSpPr><p:cNvPr id=\"2\" name=\"S\"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"1270000\" cy=\"1270000\"/></a:xfrm><a:prstGeom prst=\"ellipse\"><a:avLst/></a:prstGeom></p:spPr>"
            + "<p:style><a:lnRef idx=\"2\"><a:schemeClr val=\"accent1\"><a:shade val=\"50000\"/></a:schemeClr></a:lnRef><a:fillRef idx=\"1\"><a:schemeClr val=\"accent1\"/></a:fillRef><a:effectRef idx=\"0\"><a:schemeClr val=\"accent1\"/></a:effectRef><a:fontRef idx=\"minor\"><a:schemeClr val=\"lt1\"/></a:fontRef></p:style>"
            + "<p:txBody><a:bodyPr anchor=\"ctr\"/><a:lstStyle/><a:p><a:r><a:t>in</a:t></a:r></a:p></p:txBody></p:sp>")
        let drawn = SlidePage(styled.file).html()
        check(drawn.contains("color:#ffffff;") && drawn.contains("fill=\"#4472c4\"") && drawn.contains("stroke=\"#2f528f\""), "a shape in the theme's style: white on blue: \(drawn)")
        check(drawn.contains("padding:18.24pt 21.84pt 18.24pt 21.84pt;"), "text keeps inside an ellipse")
        // 改完换的几块，和从头画的对得上：一段一段比。
        var edited = deck
        edited.type("xyz", id: edited.id(of: "a"))
        let update = SlidePage(edited.file).update(from: SlidePage(deck.file))
        checkEqual(update.patches.map(\.remove), [[deck.id(of: "a")]], "only the paragraph that changed is drawn again")
        var added = deck
        _ = try added.file.addSlide(after: .some(added.file.slides[0].id))
        let page = SlidePage(added.file).update(from: SlidePage(deck.file))
        checkEqual(page.patches.map { "\($0.container) \($0.remove)" }, ["0 []"], "a new page goes in between")
        check(SlidePage(deck.file).update(from: SlidePage(try SlideFile(deck.file.encoded()))).redrawsAll, "another file is drawn from scratch")
        try added.file.setNotes(of: added.file.slides[0].id, to: "note")
        check(SlidePage(added.file).update(from: SlidePage(deck.file)).redrawsAll, "a new page and new notes on another in one step")
    }

    group("slides: what can't be edited") {
        let blank = try BlankPresentation.data()
        @MainActor func with(_ part: String, _ old: String, _ new: String) throws -> SlideFile {
            let zip = try ZipArchive(data: blank)
            var writer = ZipWriter()
            for entry in zip.entries {
                var text = String(decoding: try zip.contents(of: entry), as: UTF8.self)
                if entry.name == part { check(text.contains(old), "\(part) has \(old)"); text = text.replacingOccurrences(of: old, with: new) }
                try writer.addFile(entry.name, contents: Data(text.utf8))
            }
            return try SlideFile(writer.finished())
        }
        checkEqual(try with("ppt/presentation.xml", "</p:presentation>", "<p:modifyVerifier cryptProviderType=\"rsaAES\"/></p:presentation>").lock, .protected)
        checkEqual(try with("ppt/slides/slide1.xml", "</p:sld>", "</p:sl>").lock, .unsupported, "a page that can't be read")
        var locked = try with("ppt/presentation.xml", "</p:presentation>", "<p:modifyVerifier cryptProviderType=\"rsaAES\"/></p:presentation>")
        check((try? locked.addSlide(after: nil)) == nil, "locked means locked")
        check((try? SlideFile(Data("PK".utf8))) == nil && (try? SlideFile(BlankWordBytes.data)) == nil, "not a presentation")
        for huge in ["9223372036854775807", "-9223372036854775808", "1e100", "nan"] {
            let counted = try with("ppt/slideMasters/slideMaster1.xml", "<a:buChar char=\"•\"/>", "<a:buAutoNum type=\"arabicPeriod\" startAt=\"\(huge)\"/>")
            var filled = counted
            _ = try filled.addSlides(RichMarkdown.blocks("## a\n- b\n- c"), after: nil)
            check(try filled.model().blocks.count > 3, "numbered somehow: \(huge)")
            var turned = SlideDoc(try with("ppt/slides/slide1.xml", "<p:spPr/>", "<p:spPr><a:xfrm rot=\"\(huge)\"><a:off x=\"\(huge)\" y=\"0\"/><a:ext cx=\"\(huge)\" cy=\"9\"/></a:xfrm></p:spPr>"))
            try turned.file.setFrame(turned.shapes(0)[0], SlideFrame(x: 1, y: 1, width: 10, height: 10))
            let odd = try with("ppt/slideMasters/slideMaster1.xml", "sz=\"4400\"", "sz=\"\(huge)\"")
            check(SlidePage(odd).html().contains("<p "), "drawn somehow: \(huge)")
            let far = try with("ppt/slideLayouts/slideLayout1.xml", "x=\"1524000\"", "x=\"\(huge)\"")
            check(SlidePage(far).html().contains("<p "), "drawn somewhere: \(huge)")
        }
    }

    group("slides: random edits always save") {
        var random = WordEditRandom(seed: 20261224)
        for round in 0..<6 {
            var deck = SlideDoc(try SlideFile(BlankPresentation.data(markdown: "# A\nsub\n\n## B\n- one\n  - two\n1. three\n\n## C\n| a | b |\n|---|---|\n| c | d |\n\ntext")))
            for step in 0..<120 { deck.randomEdit(&random, "round \(round) step \(step)") }
            try deck.verify("random \(round)")
        }
    }

    group("slides: a long deck") {
        let clock = ContinuousClock()
        let markdown = (1...200).map { "## Page \($0)\n- first point of the page\n- second point\n  - detail\n\nclosing words" }.joined(separator: "\n\n")
        var data = Data()
        let making = try clock.measure { data = try BlankPresentation.data(markdown: markdown) }
        var file: SlideFile?
        let opening = try clock.measure { file = try SlideFile(data) }
        var deck = SlideDoc(file!)
        let target = deck.ids[deck.ids.count / 2]
        let typing = try clock.measure { for step in 0..<50 { _ = try deck.file.replaceText(in: RichSelection(at: RichPoint(paragraph: target, offset: step)), with: "x") } }
        // 打一个字从头到尾：改文件、撤销、算出页面上换哪几块、工具栏的状态。
        let session = EditSession(deck.file)
        _ = session.handle(["type": "select", "start": [target, 0], "end": [target, 0]])
        let whole = clock.measure {
            for step in 0..<50 { _ = session.handle(["type": "insert", "data": "y", "start": [target, step], "end": [target, step]]) }
        }
        check(session.file.text(of: target)?.hasPrefix(String(repeating: "y", count: 50)) == true, "typed through the session")
        let drawing = clock.measure { _ = SlidePage(deck.file).html() }
        let reading = try clock.measure { _ = try deck.file.model() }
        let saving = try clock.measure { _ = try deck.file.encoded() }
        print("slides: 200 pages — make \(making), open \(opening), 50 keystrokes \(typing) (\(whole) with the page), draw \(drawing), read \(reading), save \(saving)")
        check(whole < .seconds(5), "typing: \(whole)")
    }
}

/// 拿一整个文件夹的 .pptx 试：打开、画、读、乱改一通再存，存到 `out` 里，另外用别的程序检查。查问题时在本机用，CI 不跑。
@MainActor
func trySlides(in folder: URL) {
    let output = folder.appendingPathComponent("out", isDirectory: true)
    try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    var random = WordEditRandom(seed: 7)
    for url in ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).sorted(by: { $0.path < $1.path }) where ["pptx", "potx", "pptm"].contains(url.pathExtension) {
        group(url.lastPathComponent) {
            let data = try Data(contentsOf: url)
            var deck = SlideDoc(try SlideFile(data))
            checkEqual(try deck.file.encoded(), data, "unchanged is the same file")
            let model = try deck.file.model()
            print("\(url.lastPathComponent): lock \(String(describing: deck.file.lock)), \(deck.file.slides.count) pages, \(model.blocks.count) blocks, unreadable \(model.unreadable)")
            try Data(SlidePage(deck.file).html().utf8).write(to: output.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".html"))
            for block in model.blocks.prefix(60) { print("  \(block.id) [\(block.shape ?? "")] \(block.markdown.prefix(100).replacingOccurrences(of: "\n", with: "⏎"))") }
            guard deck.file.lock == nil else { return }
            for step in 0..<80 { deck.randomEdit(&random, "step \(step)") }
            try deck.file.encoded().write(to: output.appendingPathComponent(url.lastPathComponent))
        }
    }
}

/// 自检里用的一份演示文稿。
struct SlideDoc {
    var file: SlideFile

    init(_ file: SlideFile) { self.file = file }

    /// 一页，正文占位符里是 `paragraphs`。
    static func body(_ paragraphs: String) throws -> SlideDoc {
        var file = try SlideFile(BlankPresentation.data(markdown: "## Page\n- x"))
        let place = file.place(of: SlideDoc(file).id(of: "x"))!
        let root = try MarkupTree(Data("<x xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\">\(paragraphs)</x>".utf8)).root
        file.replace(place, with: root.elements.map { .element($0) })
        // 标题不在自检的段落里数。
        let title = file.place(of: SlideDoc(file).id(of: "Page"))!.shape!.id
        try file.deleteShape(title)
        return SlideDoc(file)
    }

    static func shapes(_ shapes: String, after: String = "") throws -> SlideDoc {
        var file = try SlideFile(BlankPresentation.data(markdown: "## Page"))
        for shape in SlideDoc(file).shapes(0) { try file.deleteShape(shape) }
        let part = file.slides[0].part, root = file.draft.root(part)!, tree = SlideScene.tree(root)!
        let new = try MarkupTree(Data("<x xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\">\(shapes)</x>".utf8)).root.elements
        let rest = after.isEmpty ? [] : try MarkupTree(Data("<x xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\">\(after)</x>".utf8)).root.elements
        var next = root.replacing(tree.id, with: [.element(tree.with(children: tree.children + new.map { .element($0) }))])!
        next = next.with(children: next.children + rest.map { .element($0) })
        file.draft.setRoot(next, of: part)
        return SlideDoc(file)
    }

    static func table(_ table: String) throws -> SlideDoc {
        try shapes("<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id=\"5\" name=\"Table\"/><p:cNvGraphicFramePr/><p:nvPr/></p:nvGraphicFramePr><p:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"3000000\" cy=\"741680\"/></p:xfrm><a:graphic><a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/table\">\(table)</a:graphicData></a:graphic></p:graphicFrame>")
    }

    var ids: [Int] { file.slides.flatMap { slide in SlideFile.paragraphs(in: file.draft.root(slide.part)!).map(\.id) } }
    var texts: [String] { ids.map { file.text(of: $0)! } }
    var outline: [String] { (try? file.model().blocks.map { $0.kind == .slide ? $0.markdown : $0.text }) ?? [] }
    func id(of text: String) -> Int { ids.first { file.text(of: $0) == text } ?? 0 }
    func xml(_ index: Int) -> String { file.place(of: ids[index])!.element.xml }
    func shapes(_ slide: Int) -> [Int] { SlideFile.shapes(in: SlideScene.tree(file.draft.root(file.slides[slide].part))!).map(\.id) }
    func layoutType(_ slide: SlideFile.Slide) -> String { file.linked(slide.part, "slideLayout").flatMap { file.draft.root($0)?["type"] } ?? "" }

    func selection(_ a: Int, _ from: Int, _ b: Int, _ to: Int) -> RichSelection {
        let ids = ids
        return RichSelection(start: RichPoint(paragraph: ids[a], offset: from), end: RichPoint(paragraph: ids[b], offset: to))
    }

    @MainActor private mutating func attempt<T>(_ edit: (inout SlideFile) throws -> T) { do { _ = try edit(&file) } catch { fail("unexpected \(error)") } }
    @MainActor mutating func type(_ text: String, _ index: Int, _ from: Int, _ to: Int? = nil) { let range = selection(index, from, index, to ?? from); attempt { try $0.replaceText(in: range, with: text) } }
    @MainActor mutating func type(_ text: String, id: Int) { attempt { try $0.replaceText(in: RichSelection(at: RichPoint(paragraph: id, offset: 0)), with: text) } }
    @MainActor mutating func delete(_ a: Int, _ from: Int, _ b: Int, _ to: Int) { let range = selection(a, from, b, to); attempt { try $0.delete(range) } }
    @MainActor mutating func enter(_ index: Int, _ offset: Int) { let point = selection(index, offset, index, offset); attempt { try $0.insertBreak(in: point) } }
    @MainActor mutating func format(_ a: Int, _ from: Int, _ b: Int, _ to: Int, _ change: RichChange) { let range = selection(a, from, b, to); attempt { try $0.format(range, change) } }
    @MainActor mutating func backspace(_ index: Int) -> RichPoint {
        let id = ids[index]
        do { return try file.deleteBackward(at: id) } catch { fail("backspace: \(error)"); return RichPoint(paragraph: id, offset: -1) }
    }

    /// 存一遍（存的时候会核对），再打开看读出来的一不一样。设了 SKYFOLIO_SLIDES_OUT 的把文件留下，另外用别的程序检查。
    @MainActor @discardableResult
    func verify(_ name: String) throws -> Data {
        let data = try file.encoded()
        checkEqual(SlideDoc(try SlideFile(data)).outline, outline, "\(name): read back")
        if let folder = ProcessInfo.processInfo.environment["SKYFOLIO_SLIDES_OUT"] {
            try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name.replacingOccurrences(of: " ", with: "-") + ".pptx"))
        }
        return data
    }

    /// 随便做一件事。做不了的（锁着、形状不许动）不算错，别的错都算。
    @MainActor mutating func randomEdit(_ random: inout WordEditRandom, _ label: String) {
        func pick(_ limit: Int) -> Int { Int.random(in: 0..<max(1, limit), using: &random) }
        let ids = ids, slides = file.slides
        guard !slides.isEmpty else { return }
        let slide = slides[pick(slides.count)].id
        let shapes = shapes(slides.firstIndex { $0.id == slide }!)
        func spot() -> RichSelection? {
            guard !ids.isEmpty else { return nil }
            let id = ids[pick(ids.count)], length = file.text(of: id)?.utf16.count ?? 0
            let from = pick(length + 1), to = min(length, from + pick(4))
            return RichSelection(start: RichPoint(paragraph: id, offset: from), end: RichPoint(paragraph: id, offset: to))
        }
        let action = pick(26)
        do {
            switch action {
            case 0...4: if let spot = spot() { _ = try file.replaceText(in: spot, with: ["a", "中文", "x\ny", "\u{1F600}", " "][pick(5)]) }
            case 5: if let spot = spot() { _ = try file.insertBreak(in: spot) }
            case 6: if let spot = spot() { _ = try file.deleteBackward(at: spot.start.paragraph) }
            case 7: if let spot = spot() { _ = try file.deleteForward(at: spot.start.paragraph) }
            case 8, 9: if let spot = spot() { try file.format(spot, [.bold(true), .italic(true), .size(20), .plain, .color("00803C"), .underline(true), .highlight("green"), .superscript(true), .font("Arial")][pick(9)]) }
            case 10: if let spot = spot() { try file.setList([RichList.bullet, .numbered, nil][pick(3)], in: spot) }
            case 11: if let spot = spot() { try file.indent(spot, by: pick(2) == 0 ? 1 : -1) }
            case 12: if let spot = spot() { try file.align(spot, ["left", "center", "right", "both"][pick(4)]) }
            case 13: if let spot = spot() { try file.setLink(pick(2) == 0 ? "https://example.com" : nil, in: spot) }
            case 14, 15:
                guard let spot = spot(), file.cells(around: spot.start.paragraph) != nil else { return }
                try file.changeTable(at: spot.start.paragraph, [.addRow(above: true), .addRow(above: false), .addColumn(before: true), .addColumn(before: false), .deleteRow, .deleteColumn][pick(6)])
            case 16: if !shapes.isEmpty { try file.setFrame(shapes[pick(shapes.count)], SlideFrame(x: Double(pick(900)), y: Double(pick(500)), width: Double(20 + pick(400)), height: Double(20 + pick(300)))) }
            case 17: if !shapes.isEmpty { try file.duplicateShape(shapes[pick(shapes.count)]) }
            case 18: if shapes.count > 1 { try file.deleteShape(shapes[pick(shapes.count)]) }
            case 19: if !shapes.isEmpty { try file.arrange(shapes[pick(shapes.count)], toFront: pick(2) == 0) }
            case 20: try file.addTextBox(to: slide, blocks: [.paragraph(.body, [RichRun("box")])])
            case 21: try file.duplicateSlide(slide)
            case 22: if slides.count > 2 { try file.deleteSlide(slide) }
            case 23: try file.moveSlide(slide, to: pick(slides.count))
            case 24: try file.setNotes(of: slide, to: "note \(pick(9))\nline")
            default: _ = try file.insertBlocks(RichMarkdown.blocks("# New\n- p\n\n| a |\n|---|\n| b |"), after: pick(2) == 0 ? nil : slide)
            }
        } catch EditError.unsupportedPlace {} catch { fail("\(label) action \(action): \(error)") }
    }
}

private enum BlankWordBytes {
    static var data: Data { (try? wordPackage("<w:p/>")) ?? Data() }
}
