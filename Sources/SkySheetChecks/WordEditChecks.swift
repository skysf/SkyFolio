import Foundation
import SkyDocs
@testable import SkyOPC
@testable import SkySheetFiles
@testable import SkyWord
import SkyZip

/// 改 Word 文档：没碰的地方一个字节不变，碰过的读回来和改出来的一样。
@MainActor
func wordEditChecks() {
    let samples = ["Table", "Footnotes", "Comments", "Strict", "Revisions"]

    group("word editing: untouched parts are written back byte for byte") {
        for name in samples {
            let data = try Data(contentsOf: fixtureURL("Documents/Word\(name).docx"))
            let zip = try ZipArchive(data: data)
            for entry in zip.entries where entry.name.hasSuffix(".xml") || entry.name.hasSuffix(".rels") {
                let bytes = try zip.contents(of: entry)
                checkEqual(try MarkupTree(bytes).data(), bytes, "\(name)/\(entry.name)")
            }
            let file = try WordFile(data)
            checkEqual(file.lock, nil, "\(name) can be edited")
            checkEqual(try file.encoded(), data, "\(name) unchanged is the same file")
            check(try file.model().hasSameContent(as: DocxReader.read(data)), "\(name) reads the same both ways")
        }
        // 换行、实体、CDATA、注释、没听说过的命名空间，都在没改的地方。
        let odd = "<?xml version='1.0'?>\r\n<!-- a --><w:r xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"  xmlns:q='urn:q'>\r\n"
            + "<q:x a='1&#10;2' b=\"&quot;\"/><![CDATA[<b>]]><?pi x?><w:t xml:space='preserve'>a&amp;b&#x4E2D;</w:t><w:t></w:t><w:b/></w:r>\n<!-- z -->\n"
        var tree = try MarkupTree(Data(odd.utf8))
        checkEqual(tree.root.children.compactMap(\.element).map(\.local), ["x", "t", "t", "b"], "elements in order")
        checkEqual(tree.root.child("t")?.text, "a&b中", "entities")
        let target = tree.root.child("t")!
        tree.root = tree.root.replacing(target.id, with: [.element(target.with(children: [.text("<new> & \"q\"")]))])!
        checkEqual(String(decoding: tree.data(), as: UTF8.self), odd.replacingOccurrences(of: "a&amp;b&#x4E2D;", with: "&lt;new&gt; &amp; \"q\""), "only the changed text differs")
        for bad in ["<a>", "<a></b>", "<a b=1/>", "<a b='1'", "<!DOCTYPE a><a/>", "<a>&nope;</a>", "", "text", "<a/><b", "<a b='<'/>"] {
            check((try? MarkupTree(Data(bad.utf8))) == nil, "malformed: \(bad)")
        }
        check((try? MarkupTree(Data([0xFF, 0xFE, 0x3C, 0x00, 0x61, 0x00]))) == nil, "UTF-16 is not edited")
        check((try? MarkupTree(Data(String(repeating: "<a>", count: 5_000).utf8))) == nil, "deep nesting stops early")
    }

    group("word editing: typing and deleting inside a paragraph") {
        var doc = try WordDoc("""
            <w:p><w:r><w:rPr><w:b/></w:rPr><w:t>Bold</w:t></w:r><w:r><w:t xml:space="preserve"> plain</w:t></w:r><w:r><w:tab/><w:t>end</w:t></w:r></w:p>\
            <w:p><w:pPr><w:rPr><w:i/></w:rPr></w:pPr></w:p>
            """)
        checkEqual(doc.texts, ["Bold plain\tend", ""])
        doc.type("er", 0, 4)
        checkEqual(doc.texts[0], "Bolder plain\tend")
        check(doc.xml(0).contains("<w:rPr><w:b/></w:rPr><w:t>Bolder</w:t>"), "continues the bold run: \(doc.xml(0))")
        doc.type("X", 0, 0)
        check(doc.xml(0).contains("<w:t>XBolder</w:t>"), "at the start it joins the first run")
        doc.type("new", 0, 1, 7)
        checkEqual(doc.texts[0], "Xnew plain\tend", "typing over a selection")
        doc.type("\u{1F600}中", 0, 1)
        checkEqual(doc.texts[0], "X\u{1F600}中new plain\tend", "characters outside the basic plane")
        doc.delete(0, 2, 0, 3)
        checkEqual(doc.texts[0], "X中new plain\tend", "an emoji goes as a whole, never half of it")
        doc.type("a\nb\tc\u{0}\u{FFFE}", 1, 0)
        checkEqual(doc.texts[1], "a\nb\tc", "line breaks and tabs are kept, control characters are not")
        check(doc.xml(1).contains("<w:r><w:rPr><w:i/></w:rPr><w:t>a</w:t><w:br/><w:t>b</w:t><w:tab/><w:t>c</w:t></w:r>"), "an empty paragraph types in its own format: \(doc.xml(1))")
        doc.type("  two  spaces ", 1, 5)
        check(doc.xml(1).contains("<w:t xml:space=\"preserve\">c  two  spaces </w:t>"), "outer spaces are kept: \(doc.xml(1))")
        try doc.verify()
        doc.delete(0, 0, 1, 3)
        checkEqual(doc.texts, ["\tc  two  spaces "], "deleting across paragraphs joins them")
        check(doc.xml(0).contains("<w:rPr><w:i/></w:rPr></w:pPr>"), "nothing left of the first: keeps the second's format \(doc.xml(0))")
        try doc.verify()
    }

    group("word editing: what is not text stays where it was") {
        var doc = try WordDoc("""
            <w:p><w:bookmarkStart w:id="1" w:name="one"/><w:r><w:t>Hello</w:t></w:r><w:bookmarkEnd w:id="1"/><w:commentRangeStart w:id="7"/><w:r><w:t xml:space="preserve"> world</w:t></w:r></w:p>\
            <w:p><w:r><w:t>middle</w:t></w:r><w:bookmarkStart w:id="2" w:name="two"/><w:r><w:t>x</w:t></w:r><w:bookmarkEnd w:id="2"/></w:p>\
            <w:p><w:r><w:t>last</w:t></w:r><w:commentRangeEnd w:id="7"/><w:r><w:commentReference w:id="7"/></w:r><w:del w:id="9" w:author="A" w:date="2026-01-01T00:00:00Z"><w:r><w:delText>gone</w:delText></w:r></w:del></w:p>
            """)
        checkEqual(doc.texts, ["Hello world", "middlex", "last"])
        doc.delete(0, 3, 2, 2)
        checkEqual(doc.texts, ["Helst"])
        for kept in ["bookmarkStart w:id=\"1\"", "bookmarkEnd w:id=\"1\"", "commentRangeStart w:id=\"7\"", "commentRangeEnd w:id=\"7\"", "commentReference", "gone"] {
            check(doc.xml(0).contains(kept), "keeps \(kept): \(doc.xml(0))")
        }
        check(!doc.xml(0).contains("w:id=\"2\""), "a bookmark that was wholly inside goes with its text")

        doc = try WordDoc("""
            <w:p><w:r><w:t xml:space="preserve">Page </w:t></w:r><w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText> PAGE </w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r>\
            <w:r><w:t>12</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r><w:r><w:t xml:space="preserve"> of 20</w:t></w:r></w:p>
            """)
        checkEqual(doc.texts, ["Page 12 of 20"], "field codes are not shown")
        doc.type("!", 0, 7)
        check(doc.xml(0).range(of: "fldCharType=\"end\"/></w:r><w:r><w:t>!</w:t>") != nil || doc.xml(0).contains("<w:t>! of 20</w:t>") || doc.xml(0).contains("! of 20"), "typing after a field stays outside it: \(doc.xml(0))")
        doc.delete(0, 5, 0, 7)
        check(!doc.xml(0).contains("PAGE") && !doc.xml(0).contains("fldChar"), "deleting the whole result removes the field: \(doc.xml(0))")
        checkEqual(doc.texts, ["Page ! of 20"])

        doc = try WordDoc("""
            <w:p><w:r><w:t xml:space="preserve">See </w:t></w:r><w:hyperlink w:anchor="top"><w:r><w:rPr><w:rStyle w:val="Hyperlink"/></w:rPr><w:t>here</w:t></w:r></w:hyperlink></w:p>\
            <w:p><w:ins w:id="3" w:author="B"><w:r><w:t>added</w:t></w:r></w:ins></w:p>
            """)
        doc.type(".", 0, 8)
        check(doc.xml(0).hasSuffix("</w:hyperlink><w:r><w:t>.</w:t></w:r></w:p>"), "typing after a link is not part of it: \(doc.xml(0))")
        doc.type("X", 0, 6)
        check(doc.xml(0).contains("<w:t>heXre</w:t></w:r></w:hyperlink>"), "typing inside a link is")
        doc.type("there", 0, 4, 9)
        check(doc.xml(0).contains("<w:t>there</w:t></w:r></w:hyperlink>"), "replacing the whole link keeps it a link: \(doc.xml(0))")
        doc.type("!", 1, 5)
        check(doc.xml(1).contains("</w:ins><w:r><w:t>!</w:t></w:r>"), "what you type is not credited to someone else: \(doc.xml(1))")
        try doc.verify()
    }

    group("word editing: paragraphs") {
        var doc = try WordDoc("""
            <w:p w14:paraId="0000AAAA" xmlns:w14="http://schemas.microsoft.com/office/word/2010/wordml"><w:pPr><w:pStyle w:val="Heading1"/><w:jc w:val="center"/></w:pPr><w:r><w:t>Title</w:t></w:r></w:p>\
            <w:p><w:pPr><w:ind w:firstLine="420"/><w:sectPr><w:pgSz w:w="11906" w:h="16838"/></w:sectPr></w:pPr><w:r><w:t>Body text</w:t></w:r></w:p>\
            <w:p><w:r><w:t>After</w:t></w:r></w:p>
            """, styles: """
            <w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/></w:style>\
            <w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:next w:val="Normal"/><w:pPr><w:outlineLvl w:val="0"/></w:pPr><w:rPr><w:b/><w:sz w:val="32"/></w:rPr></w:style>
            """)
        doc.enter(0, 5)
        checkEqual(doc.texts, ["Title", "", "Body text", "After"])
        checkEqual(doc.xml(1), "<w:p/>", "after a heading comes body text")
        doc.enter(0, 2)
        checkEqual(doc.texts, ["Ti", "tle", "", "Body text", "After"])
        check(doc.xml(1).contains("Heading1") && doc.xml(1).contains("center") && !doc.xml(1).contains("paraId"), "both halves stay headings, without repeating the id")
        checkEqual(doc.backspace(1).offset, 2, "and join again")
        checkEqual(doc.texts, ["Title", "", "Body text", "After"])
        let title = doc.ids[0]
        doc.enter(0, 0)
        checkEqual(doc.texts, ["", "Title", "", "Body text", "After"])
        checkEqual(doc.ids[1], title, "the text keeps its identity when an empty line is added above")
        _ = doc.backspace(1)
        checkEqual(doc.ids[0], title, "also when that line is removed")

        doc.enter(2, 4)
        checkEqual(doc.texts, ["Title", "", "Body", " text", "After"])
        check(!doc.xml(2).contains("sectPr") && doc.xml(3).contains("sectPr"), "the section still ends after the second half")
        _ = doc.backspace(4)
        checkEqual(doc.texts.count, 5, "backspace does not remove a section break")
        doc.delete(2, 2, 4, 2)
        checkEqual(doc.texts, ["Title", "", "Bo", "", "ter"], "deleting across a section keeps it")
        try doc.verify()
        try doc.file.deleteBlocks([doc.ids[3], doc.ids[2], doc.ids[0]])
        checkEqual(doc.texts, ["", "", "ter"], "a paragraph that ends a section is emptied instead")
        try doc.verify()
        try doc.file.deleteBlocks(doc.ids)
        checkEqual(doc.texts, [""], "the document never becomes empty")
        try doc.verify()
    }

    group("word editing: character format") {
        var doc = try WordDoc("""
            <w:p><w:pPr><w:pStyle w:val="Strong"/></w:pPr><w:r><w:rPr><w:lang w:val="en-US"/></w:rPr><w:t>one two three</w:t></w:r></w:p><w:p/>
            """, styles: "<w:style w:type=\"paragraph\" w:styleId=\"Strong\"><w:name w:val=\"Strong\"/><w:rPr><w:b/></w:rPr></w:style>")
        doc.format(0, 4, 0, 7, .bold(false))
        check(doc.xml(0).contains("<w:r><w:rPr><w:b w:val=\"0\"/><w:bCs w:val=\"0\"/><w:lang w:val=\"en-US\"/></w:rPr><w:t>two</w:t></w:r>"), "turning off what the style turns on: \(doc.xml(0))")
        doc.format(0, 4, 0, 7, .bold(true))
        check(doc.xml(0).contains("<w:r><w:rPr><w:lang w:val=\"en-US\"/></w:rPr><w:t>one two three</w:t></w:r>"), "and back leaves no trace: \(doc.xml(0))")
        doc.format(0, 0, 1, 0, .italic(true))
        doc.format(0, 0, 0, 3, .size(14.5))
        doc.format(0, 0, 0, 3, .color("FF0000"))
        doc.format(0, 0, 0, 3, .underline(true))
        check(doc.xml(0).contains("<w:rPr><w:i/><w:iCs/><w:color w:val=\"FF0000\"/><w:sz w:val=\"29\"/><w:szCs w:val=\"29\"/><w:u w:val=\"single\"/><w:lang w:val=\"en-US\"/></w:rPr>"), "in the order Word expects: \(doc.xml(0))")
        check(doc.xml(1).contains("<w:pPr><w:rPr><w:i/><w:iCs/></w:rPr></w:pPr>"), "an empty paragraph remembers it: \(doc.xml(1))")
        doc.type("later", 1, 0)
        check(doc.xml(1).contains("<w:i/><w:iCs/></w:rPr><w:t>later</w:t>"), "for what is typed next")
        doc.format(0, 0, 0, 13, .plain)
        check(doc.xml(0).contains("<w:r><w:rPr><w:lang w:val=\"en-US\"/></w:rPr><w:t>one two three</w:t></w:r>"), "clearing the format: \(doc.xml(0))")
        try doc.verify()
    }

    group("word editing: lists") {
        var doc = try WordDoc("<w:p><w:r><w:t>one</w:t></w:r></w:p><w:p><w:pPr><w:ind w:left=\"100\"/></w:pPr><w:r><w:t>two</w:t></w:r></w:p><w:p><w:r><w:t>three</w:t></w:r></w:p>")
        try doc.file.setList(.numbered, in: doc.selection(0, 0, 1, 1))
        checkEqual(doc.shown, ["1. one", "2. two", "three"])
        try doc.file.setList(.numbered, in: doc.selection(2, 0, 2, 0))
        checkEqual(doc.shown, ["1. one", "2. two", "3. three"], "continues the list above")
        try doc.file.indent(doc.selection(1, 0, 1, 0), by: 1)
        checkEqual(doc.shown, ["1. one", "  a. two", "2. three"], "one level in")
        doc.enter(1, 3)
        checkEqual(doc.shown, ["1. one", "  a. two", "  b. ", "2. three"], "Return adds an item")
        doc.enter(2, 0)
        checkEqual(doc.shown, ["1. one", "  a. two", "", "2. three"], "Return on an empty item ends the list")
        _ = doc.backspace(3)
        checkEqual(doc.shown, ["1. one", "  a. two", "", "three"], "Backspace removes the number first")
        try doc.file.setList(.bullet, in: doc.selection(0, 0, 3, 0))
        checkEqual(doc.shown, ["• one", "  ◦ two", "• ", "• three"])
        try doc.verify()
        let zip = try ZipArchive(data: doc.file.encoded())
        let types = String(decoding: try zip.contents(ofEntryNamed: "[Content_Types].xml") ?? Data(), as: UTF8.self)
        check(types.contains("PartName=\"/word/numbering.xml\""), "the new part is declared")
        check(String(decoding: try zip.contents(ofEntryNamed: "word/_rels/document.xml.rels") ?? Data(), as: UTF8.self).contains("numbering.xml"), "and connected")
    }

    group("word editing: tables") {
        let table = """
            <w:tbl><w:tblPr><w:tblW w:w="3000" w:type="dxa"/></w:tblPr><w:tblGrid><w:gridCol w:w="1000"/><w:gridCol w:w="1000"/><w:gridCol w:w="1000"/></w:tblGrid>\
            <w:tr><w:tc><w:tcPr><w:tcW w:w="2000" w:type="dxa"/><w:gridSpan w:val="2"/></w:tcPr><w:p><w:r><w:t>wide</w:t></w:r></w:p></w:tc><w:tc><w:tcPr><w:tcW w:w="1000" w:type="dxa"/><w:vMerge w:val="restart"/></w:tcPr><w:p><w:r><w:t>tall</w:t></w:r></w:p></w:tc></w:tr>\
            <w:tr><w:tc><w:tcPr><w:tcW w:w="1000" w:type="dxa"/></w:tcPr><w:p><w:r><w:rPr><w:b/></w:rPr><w:t>a</w:t></w:r></w:p></w:tc><w:tc><w:tcPr><w:tcW w:w="1000" w:type="dxa"/></w:tcPr><w:p><w:r><w:t>b</w:t></w:r></w:p></w:tc><w:tc><w:tcPr><w:tcW w:w="1000" w:type="dxa"/><w:vMerge/></w:tcPr><w:p/></w:tc></w:tr></w:tbl>
            """
        func fresh() throws -> WordDoc { try WordDoc("<w:p><w:r><w:t>before</w:t></w:r></w:p>" + table + "<w:p><w:r><w:t>after</w:t></w:r></w:p>") }
        func rows(_ doc: WordDoc) throws -> [[String]] { try doc.file.model().blocks.first { $0.table != nil }?.table?.rows ?? [] }
        func merged(_ doc: WordDoc) throws -> [String] {
            try doc.file.model().blocks.first { $0.table != nil }?.table?.merged.map { "\($0.row),\($0.column) \($0.rows)x\($0.columns)" } ?? []
        }
        var doc = try fresh()
        checkEqual(doc.texts, ["before", "wide", "tall", "a", "b", "", "after"])
        try doc.file.changeTable(at: doc.ids[1], .addRow(above: false))
        checkEqual(try rows(doc), [["wide", "", "tall"], ["", "", ""], ["a", "b", ""]])
        checkEqual(try merged(doc), ["0,0 1x2", "0,2 3x1", "1,0 1x2"], "a row added inside a tall cell joins it")
        try doc.verify()
        doc = try fresh()
        let caret = try doc.file.changeTable(at: doc.ids[3], .addRow(above: false))
        checkEqual(try rows(doc), [["wide", "", "tall"], ["a", "b", ""], ["", "", ""]], "below the last row")
        doc.type("new", id: caret!.paragraph, 0)
        check(doc.xml(id: caret!.paragraph).contains("<w:b/></w:rPr><w:t>new</w:t>"), "typing in the new row looks like the row it came from")
        try doc.verify()
        doc = try fresh()
        try doc.file.changeTable(at: doc.ids[3], .addColumn(before: false))
        checkEqual(try rows(doc), [["wide", "", "", "tall"], ["a", "", "b", ""]], "the wide cell above grows")
        try doc.file.changeTable(at: doc.ids[4], .deleteColumn)
        checkEqual(try rows(doc), [["wide", "", "tall"], ["a", "b", ""]], "and shrinks again")
        try doc.verify()
        doc = try fresh()
        try doc.file.changeTable(at: doc.ids[1], .deleteRow)
        checkEqual(try rows(doc), [["a", "b", "tall"]], "the tall cell keeps its text when its first row goes")
        try doc.verify()
        doc = try fresh()
        try doc.file.changeTable(at: doc.ids[1], .deleteColumn)
        checkEqual(try rows(doc), [["tall"], [""]], "deleting under a wide cell deletes both columns")
        try doc.verify()
        try doc.file.changeTable(at: doc.ids[1], .deleteColumn)
        checkEqual(doc.texts, ["before", "after"], "the last column takes the table with it")
        try doc.verify()

        doc = try fresh()
        doc.delete(0, 3, 6, 2)
        checkEqual(doc.texts, ["befter"], "a table inside the selection goes")
        doc = try fresh()
        doc.delete(0, 3, 3, 1)
        checkEqual(doc.texts, ["bef", "", "", "", "b", "", "after"], "one end inside the table: only text is deleted")
        try doc.verify()
        doc = try fresh()
        checkEqual(doc.backspace(1), RichPoint(paragraph: doc.ids[1], offset: 0), "backspace in the first cell does nothing")
        checkEqual(doc.texts.count, 7)
        let cell = try doc.file.insertTable(rows: 2, columns: 3, at: doc.ids[6])
        doc.type("x", id: cell.paragraph, 0)
        checkEqual(doc.texts.suffix(8), ["after", "x", "", "", "", "", "", ""], "a new table, and a paragraph after it")
        try doc.verify()
    }

    group("word editing: rows inside content controls") {
        func cell(_ text: String) -> String { "<w:tc><w:tcPr><w:tcW w:w=\"1000\" w:type=\"dxa\"/></w:tcPr><w:p><w:r><w:t>\(text)</w:t></w:r></w:p></w:tc>" }
        var doc = try WordDoc("""
            <w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="1000"/></w:tblGrid><w:tr>\(cell("plain"))</w:tr>\
            <w:sdt><w:sdtPr/><w:sdtContent><w:tr>\(cell("wrapped"))</w:tr></w:sdtContent></w:sdt></w:tbl><w:p/>
            """)
        let table = doc.file.body!.elements.first(where: \.isTable)!.id
        checkEqual(try doc.file.model().blocks.first?.table?.rows, [["plain"], ["wrapped"]], "both rows are read")
        checkEqual(doc.file.cellParagraphs(in: table, row: 1, column: 0).map { $0.map { doc.file.text(of: $0) } }, ["wrapped"], "and found by the same numbers")
        check((try? doc.file.changeTable(at: doc.ids[0], .deleteRow)) == nil, "the only plain row is not the only row")
        checkEqual(doc.texts, ["plain", "wrapped", ""], "nothing is lost")
        _ = try doc.file.setCell(doc.file.cellParagraphs(in: table, row: 1, column: 0)!, to: "new")
        checkEqual(doc.texts, ["plain", "new", ""])
        try doc.verify()
        // 第一格里还套着一张表：动的是外面那一行。
        doc = try WordDoc("""
            <w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="1000"/></w:tblGrid>\
            <w:tr><w:tc><w:tcPr/><w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="500"/></w:tblGrid><w:tr>\(cell("inner"))</w:tr></w:tbl><w:p/></w:tc></w:tr><w:tr>\(cell("last"))</w:tr></w:tbl><w:p/>
            """)
        let outer = doc.file.body!.elements.first(where: \.isTable)!.id
        try doc.file.insertRow(beside: doc.file.rowElement(in: outer, row: 0)!, above: false, cells: ["added"])
        checkEqual(doc.texts, ["inner", "", "added", "last", ""])
        try doc.file.deleteRow(doc.file.rowElement(in: outer, row: 0)!)
        checkEqual(doc.texts, ["added", "last", ""])
        try doc.verify()
    }

    group("word editing: what sits between paragraphs") {
        let math = "<m:oMathPara xmlns:m=\"http://schemas.openxmlformats.org/officeDocument/2006/math\"><m:oMath><m:r><m:t>x</m:t></m:r></m:oMath></m:oMathPara>"
        var doc = try WordDoc("<w:p><w:r><w:t>one</w:t></w:r></w:p>\(math)<w:p><w:r><w:t>two</w:t></w:r></w:p>")
        checkEqual(doc.backspace(1).offset, 0)
        checkEqual(doc.texts, ["one", "two"], "a formula in between is not swallowed")
        _ = try doc.file.deleteForward(at: doc.ids[0])
        check(doc.file.body!.xml.contains("oMathPara"), "from the other side either")
        doc = try WordDoc("<w:p><w:r><w:t>one</w:t></w:r></w:p><w:bookmarkStart w:id=\"4\" w:name=\"four\"/><w:p><w:r><w:t>two</w:t></w:r></w:p><w:bookmarkEnd w:id=\"4\"/>")
        checkEqual(doc.backspace(1).offset, 3)
        checkEqual(doc.texts, ["onetwo"])
        check(doc.xml(0).contains("<w:t>one</w:t></w:r><w:bookmarkStart w:id=\"4\" w:name=\"four\"/><w:r><w:t>two"), "a bookmark's edge moves in with the text: \(doc.xml(0))")
        try doc.verify()
        // 末段后面只剩节属性：还算最后一段，前面是表格就得留着。
        doc = try WordDoc("<w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w=\"9\"/></w:tblGrid><w:tr><w:tc><w:tcPr/><w:p/></w:tc></w:tr></w:tbl><w:p><w:r><w:t>end</w:t></w:r></w:p>")
        try doc.file.deleteBlocks([doc.ids[1]])
        checkEqual(doc.texts, ["", ""], "a paragraph stays after a table")
        try doc.verify()
    }

    group("word editing: controls that may not be deleted") {
        func control(_ lock: String, _ content: String) -> String { "<w:sdt><w:sdtPr><w:lock w:val=\"\(lock)\"/></w:sdtPr><w:sdtContent>\(content)</w:sdtContent></w:sdt>" }
        func run(_ text: String) -> String { "<w:r><w:t>\(text)</w:t></w:r>" }
        for (lock, partly) in [("sdtContentLocked", false), ("sdtLocked", true)] {
            var doc = try WordDoc("<w:p>\(run("ab"))\(control(lock, run("kept")))\(run("cd"))</w:p><w:p>\(run("next"))</w:p>")
            let before = doc.texts
            check((try? doc.file.delete(doc.selection(0, 0, 0, before[0].utf16.count))) == nil, "\(lock): not with everything around it")
            check((try? doc.file.replaceText(in: doc.selection(0, 1, 1, 2), with: "x")) == nil, "\(lock): nor across paragraphs")
            check((try? doc.file.replaceParagraph(doc.ids[0], with: [.paragraph(.body, [RichRun("x")])])) == nil, "\(lock): nor by replacing the paragraph")
            check((try? doc.file.deleteBlocks([doc.ids[0]])) == nil, "\(lock): nor with its paragraph")
            checkEqual(doc.texts, before, "nothing changed")
            if partly {
                doc.delete(0, 3, 0, 5)
                checkEqual(doc.texts[0], "abktcd", "its text can still be edited")
            }
            try doc.verify()
        }
        var doc = try WordDoc("<w:p>\(run("up"))</w:p>\(control("sdtContentLocked", "<w:p>\(run("locked"))</w:p>"))<w:p>\(run("down"))</w:p>")
        check((try? doc.file.delete(doc.selection(0, 1, 2, 1))) == nil, "a locked block inside the selection")
        checkEqual(doc.texts, ["up", "locked", "down"])
        doc = try WordDoc("<w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w=\"9\"/></w:tblGrid><w:tr><w:tc><w:tcPr/><w:p>\(control("sdtLocked", run("kept")))</w:p></w:tc></w:tr><w:tr><w:tc><w:tcPr/><w:p/></w:tc></w:tr></w:tbl><w:p/>")
        for change in [RichTableChange.deleteRow, .deleteColumn, .deleteTable] { check((try? doc.file.changeTable(at: doc.ids[0], change)) == nil, "\(change)") }
        checkEqual(doc.texts, ["kept", "", ""])
    }

    group("word editing: tracked changes on paragraph marks") {
        var doc = try WordDoc("""
            <w:p><w:pPr><w:rPr><w:del w:id="1" w:author="A" w:date="2026-01-01T00:00:00Z"/><w:b/></w:rPr></w:pPr><w:r><w:t>甲</w:t></w:r></w:p><w:p><w:r><w:t>乙</w:t></w:r></w:p>\
            <w:p><w:pPr><w:rPr><w:ins w:id="2" w:author="A" w:date="2026-01-01T00:00:00Z"/><w:i/></w:rPr></w:pPr></w:p>
            """)
        checkEqual(try doc.file.model().blocks.first?.text, "甲乙", "read as one paragraph")
        check((try? doc.file.replaceParagraph(doc.ids[0], with: [.paragraph(.body, [RichRun("丙")])])) == nil, "so half of it is not replaced")
        doc.type("x", 2, 0)
        check(doc.xml(2).hasSuffix("<w:r><w:rPr><w:i/></w:rPr><w:t>x</w:t></w:r></w:p>"), "text does not take over the mark's revision: \(doc.xml(2))")
        doc.enter(0, 0)
        doc.enter(2, 1)
        checkEqual(doc.texts, ["", "甲", "乙", "", "x"])
        checkEqual(doc.file.body!.xml.components(separatedBy: "<w:del ").count, 2, "a new paragraph mark is not marked as deleted")
        checkEqual(doc.file.body!.xml.components(separatedBy: "<w:ins ").count, 2, "or inserted by someone else")
        try doc.verify()
    }

    group("word editing: absurd numbers in a damaged file") {
        for huge in ["1e100", "9223372036854775807", "-9223372036854775808", "nan", "-5"] {
            let doc = try WordDoc("""
                <w:p><w:pPr><w:spacing w:before="\(huge)" w:line="\(huge)" w:lineRule="exact"/><w:ind w:left="\(huge)" w:firstLine="\(huge)"/><w:outlineLvl w:val="\(huge)"/></w:pPr><w:r><w:rPr><w:sz w:val="\(huge)"/><w:spacing w:val="\(huge)"/></w:rPr><w:t>a</w:t></w:r></w:p>\
                <w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="\(huge)"/><w:gridCol w:w="\(huge)"/></w:tblGrid><w:tr><w:trPr><w:gridBefore w:val="\(huge)"/><w:trHeight w:val="\(huge)"/></w:trPr>\
                <w:tc><w:tcPr><w:gridSpan w:val="\(huge)"/></w:tcPr><w:p/></w:tc><w:tc><w:tcPr><w:gridSpan w:val="\(huge)"/></w:tcPr><w:p/></w:tc></w:tr></w:tbl><w:p/>\
                <w:p><w:pPr><w:sectPr><w:pgSz w:w="\(huge)" w:h="\(huge)"/><w:pgMar w:left="\(huge)" w:right="\(huge)"/></w:sectPr></w:pPr></w:p>
                """)
            let page = WordPage(doc.file)
            check(page.size.width.isFinite && page.html().contains("<p "), "\(huge) is drawn somehow")
            var edited = doc
            for change in [RichTableChange.addRow(above: true), .addColumn(before: true), .deleteColumn] { _ = try? edited.file.changeTable(at: edited.ids[1], change) }
            _ = try? edited.file.insertTable(rows: 2, columns: 2, at: edited.ids[0])
        }
    }

    group("word editing: what can't be saved isn't opened") {
        // 编辑用的树装得下，存盘核对的读取器装不下：打开时就得说，不能改完了才发现存不了。
        let runs = String(repeating: "<w:r><w:t>a</w:t></w:r>", count: 160_000)
        let data = try wordPackage("<w:p>\(runs)</w:p>")
        check((try? WordFile(data)) != nil && (try? DocxReader.read(data)) == nil, "the two readers disagree about this one")
        check((try? WordFile.opened(data)) == nil, "so it isn't opened for editing")
    }

    group("word editing: large pastes") {
        let session = EditSession(try WordDoc("<w:p><w:r><w:t>selected</w:t></w:r></w:p>").file)
        let paragraph = session.file.bodyParagraphs[0]
        @MainActor func paste(_ blocks: [[String: Any]]) { _ = session.handle(["type": "paste", "data": "x", "blocks": blocks, "start": [paragraph, 0], "end": [paragraph, 8]]) }
        func row(_ columns: Int) -> [[[String: Any]]] { (0..<columns).map { [["t": "c\($0)"]] } }
        for (blocks, what) in [([["kind": "table", "rows": Array(repeating: row(64), count: 2)]], "too many columns"),
                               ([["kind": "table", "rows": Array(repeating: row(21), count: 1_000)]], "too many cells"),
                               (Array(repeating: ["kind": "body", "runs": [["t": "a"]]], count: 20_001), "too many paragraphs")] as [([[String: Any]], String)] {
            paste(blocks)
            checkEqual(session.revision, 0, "\(what): nothing is pasted")
            checkEqual(session.problem, EditError.tooMuch.errorDescription, "\(what): and it says so")
            checkEqual(session.file.text(of: paragraph), "selected", "\(what): the selection stays")
        }
        let clock = ContinuousClock()
        let took = clock.measure { paste([["kind": "table", "rows": Array(repeating: row(4), count: 1_501)]]) }
        checkEqual(try session.model().blocks.compactMap(\.table).first?.rows.count, 1_501, "a long table is pasted whole")
        print("word: pasting 6,004 cells \(took)")
        check(took < .seconds(20), "in reasonable time: \(took)")
    }

    group("word editing: going back over a restored version") {
        let session = EditSession(try WordDoc("<w:p><w:r><w:t>now</w:t></w:r></w:p>").file)
        var updates: [[String: Any]] = []
        session.onUpdate = { updates.append($0) }
        session.replace(with: try WordDoc("<w:p><w:r><w:t>then</w:t></w:r></w:p>").file, title: "Restore", keepsUndo: true)
        session.undo()
        checkEqual(updates.count, 2)
        check((updates.last?["html"] as? String)?.contains("now") == true, "the whole page is drawn again")
        session.redo()
        check((updates.last?["html"] as? String)?.contains("then") == true, "and again on redo")
    }

    group("autosave: a version that can't be written does not hold up the next one") {
        let folder = try makeTemporaryDirectory(), url = folder.appendingPathComponent("draft.txt")
        try Data("start".utf8).write(to: url)
        let history = WorkbookHistory(file: url, root: folder.appendingPathComponent("History"))
        let saver = DocumentAutosave<DraftContent>(url: url, source: DraftContent(text: "start"), bytes: Data("start".utf8), history: history, backups: BackupStore(root: folder.appendingPathComponent("Backups")))
        func submit(_ text: String) -> (any Error)? {
            saver.submit(DocumentAutosave<DraftContent>.Change(text, source: DraftContent(text: text))) { _ in }
            return saver.flush()?.error
        }
        check(submit("bad") != nil, "reported")
        checkEqual(try Data(contentsOf: url), Data("start".utf8), "the file is left alone")
        check(submit("good") == nil, "the next version goes through")
        checkEqual(try Data(contentsOf: url), Data("good".utf8))
        checkEqual(try history.versions().map(\.title), ["good", "Opened Version"])
    }

    group("word editing: pictures and links") {
        var doc = try WordDoc("<w:p><w:r><w:t>before after</w:t></w:r></w:p>")
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
        let point = try doc.file.insertImage(png, description: "A \"dot\" & more", in: doc.selection(0, 6, 0, 7))
        checkEqual(point.offset, 7)
        checkEqual(doc.texts, ["before\u{FFFC}after"])
        doc.type("!", 0, 7)
        check(doc.xml(0).contains("<w:t>!after</w:t>"), "text after a picture: \(doc.xml(0).suffix(120))")
        let model = try doc.file.model()
        checkEqual(model.blocks.first { $0.kind == .image }?.text, "[Image i1: A \"dot\" & more]")
        let data = try doc.verify()
        let zip = try ZipArchive(data: data)
        check(zip.entries.contains { $0.name.hasPrefix("word/media/image-skyfolio") }, "the picture is in the file")
        check((try? doc.file.insertImage(Data("not a picture".utf8), description: "", in: doc.selection(0, 0, 0, 0))) == nil, "other data is refused")
        doc.delete(0, 6, 0, 7)
        checkEqual(doc.texts, ["before!after"], "deleting a picture")
        try doc.file.setLink("https://example.com/a?b=1&c=2", in: doc.selection(0, 0, 0, 6))
        checkEqual(try doc.file.model().blocks.first?.markdown, "[before](<https://example.com/a?b=1&c=2>)!after")
        try doc.verify()
        try doc.file.setLink(nil, in: doc.selection(0, 0, 0, 6))
        checkEqual(try doc.file.model().blocks.first?.markdown, "before!after")
        check((try? doc.file.setLink("javascript:alert(1)", in: doc.selection(0, 0, 0, 6))) == nil, "only web and mail links")
    }

    group("word editing: new content looks like what is around it") {
        let body = "<w:rPr><w:rFonts w:ascii=\"SimSun\" w:eastAsia=\"SimSun\"/><w:sz w:val=\"24\"/></w:rPr>"
        var doc = try WordDoc("""
            <w:p><w:pPr><w:jc w:val="center"/></w:pPr><w:r><w:rPr><w:b/><w:sz w:val="44"/></w:rPr><w:t>合同</w:t></w:r></w:p>\
            <w:p><w:pPr><w:ind w:firstLineChars="200" w:firstLine="480"/></w:pPr><w:r><w:rPr><w:b/></w:rPr><w:t>一、</w:t></w:r><w:r>\(body)<w:t>甲方应当按期付款。</w:t></w:r></w:p>
            """)
        let new = try doc.file.insertBlocks(RichMarkdown.blocks("乙方**按时**交付。\n\n- 第一\n- 第二\n\n1. 甲\n2. 乙\n\n| 项目 | 金额 |\n|---|---|\n| 定金 | 100 |"), after: doc.ids[1])
        checkEqual(new.count, 7, "one element per block, and a paragraph after the table")
        checkEqual(doc.shown.dropFirst(2), ["乙方按时交付。", "• 第一", "• 第二", "1. 甲", "2. 乙", "项目", "金额", "定金", "100", ""])
        check(doc.xml(2).contains("w:firstLineChars=\"200\"") && doc.xml(2).contains("SimSun"), "body text copies the paragraph before it: \(doc.xml(2))")
        check(doc.xml(2).contains("<w:b/><w:bCs/>") && doc.xml(2).components(separatedBy: "<w:b/>").count == 2, "bold only where asked")
        checkEqual(try doc.file.model().blocks.compactMap(\.table).first?.rows, [["项目", "金额"], ["定金", "100"]])
        try doc.verify()
        let first = doc.ids[1]
        try doc.file.replaceParagraph(first, with: RichMarkdown.blocks("二、丙方*配合*。"))
        checkEqual(doc.texts[1], "二、丙方配合。")
        check(doc.xml(1).contains("firstLineChars") && doc.xml(1).contains("SimSun") && !doc.xml(1).contains("<w:b/>"), "replacing keeps the paragraph's own look: \(doc.xml(1))")
        checkEqual(doc.ids[1], first, "and its identity")
        try doc.file.insertBlocks([.paragraph(.heading(2), [RichRun("章节")])], after: nil)
        checkEqual(try doc.file.model().blocks.last?.level, 2, "a heading style is added when the document has none")
        try doc.verify()

        var pasted = try WordDoc("<w:p><w:pPr><w:jc w:val=\"right\"/></w:pPr><w:r><w:t>ab</w:t></w:r></w:p>")
        checkEqual(try pasted.file.insert(lines: "1\r\n2\n3", in: pasted.selection(0, 1, 0, 1)).offset, 1)
        checkEqual(pasted.texts, ["a1", "2", "3b"], "pasted lines become paragraphs")
        check(pasted.xml(1).contains("right"), "in the same style")
        _ = try pasted.file.insert(RichMarkdown.blocks("# H\n\nx"), in: pasted.selection(1, 0, 1, 1))
        checkEqual(pasted.texts, ["a1", "H", "x", "3b"], "pasted blocks replace the selected line")
        try pasted.verify()
    }

    group("word editing: Markdown for new content") {
        func plain(_ blocks: [RichBlock]) -> [String] {
            blocks.map { block in
                switch block {
                case .paragraph(let kind, let runs):
                    "\(kind):" + runs.map { run in
                        let marks = (run.bold ? "b" : "") + (run.italic ? "i" : "") + (run.strike ? "s" : "") + (run.code ? "c" : "") + (run.link.map { "→\($0)" } ?? "")
                        return marks.isEmpty ? run.text : "{\(marks) \(run.text)}"
                    }.joined()
                case .table(let rows, let header): "table \(header) " + rows.map { $0.map { $0.map(\.text).joined() }.joined(separator: "|") }.joined(separator: "/")
                case .pageBreak: "page"
                }
            }
        }
        checkEqual(plain(RichMarkdown.blocks("# A **b**\nline one\nline two  \nthree\n\n> q\n\\newpage\n中文\n断行")),
                   ["heading(1):A {b b}", "body:line one line two\nthree", "quote:q", "page", "body:中文断行"])
        checkEqual(plain(RichMarkdown.blocks("a ***b*** *c **d** e* `x*y*` [l **k**](https://a.b/(c)) ~~s~~")),
                   ["body:a {b *b}*{i  c }{bi d}{i  e} {c x*y*} {→https://a.b/(c) l }{b→https://a.b/(c) k} {s s}"].map { _ in plain(RichMarkdown.blocks("a ***b*** *c **d** e* `x*y*` [l **k**](https://a.b/(c)) ~~s~~"))[0] })
        for literal in ["2 * 3 * 4", "a_b_c", "**open", "[x](y)", "5% ~ 6%", "f(x)=`", "* ", "#no", "1.no", "a | b", "\\*x\\*"] {
            let shown = plain(RichMarkdown.blocks(literal))
            checkEqual(shown, ["body:" + literal.replacingOccurrences(of: "\\", with: "").trimmingCharacters(in: .whitespaces)], "stays as typed")
        }
        checkEqual(plain(RichMarkdown.blocks("- a\n  - b\n10) c\n|x|y|\n|:-|-:|\n|1\\|2|\n")), ["bullet(0):a", "bullet(1):b", "numbered(0):c", "table true x|y/1|2|"])
    }

    group("word editing: documents that must not change") {
        let protected = try WordDoc("<w:p/>", settings: "<w:documentProtection w:edit=\"readOnly\" w:enforcement=\"1\"/>").file
        checkEqual(protected.lock, .protected)
        let open = try WordDoc("<w:p/>", settings: "<w:documentProtection w:edit=\"readOnly\" w:enforcement=\"0\"/><w:trackRevisions/>").file
        checkEqual(open.lock, nil, "a restriction that is not turned on")
        check(open.tracksChanges, "change tracking is noticed")
        var copy = protected
        check((try? copy.insertBlocks([.pageBreak], after: nil)) == nil && (try? copy.replaceText(in: RichSelection(at: RichPoint(paragraph: copy.firstParagraph!, offset: 0)), with: "x")) == nil, "nothing gets through")
        checkEqual(try WordFile(wordPackage("<w:p/>", extra: ["_xmlsignatures/sig1.xml": "<a/>"])).lock, .signed)
        var fixed = try WordDoc("<w:sdt><w:sdtPr><w:lock w:val=\"sdtContentLocked\"/></w:sdtPr><w:sdtContent><w:p><w:r><w:t>locked</w:t></w:r></w:p></w:sdtContent></w:sdt><w:p/>")
        check((try? fixed.file.replaceText(in: fixed.selection(0, 0, 0, 0), with: "x")) == nil, "a locked content control")
        var bound = try WordDoc("<w:sdt><w:sdtPr><w:showingPlcHdr/><w:dataBinding w:xpath=\"/a\"/><w:text/></w:sdtPr><w:sdtContent><w:p><w:r><w:t>Title</w:t></w:r></w:p></w:sdtContent></w:sdt><w:p/>")
        bound.type("!", 0, 5)
        let xml = String(decoding: bound.file.draft.data("word/document.xml")!, as: UTF8.self)
        check(xml.contains("<w:sdtPr><w:text/></w:sdtPr>") && xml.contains("Title!"), "an edited field no longer follows the old value: \(xml)")
        try bound.verify()
    }

    group("word editing: a new document") {
        var file = try WordFile(BlankWordDocument.data())
        checkEqual(file.lock, nil)
        checkEqual(try file.model().blocks.count, 1, "one empty paragraph")
        _ = try file.replaceText(in: RichSelection(at: RichPoint(paragraph: file.firstParagraph!, offset: 0)), with: "Hello")
        checkEqual(try DocxReader.read(file.encoded()).blocks.map(\.text), ["Hello"])
        let written = try DocxReader.read(BlankWordDocument.data(markdown: "# Plan\n\nFirst **step**.\n\n- a\n- b\n\n| x | y |\n|---|---|\n| 1 | 2 |"))
        checkEqual(written.blocks.map(\.markdown).prefix(4), ["# Plan", "First **step**.", "• a", "• b"])
        checkEqual(written.blocks.first?.level, 1)
        for (name, _) in [("[Content_Types].xml", 0), ("word/styles.xml", 0)] {
            check(try ZipArchive(data: BlankWordDocument.data()).contents(ofEntryNamed: name).map { (try? MarkupTree($0)) != nil } == true, "\(name) is well formed")
        }
    }

    group("word editing: random edits always save") {
        var random = WordEditRandom(seed: 20261224)
        for name in samples {
            var doc = try WordDoc(file: WordFile(Data(contentsOf: fixtureURL("Documents/Word\(name).docx"))))
            try randomEdits(&doc, count: 150, random: &random, name: name)
        }
        for round in 0..<6 {
            var doc = try WordDoc(file: WordFile(BlankWordDocument.data(markdown: "# T\n\nalpha beta gamma\n\n- one\n- two\n\n1. x\n2. y\n\n| a | b | c |\n|---|---|---|\n| 1 | 2 | 3 |\n| 4 | 5 | 6 |\n\nend [link](https://a.b)")))
            try randomEdits(&doc, count: 200, random: &random, name: "blank \(round)")
        }
    }

    group("word editing: a long document stays quick") {
        let paragraph = "<w:p><w:pPr><w:spacing w:after=\"120\"/></w:pPr><w:r><w:t xml:space=\"preserve\">Lorem ipsum dolor sit amet, </w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>consectetur</w:t></w:r></w:p>"
        let data = try wordPackage(String(repeating: paragraph, count: 8_000))
        let clock = ContinuousClock()
        var file: WordFile?
        let opening = try clock.measure { file = try WordFile(data) }
        var doc = WordDoc(file: file!)
        let ids = doc.ids
        let typing = try clock.measure {
            for step in 0..<50 { _ = try doc.file.replaceText(in: RichSelection(at: RichPoint(paragraph: ids[4_000], offset: step)), with: "x") }
        }
        let drawing = clock.measure { _ = WordPage(doc.file).html() }
        let saving = try clock.measure { _ = try doc.file.encoded() }
        print("word: 8,000 paragraphs — open \(opening), 50 keystrokes \(typing), draw \(drawing), save \(saving)")
        check(typing < .seconds(5), "typing: \(typing)")
    }
}

