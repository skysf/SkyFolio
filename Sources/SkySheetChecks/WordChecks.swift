import Foundation
import SkyDocs
import SkyWord
import SkyZip

@MainActor
func wordChecks() {
    group("word: synthetic documents saved by Microsoft Word") {
        @MainActor func read(_ name: String) throws -> DocumentModel {
            let url = fixtureURL("Documents/Word\(name).docx")
            let bytes = try Data(contentsOf: url)
            let zip = try ZipArchive(data: bytes)
            let app = try zip.contents(ofEntryNamed: "docProps/app.xml") ?? Data()
            check(String(decoding: app, as: UTF8.self).contains("<Application>Microsoft Office Word</Application>"), name)
            let model = try DocxReader.read(bytes)
            checkEqual(try Data(contentsOf: url), bytes, "\(name) stays byte-for-byte identical")
            return model
        }

        let table = try read("Table")
        checkEqual(table.blocks.first?.text, "Above")
        checkEqual(table.blocks.last?.text, "Below")
        checkEqual(table.blocks.first { $0.id == "t1" }?.table?.rows, [["Top left", "Top right"], ["Bottom left", "Bottom right"]])

        let notes = try read("Footnotes")
        let footnote = notes.annotations.first
        checkEqual(footnote?.kind, .footnotes)
        check(footnote?.text.contains("A tachyon walks into a bar.") == true, "footnote text")
        check(notes.blocks.contains { $0.markdown.contains("[^f1]") }, "footnote marker in the body")
        check(footnote?.anchors.first.flatMap { notes.index(of: $0) } != nil, "footnote anchor points to a block")

        let comments = try read("Comments")
        let comment = comments.annotations.first
        checkEqual(comment?.kind, .comments)
        check(comment?.text.contains("A tachyon walks into a bar.") == true, "comment text")
        check(comment?.author?.isEmpty == false, "comment author")
        check(comment?.anchors.first.flatMap { comments.index(of: $0) } != nil, "comment anchor points to a block")

        let revisions = try read("Revisions")
        checkEqual(revisions.blocks.first?.text, "2", "accepted revision text")
        checkEqual(revisions.annotations.map(\.change), ["insertion", "deletion"])
        checkEqual(revisions.annotations.map(\.text), ["2", "1"])
        check(revisions.annotations.allSatisfy { $0.author?.isEmpty == false && $0.date?.isEmpty == false }, "revision metadata")

        let strict = try read("Strict")
        checkEqual(strict.blocks.first?.text, "Test", "strict WordprocessingML")
    }

    group("word: relocated OPC parts, inherited headings, numbering, merges and comments across blocks") {
        let data = try structuredWordFixture()
        let model = try DocxReader.read(data)
        checkEqual(model.title, "Estuary audit")
        checkEqual(model.blocks.first?.level, 2)
        checkEqual(model.blocks.filter { $0.text.contains("Inspect") || $0.text.contains("Measure") }.map(\.text),
                   ["3. Inspect", "  3.a) Measure", "4. Inspect again"])
        let table = model.blocks.first { $0.id == "t1" }?.table
        checkEqual(table?.rows, [["Beacon", "", "Depth"], ["", "", "Four\n[Unreadable: Word equation]"]])
        checkEqual(table?.headerRows, 1)
        checkEqual(table?.merged, [.init(row: 0, column: 0, rows: 2, columns: 2)])
        let comments = model.annotations.filter { $0.kind == .comments }
        checkEqual(comments.first?.anchors, ["b1", "b2"])
        checkEqual(comments.last?.anchors, ["b4", "t1"], "a comment ending in the table does not leak into later text")
        check(model.annotations.contains { $0.kind == .revisions && $0.anchors == ["t1"] && $0.text.contains("Four") },
              "table row insertion is preserved as a revision")
        checkEqual(model.annotations.first { $0.kind == .endnotes }?.text, "Synthetic endnote.")
        check(model.annotations.contains { $0.kind == .revisions && $0.text == "former" }, "inline deletion")
        let inserted = model.blocks.first { $0.text == "An inserted paragraph." }
        let blockRevision = model.annotations.first { $0.kind == .revisions && $0.text == "An inserted paragraph." }
        checkEqual(blockRevision?.anchors.first, inserted?.id)
        check(!model.blocks.contains { $0.kind == .paragraph && $0.text.isEmpty }, "revision wrappers add no empty body blocks")
        check(!model.section(at: 0).contains(where: { model.blocks[$0].kind == .footer }), "section ends before the footer")
        check(model.blocks.contains { $0.markdown.contains("[Estuary](<https://example.invalid/>)") }, "external relationship is read as text")
        check(model.blocks.contains { $0.kind == .footer && $0.text == "Synthetic footer" }, "footer")
        checkEqual(model.unreadable, ["Word equation"])
    }

    group("word: refuses legacy, encrypted or invalid packages") {
        let ole: [UInt8] = [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]
        do { _ = try DocxReader.read(Data(ole)); fail("accepted legacy Word format") }
        catch WordReadError.legacyFormat {}
        let encryptionMarker = "EncryptedPackage".data(using: .utf16LittleEndian) ?? Data()
        do { _ = try DocxReader.read(Data(ole) + encryptionMarker); fail("accepted encrypted Word package") }
        catch WordReadError.passwordProtected {}
        do { _ = try DocxReader.read(Data("plain text".utf8)); fail("accepted non-Word file") }
        catch WordReadError.invalidDocument {}
    }
}

