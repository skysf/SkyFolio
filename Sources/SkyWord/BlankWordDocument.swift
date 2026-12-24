import Foundation
import SkyZip

/// 新建的空白 Word 文档。样式照 Word 自己新建的来：正文、六级标题、标题、列表、引用、链接、网格表格，换到 Word 里接着写不用重新设。
public enum BlankWordDocument {
    /// `markdown` 是一开始就写进去的内容（AI 新建文件时给的）。
    public static func data(markdown: String? = nil) throws -> Data {
        var zip = ZipWriter()
        for (name, xml) in parts { try zip.addFile(name, contents: Data(("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n" + xml).utf8)) }
        let blank = zip.finished()
        guard let markdown, !markdown.isEmpty else { return blank }
        var file = try WordFile(blank)
        let first = file.firstParagraph
        _ = try file.insertBlocks(RichMarkdown.blocks(markdown), after: first)
        if let first, file.text(of: first)?.isEmpty == true { try file.deleteBlocks([first]) }
        return try file.encoded()
    }

    private static let word = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\""
    private static let office = "application/vnd.openxmlformats-officedocument.wordprocessingml."
    private static let relationship = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"

    private static let parts: [(String, String)] = [
        ("[Content_Types].xml", """
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
            <Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="\(office)document.main+xml"/>\
            <Override PartName="/word/styles.xml" ContentType="\(office)styles+xml"/><Override PartName="/word/settings.xml" ContentType="\(office)settings+xml"/>\
            <Override PartName="/word/fontTable.xml" ContentType="\(office)fontTable+xml"/></Types>
            """),
        ("_rels/.rels", """
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="\(relationship)officeDocument" Target="word/document.xml"/></Relationships>
            """),
        ("word/_rels/document.xml.rels", """
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="\(relationship)styles" Target="styles.xml"/>\
            <Relationship Id="rId2" Type="\(relationship)settings" Target="settings.xml"/><Relationship Id="rId3" Type="\(relationship)fontTable" Target="fontTable.xml"/></Relationships>
            """),
        ("word/document.xml", """
            <w:document \(word) xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><w:body><w:p/>\
            <w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1440" w:right="1440" w:bottom="1440" w:left="1440" w:header="708" w:footer="708" w:gutter="0"/></w:sectPr></w:body></w:document>
            """),
        ("word/settings.xml", """
            <w:settings \(word)><w:zoom w:percent="100"/><w:defaultTabStop w:val="720"/><w:characterSpacingControl w:val="doNotCompress"/>\
            <w:compat><w:compatSetting w:name="compatibilityMode" w:uri="http://schemas.microsoft.com/office/word" w:val="15"/></w:compat></w:settings>
            """),
        ("word/fontTable.xml", """
            <w:fonts \(word)><w:font w:name="Calibri"><w:panose1 w:val="020F0502020204030204"/><w:charset w:val="00"/><w:family w:val="swiss"/><w:pitch w:val="variable"/></w:font>\
            <w:font w:name="DengXian"><w:altName w:val="等线"/><w:panose1 w:val="02010600030101010101"/><w:charset w:val="86"/><w:family w:val="auto"/><w:pitch w:val="variable"/></w:font></w:fonts>
            """),
        ("word/styles.xml", "<w:styles \(word)>" + defaults + styles + "</w:styles>"),
    ]

    private static let defaults = """
        <w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="DengXian" w:cs="Times New Roman"/><w:sz w:val="22"/><w:szCs w:val="22"/>\
        <w:lang w:val="en-US" w:eastAsia="zh-CN" w:bidi="ar-SA"/></w:rPr></w:rPrDefault><w:pPrDefault><w:pPr><w:spacing w:after="160" w:line="278" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults>
        """