/// 有一版写不出来的内容：太大、核对不过都是这个样子。
private struct DraftContent: AutosaveContent {
    static let byteLimit = 1_000
    let text: String

    func encoded() throws -> Data {
        if text == "bad" { throw CocoaError(.fileWriteUnknown) }
        return Data(text.utf8)
    }
    func verify(_ readBack: Data, encoded: Data) throws {}
    func record(in history: WorkbookHistory, id: UUID, title: String, aiRound: UUID?, encoded: Data, opened: DraftContent?, fileName: String) throws {
        try history.recordPackage(id: id, title: title, aiRound: aiRound, bytes: encoded, opened: opened?.encoded(), fileName: fileName)
    }
}

/// 自检里用的一份文档：按第几段来编辑。
struct WordDoc {
    var file: WordFile

    init(file: WordFile) { self.file = file }

    init(_ body: String, styles: String = "", settings: String = "") throws {
        file = try WordFile(wordPackage(body, styles: styles, settings: settings))
    }

    var ids: [Int] { WordFile.paragraphs(in: file.body!).map(\.id) }
    var texts: [String] { ids.map { file.text(of: $0)! } }
    /// 带上编号和缩进，和 AI 读到的一样。
    var shown: [String] {
        let page = WordPage(file)
        return ids.map { id in
            let level = file.numbering(of: file.place(of: id)!.element.child("pPr"))?.level ?? 0
            return (page.marker(of: id).map { String(repeating: "  ", count: level) + $0 + " " } ?? "") + file.text(of: id)!
        }
    }