private func structuredWordFixture() throws -> Data {
    let package = "http://schemas.openxmlformats.org/package/2006/relationships"
    let relationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    let word = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    var archive = ZipWriter()
    func add(_ part: String, _ text: String) throws {
        try archive.addFile(part, contents: Data(text.utf8))
    }
    try add("_rels/.rels", """
        <Relationships xmlns="\(package)"><Relationship Id="doc" Type="\(relationships)/officeDocument" Target="stories/audit.xml"/></Relationships>
        """)
    try add("stories/_rels/audit.xml.rels", """
        <Relationships xmlns="\(package)">
        <Relationship Id="styles" Type="\(relationships)/styles" Target="../formats/styles.xml"/>
        <Relationship Id="numbers" Type="\(relationships)/numbering" Target="../formats/numbering.xml"/>
        <Relationship Id="comments" Type="\(relationships)/comments" Target="review.xml"/>
        <Relationship Id="endnotes" Type="\(relationships)/endnotes" Target="end.xml"/>
        <Relationship Id="footer" Type="\(relationships)/footer" Target="footer.xml"/>
        <Relationship Id="web" Type="\(relationships)/hyperlink" Target="https://example.invalid/" TargetMode="External"/>
        </Relationships>
        """)
    try add("stories/audit.xml", """
        <d:document xmlns:d="\(word)" xmlns:rel="\(relationships)" xmlns:m="http://schemas.openxmlformats.org/officeDocument/2006/math">
        <d:body>
        <d:p><d:pPr><d:pStyle d:val="MyHeading"/></d:pPr><d:commentRangeStart d:id="91"/><d:r><d:t>Estuary audit</d:t></d:r></d:p>
        <d:p><d:pPr><d:numPr><d:ilvl d:val="0"/><d:numId d:val="2"/></d:numPr></d:pPr><d:r><d:t>Inspect</d:t></d:r><d:del d:author="A. Reader"><d:commentRangeEnd d:id="91"/></d:del></d:p>
        <d:p><d:pPr><d:numPr><d:ilvl d:val="1"/><d:numId d:val="2"/></d:numPr></d:pPr><d:r><d:t>Measure</d:t></d:r></d:p>
        <d:p><d:pPr><d:numPr><d:ilvl d:val="0"/><d:numId d:val="2"/></d:numPr></d:pPr><d:commentRangeStart d:id="92"/><d:r><d:t>Inspect again</d:t></d:r></d:p>
        <d:tbl>
        <d:tblGrid><d:gridCol/><d:gridCol/><d:gridCol/></d:tblGrid>
        <d:tr><d:trPr><d:tblHeader/></d:trPr><d:tc><d:tcPr><d:gridSpan d:val="2"/><d:vMerge d:val="restart"/></d:tcPr>
        <d:p><d:r><d:t>Beacon</d:t></d:r></d:p></d:tc><d:tc><d:p><d:r><d:t>Depth</d:t></d:r></d:p></d:tc></d:tr>
        <d:ins d:author="A. Reader"><d:tr><d:tc><d:tcPr><d:gridSpan d:val="2"/><d:vMerge/></d:tcPr><d:p/></d:tc>
        <d:tc><d:p><d:r><d:t>Four</d:t></d:r></d:p><m:oMathPara/></d:tc></d:tr></d:ins><d:commentRangeEnd d:id="92"/>
        </d:tbl>
        <d:p><d:hyperlink rel:id="web"><d:r><d:t>Estuary</d:t></d:r></d:hyperlink><d:r><d:endnoteReference d:id="5"/></d:r>
        <d:del d:author="A. Reader"><d:r><d:delText>former</d:delText></d:r></d:del><m:oMath><m:r/></m:oMath></d:p>
        <d:ins d:author="A. Reader"><d:p><d:r><d:t>An inserted paragraph.</d:t></d:r></d:p></d:ins>
        </d:body></d:document>
        """)
    try add("formats/styles.xml", """
        <d:styles xmlns:d="\(word)"><d:style d:type="paragraph" d:styleId="MyHeading"><d:basedOn d:val="Heading2"/></d:style>
        <d:style d:type="paragraph" d:styleId="Heading2"><d:pPr><d:outlineLvl d:val="1"/></d:pPr></d:style></d:styles>
        """)
    try add("formats/numbering.xml", """
        <d:numbering xmlns:d="\(word)"><d:abstractNum d:abstractNumId="1">
        <d:lvl d:ilvl="0"><d:start d:val="3"/><d:lvlText d:val="%1."/></d:lvl>
        <d:lvl d:ilvl="1"><d:start d:val="1"/><d:numFmt d:val="lowerLetter"/><d:lvlText d:val="%1.%2)"/></d:lvl>
        </d:abstractNum><d:num d:numId="2"><d:abstractNumId d:val="1"/></d:num></d:numbering>
        """)
    try add("stories/review.xml", """
        <d:comments xmlns:d="\(word)"><d:comment d:id="91" d:author="A. Reader"><d:p><d:r><d:t>Read both paragraphs.</d:t></d:r></d:p></d:comment>
        <d:comment d:id="92" d:author="A. Reader"><d:p><d:r><d:t>Read the table.</d:t></d:r></d:p></d:comment></d:comments>
        """)
    try add("stories/end.xml", """
        <d:endnotes xmlns:d="\(word)"><d:endnote d:id="5"><d:p><d:r><d:t>Synthetic endnote.</d:t></d:r></d:p></d:endnote></d:endnotes>
        """)
    try add("stories/footer.xml", """
        <d:ftr xmlns:d="\(word)"><d:p><d:r><d:t>Synthetic footer</d:t></d:r></d:p></d:ftr>
        """)
    return archive.finished()
}