    private static var styles: String {
        func style(_ type: String, _ id: String, _ name: String, _ content: String, isDefault: Bool = false) -> String {
            "<w:style w:type=\"\(type)\"\(isDefault ? " w:default=\"1\"" : "") w:styleId=\"\(id)\"><w:name w:val=\"\(name)\"/>\(content)</w:style>"
        }
        let body = "<w:basedOn w:val=\"Normal\"/><w:next w:val=\"Normal\"/>"
        var result = style("paragraph", "Normal", "Normal", "<w:qFormat/>", isDefault: true)
        result += style("character", "DefaultParagraphFont", "Default Paragraph Font", "<w:uiPriority w:val=\"1\"/><w:semiHidden/><w:unhideWhenUsed/>", isDefault: true)
        result += style("table", "TableNormal", "Normal Table", """
            <w:uiPriority w:val="99"/><w:semiHidden/><w:unhideWhenUsed/><w:tblPr><w:tblInd w:w="0" w:type="dxa"/><w:tblCellMar><w:top w:w="0" w:type="dxa"/>\
            <w:left w:w="108" w:type="dxa"/><w:bottom w:w="0" w:type="dxa"/><w:right w:w="108" w:type="dxa"/></w:tblCellMar></w:tblPr>
            """, isDefault: true)
        result += style("numbering", "NoList", "No List", "<w:uiPriority w:val=\"99\"/><w:semiHidden/><w:unhideWhenUsed/>", isDefault: true)
        for (index, size) in [40, 32, 28, 26, 24, 22].enumerated() {
            result += style("paragraph", "Heading\(index + 1)", "heading \(index + 1)", body + """
                <w:uiPriority w:val="9"/><w:qFormat/><w:pPr><w:keepNext/><w:keepLines/><w:spacing w:before="\(index == 0 ? 360 : 240)" w:after="80"/><w:outlineLvl w:val="\(index)"/></w:pPr>\
                <w:rPr><w:b/><w:bCs/><w:sz w:val="\(size)"/><w:szCs w:val="\(size)"/></w:rPr>
                """)
        }
        result += style("paragraph", "Title", "Title", body + """
            <w:uiPriority w:val="10"/><w:qFormat/><w:pPr><w:spacing w:after="120" w:line="240" w:lineRule="auto"/></w:pPr><w:rPr><w:b/><w:bCs/><w:sz w:val="56"/><w:szCs w:val="56"/></w:rPr>
            """)
        result += style("paragraph", "ListParagraph", "List Paragraph", "<w:basedOn w:val=\"Normal\"/><w:uiPriority w:val=\"34\"/><w:qFormat/><w:pPr><w:ind w:left=\"720\"/><w:contextualSpacing/></w:pPr>")
        result += style("paragraph", "Quote", "Quote", body + "<w:uiPriority w:val=\"29\"/><w:qFormat/><w:pPr><w:ind w:left=\"567\" w:right=\"567\"/></w:pPr><w:rPr><w:i/><w:iCs/><w:color w:val=\"595959\"/></w:rPr>")
        result += style("character", "Hyperlink", "Hyperlink", "<w:basedOn w:val=\"DefaultParagraphFont\"/><w:uiPriority w:val=\"99\"/><w:unhideWhenUsed/><w:rPr><w:color w:val=\"0563C1\"/><w:u w:val=\"single\"/></w:rPr>")
        let borders = ["top", "left", "bottom", "right", "insideH", "insideV"].map { "<w:\($0) w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"auto\"/>" }.joined()
        result += style("table", "TableGrid", "Table Grid", "<w:basedOn w:val=\"TableNormal\"/><w:uiPriority w:val=\"39\"/><w:tblPr><w:tblBorders>\(borders)</w:tblBorders></w:tblPr>")
        return result
    }
}

extension WordFile {
    /// 正文里的每一段，表格里的也在内，从上到下。
    public var bodyParagraphs: [Int] { body.map { Self.paragraphs(in: $0).map(\.id) } ?? [] }

    /// 正文的第一段。
    public var firstParagraph: Int? { body.flatMap { Self.paragraphs(in: $0).first?.id } }
}