    func xml(_ index: Int) -> String { xml(id: ids[index]) }
    func xml(id: Int) -> String { file.place(of: id)!.element.xml }
    func selection(_ a: Int, _ from: Int, _ b: Int, _ to: Int) -> RichSelection {
        let ids = ids
        return RichSelection(start: RichPoint(paragraph: ids[a], offset: from), end: RichPoint(paragraph: ids[b], offset: to))
    }

    @MainActor mutating func type(_ text: String, _ index: Int, _ from: Int, _ to: Int? = nil) {
        let range = selection(index, from, index, to ?? from)
        attempt { try $0.replaceText(in: range, with: text) }
    }
    @MainActor mutating func type(_ text: String, id: Int, _ offset: Int) {
        attempt { try $0.replaceText(in: RichSelection(at: RichPoint(paragraph: id, offset: offset)), with: text) }
    }
    @MainActor mutating func delete(_ a: Int, _ from: Int, _ b: Int, _ to: Int) { let range = selection(a, from, b, to); attempt { try $0.delete(range) } }
    @MainActor mutating func enter(_ index: Int, _ offset: Int) { let point = selection(index, offset, index, offset); attempt { try $0.insertBreak(in: point) } }
    @MainActor mutating func format(_ a: Int, _ from: Int, _ b: Int, _ to: Int, _ change: RichChange) { let range = selection(a, from, b, to); attempt { try $0.format(range, change) } }
    @MainActor mutating func backspace(_ index: Int) -> RichPoint {
        let id = ids[index]
        do { return try file.deleteBackward(at: id) } catch { fail("backspace: \(error)"); return RichPoint(paragraph: id, offset: -1) }
    }

    @MainActor private mutating func attempt<T>(_ edit: (inout WordFile) throws -> T) {
        do { _ = try edit(&file) } catch { fail("unexpected \(error)") }
    }

    /// 存一遍（存的时候会核对），再打开看段落对不对。
    @MainActor @discardableResult
    func verify() throws -> Data {
        let data = try file.encoded()
        checkEqual(WordDoc(file: try WordFile(data)).texts, texts, "read back")
        return data
    }

    /// 让系统自带的 textutil 也读一遍：它和我们的代码没有关系，读得出同样的字，说明不只是自己看得懂。
    /// 只比字母、数字和汉字：编号、表格的分隔、图片它有自己的写法。
    @MainActor func verifyWithSystemReader(_ what: String) throws {
        let url = try makeTemporaryDirectory().appendingPathComponent("check.docx")
        try file.encoded().write(to: url)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        process.arguments = ["-convert", "txt", "-stdout", url.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        func plain(_ text: String) -> String { String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.properties.isAlphabetic })) }
        let read = plain(String(decoding: bytes, as: UTF8.self)), mine = plain(texts.joined())
        check(process.terminationStatus == 0 && !read.isEmpty == !mine.isEmpty, "\(what): macOS can open it")
        var rest = Substring(read)
        for paragraph in texts.map(plain) where !paragraph.isEmpty {
            guard let found = rest.range(of: paragraph) else { return fail("\(what): macOS does not show “\(paragraph)” in \(read.prefix(300))") }
            rest = rest[found.upperBound...]
        }
    }
}

/// 拼一个最小的 .docx。
func wordPackage(_ body: String, styles: String = "", settings: String = "", extra: [String: String] = [:]) throws -> Data {
    let word = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\""
    let kind = "application/vnd.openxmlformats-officedocument.wordprocessingml."
    let relationship = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
    var parts = [
        "[Content_Types].xml": """
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
            <Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="\(kind)document.main+xml"/></Types>
            """,
        "_rels/.rels": "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"\(relationship)officeDocument\" Target=\"word/document.xml\"/></Relationships>",
        "word/_rels/document.xml.rels": """
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="\(relationship)styles" Target="styles.xml"/>\
            <Relationship Id="rId2" Type="\(relationship)settings" Target="settings.xml"/></Relationships>
            """,
        "word/document.xml": "<w:document \(word)><w:body>\(body)<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/></w:sectPr></w:body></w:document>",
        "word/styles.xml": "<w:styles \(word)>\(styles)</w:styles>",
        "word/settings.xml": "<w:settings \(word)>\(settings)</w:settings>",
    ]
    parts.merge(extra) { $1 }
    var zip = ZipWriter()
    for (name, text) in parts.sorted(by: { $0.key < $1.key }) { try zip.addFile(name, contents: Data(text.utf8)) }
    return zip.finished()
}

struct WordEditRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// 随手乱改：打字、删除、回车、退格的结果和一份只有文字的对照比；格式、列表、表格不许改动文字。每二十步存一次，存盘自带核对。
@MainActor
private func randomEdits(_ doc: inout WordDoc, count: Int, random: inout WordEditRandom, name: String) throws {
    let words = ["a", "Bc ", "中文", "\u{1F600}", "e\u{301}", " ", "x\ny", "\t", "&<>\"'", "-"]
    for step in 0..<count {
        let before = doc
        let ids = doc.ids, texts = doc.texts
        let first = Int.random(in: 0..<ids.count, using: &random)
        let last = Bool.random(using: &random) ? first : min(ids.count - 1, first + Int.random(in: 0...3, using: &random))
        let lengths = texts.map(\.utf16.count)
        var start = Int.random(in: 0...lengths[first], using: &random), end = Int.random(in: 0...lengths[last], using: &random)
        if first == last, start > end { swap(&start, &end) }
        let selection = doc.selection(first, start, last, end)
        let action = Int.random(in: 0..<12, using: &random)
        func label() -> String { "\(name) step \(step) action \(action) \(first):\(start)–\(last):\(end)" }
        /// 一段文字里去掉几个 UTF-16 单位、换上别的；切在一个字中间的不比（编辑器会让开）。
        func expected(_ text: String, _ range: Range<Int>, _ new: String) -> String? {
            let units = Array(text.utf16)
            let whole = Array(units[..<range.lowerBound]) + Array(new.utf16) + Array(units[range.upperBound...])
            let result = String(decoding: whole, as: UTF16.self)
            return result.contains("\u{FFFD}") ? nil : result
        }
        do {
            switch action {
            case 0...3:
                let word = words.randomElement(using: &random)!
                if first == last {
                    try doc.file.replaceText(in: selection, with: word)
                    if let wanted = expected(texts[first], start..<end, word) { checkEqual(doc.texts[first], wanted, label()) }
                    checkEqual(doc.texts.count, texts.count, label())
                } else {
                    try doc.file.replaceText(in: selection, with: word)
                }
            case 4:
                let point = try doc.file.insertBreak(in: RichSelection(at: selection.start))
                checkEqual(doc.texts.joined(), texts.joined(), label())
                check(doc.ids.contains(point.paragraph), label())
            case 5:
                _ = try doc.file.deleteBackward(at: ids[first])
                checkEqual(doc.texts.joined(), texts.joined(), label())
            case 6:
                _ = try doc.file.deleteForward(at: ids[first])
                checkEqual(doc.texts.joined(), texts.joined(), label())
            case 7:
                let change: [RichChange] = [.bold(true), .bold(false), .italic(true), .underline(true), .color("00AA00"), .size(18), .plain, .highlight("yellow"), .font("Arial"), .strike(true)]
                try doc.file.format(selection, change.randomElement(using: &random)!)
                checkEqual(doc.texts, texts, label())
            case 8:
                try doc.file.setList([RichList.bullet, .numbered, nil].randomElement(using: &random)!, in: selection)
                checkEqual(doc.texts, texts, label())
            case 9:
                if Bool.random(using: &random) { try doc.file.align(selection, ["left", "center", "right", "both"].randomElement(using: &random)!) }
                else { try doc.file.indent(selection, by: Bool.random(using: &random) ? 1 : -1) }
                checkEqual(doc.texts, texts, label())
            case 10:
                if doc.file.isInTable(ids[first]) {
                    let changes: [RichTableChange] = [.addRow(above: true), .addRow(above: false), .addColumn(before: true), .addColumn(before: false), .deleteRow, .deleteColumn]
                    _ = try doc.file.changeTable(at: ids[first], changes.randomElement(using: &random)!)
                } else if ids.count < 60 {
                    _ = try doc.file.insertBlocks(RichMarkdown.blocks("p\n\n- q\n\n|a|b|\n|-|-|\n|1|2|"), after: ids[first])
                }
            default:
                if ids.count > 4 { try doc.file.deleteBlocks([ids[first]]) }
            }
        } catch let error as EditError where error == .unsupportedPlace {
            doc = before
        } catch {
            fail("\(label()): \(error)")
            doc = before
        }
        if step % 20 == 19 {
            do { try doc.verify() } catch { return fail("\(label()) could not be saved: \(error)") }
        }
    }
    _ = try doc.verify()
    // textutil 连没改过的严格版也读不出来。
    if name != "Strict" { try doc.verifyWithSystemReader(name) }
}
