import Foundation
import SkyOPC
import SkyZip

/// 新建的演示文稿：16:9，一套母版，五个常用版式。部件照 ECMA-376 的最少要求写全，PowerPoint、Keynote、WPS 都要这些。
public enum BlankPresentation {
    /// `markdown` 是空的就只有一张标题页；写了的话，每个一级、二级标题一页。
    public static func data(markdown: String = "") throws -> Data {
        var file = try SlideFile(package())
        let blocks = RichMarkdown.blocks(markdown)
        try file.addSlides(blocks, after: nil)
        if file.slides.isEmpty { try file.addSlide(after: nil, layout: file.layouts.first?.part) }
        return try file.encoded()
    }

    /// 一页都没有的壳。
    static func package() throws -> Data {
        var zip = ZipWriter()
        for (name, text) in parts() { try zip.addFile(name, contents: Data(("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n" + text).utf8)) }
        return zip.finished()
    }

    private static let namespaces = "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\""
    private static let width = 12_192_000, height = 6_858_000

    private struct Layout {
        let name: String, type: String
        let holders: [(name: String, attributes: String, frame: (Int, Int, Int, Int)?, body: String, list: String)]
    }

    private static let layouts: [Layout] = [
        Layout(name: "Title Slide", type: "title", holders: [
            ("Title 1", "type=\"ctrTitle\"", (1_524_000, 1_122_363, 9_144_000, 2_387_600), "<a:bodyPr anchor=\"b\"/>", "<a:lvl1pPr algn=\"ctr\"><a:defRPr sz=\"6000\"/></a:lvl1pPr>"),
            ("Subtitle 2", "type=\"subTitle\" idx=\"1\"", (1_524_000, 3_602_038, 9_144_000, 1_655_762), "<a:bodyPr/>",
             (1...5).map { "<a:lvl\($0)pPr marL=\"0\" indent=\"0\" algn=\"ctr\"><a:buNone/><a:defRPr sz=\"\($0 == 1 ? 2400 : 2000)\"/></a:lvl\($0)pPr>" }.joined()),
        ]),
        Layout(name: "Title and Content", type: "obj", holders: [("Title 1", "type=\"title\"", nil, "<a:bodyPr/>", ""), ("Content Placeholder 2", "idx=\"1\"", nil, "<a:bodyPr/>", "")]),
        Layout(name: "Section Header", type: "secHead", holders: [
            ("Title 1", "type=\"title\"", (831_850, 1_709_738, 10_515_600, 2_852_737), "<a:bodyPr anchor=\"b\"/>", "<a:lvl1pPr><a:defRPr sz=\"6000\"/></a:lvl1pPr>"),
            ("Text Placeholder 2", "type=\"body\" idx=\"1\"", (831_850, 4_589_463, 10_515_600, 1_500_187), "<a:bodyPr/>", "<a:lvl1pPr marL=\"0\" indent=\"0\"><a:buNone/><a:defRPr sz=\"2400\"/></a:lvl1pPr>"),
        ]),
        Layout(name: "Two Content", type: "twoObj", holders: [
            ("Title 1", "type=\"title\"", nil, "<a:bodyPr/>", ""), ("Content Placeholder 2", "sz=\"half\" idx=\"1\"", (838_200, 1_825_625, 5_181_600, 4_351_338), "<a:bodyPr/>", ""),
            ("Content Placeholder 3", "sz=\"half\" idx=\"2\"", (6_172_200, 1_825_625, 5_181_600, 4_351_338), "<a:bodyPr/>", ""),
        ]),
        Layout(name: "Title Only", type: "titleOnly", holders: [("Title 1", "type=\"title\"", nil, "<a:bodyPr/>", "")]),
        Layout(name: "Blank", type: "blank", holders: []),
    ]

    private static func shape(_ id: Int, _ name: String, _ holder: String, _ frame: (Int, Int, Int, Int)?, _ body: String, list: String = "", text: String = "") -> String {
        let place = frame.map { "<a:xfrm><a:off x=\"\($0.0)\" y=\"\($0.1)\"/><a:ext cx=\"\($0.2)\" cy=\"\($0.3)\"/></a:xfrm>" } ?? ""
        return "<p:sp><p:nvSpPr><p:cNvPr id=\"\(id)\" name=\"\(name)\"/><p:cNvSpPr><a:spLocks noGrp=\"1\"/></p:cNvSpPr><p:nvPr><p:ph \(holder)/></p:nvPr></p:nvSpPr><p:spPr>\(place)</p:spPr>"
            + "<p:txBody>\(body)\(list.isEmpty ? "<a:lstStyle/>" : "<a:lstStyle>\(list)</a:lstStyle>")\(text.isEmpty ? "<a:p/>" : text)</p:txBody></p:sp>"
    }

    private static let group = "<p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"0\" cy=\"0\"/><a:chOff x=\"0\" y=\"0\"/><a:chExt cx=\"0\" cy=\"0\"/></a:xfrm></p:grpSpPr>"
    private static let hint = "<a:p><a:r><a:rPr lang=\"en-US\"/><a:t>Click to edit text</a:t></a:r></a:p>"

    private static func levels(_ sizes: [Int], left: (Int) -> Int, indent: Int, bullet: String, before: (Int) -> String, spacing: Int = 90_000, font: String) -> String {
        (1...9).map { level in
            let size = sizes[min(level, sizes.count) - 1]
            return "<a:lvl\(level)pPr marL=\"\(left(level))\" indent=\"\(indent)\" algn=\"l\" defTabSz=\"914400\" rtl=\"0\" eaLnBrk=\"1\" latinLnBrk=\"0\" hangingPunct=\"1\"><a:lnSpc><a:spcPct val=\"\(spacing)\"/></a:lnSpc>\(before(level))\(bullet)"
                + "<a:defRPr sz=\"\(size)\" kern=\"1200\"><a:solidFill><a:schemeClr val=\"tx1\"/></a:solidFill><a:latin typeface=\"\(font)-lt\"/><a:ea typeface=\"\(font)-ea\"/><a:cs typeface=\"\(font)-cs\"/></a:defRPr></a:lvl\(level)pPr>"
        }.joined()
    }

    private static let plainLevels = levels([1_800], left: { ($0 - 1) * 457_200 }, indent: 0, bullet: "", before: { _ in "" }, spacing: 100_000, font: "+mn")

    private static func parts() -> [(String, String)] {
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
        func relationships(_ items: [(String, String)]) -> String {
            "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" + items.enumerated().map {
                "<Relationship Id=\"rId\($0 + 1)\" Type=\"\($1.0.contains(":") ? $1.0 : office + $1.0)\" Target=\"\($1.1)\"/>"
            }.joined() + "</Relationships>"
        }
        let type = "application/vnd.openxmlformats-officedocument.presentationml."
        let overrides = [("/ppt/presentation.xml", type + "presentation.main+xml"), ("/ppt/slideMasters/slideMaster1.xml", type + "slideMaster+xml"), ("/ppt/theme/theme1.xml", "application/vnd.openxmlformats-officedocument.theme+xml"),
                         ("/ppt/presProps.xml", type + "presProps+xml"), ("/ppt/viewProps.xml", type + "viewProps+xml"), ("/ppt/tableStyles.xml", type + "tableStyles+xml"),
                         ("/docProps/core.xml", "application/vnd.openxmlformats-package.core-properties+xml"), ("/docProps/app.xml", "application/vnd.openxmlformats-officedocument.extended-properties+xml")]
            + layouts.indices.map { ("/ppt/slideLayouts/slideLayout\($0 + 1).xml", type + "slideLayout+xml") }
        var result = [
            ("[Content_Types].xml", "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                + overrides.map { "<Override PartName=\"\($0.0)\" ContentType=\"\($0.1)\"/>" }.joined() + "</Types>"),
            ("_rels/.rels", relationships([("officeDocument", "ppt/presentation.xml"), ("http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties", "docProps/core.xml"), ("extended-properties", "docProps/app.xml")])),
            ("docProps/core.xml", "<cp:coreProperties xmlns:cp=\"http://schemas.openxmlformats.org/package/2006/metadata/core-properties\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:dcterms=\"http://purl.org/dc/terms/\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\"/>"),
            ("docProps/app.xml", "<Properties xmlns=\"http://schemas.openxmlformats.org/officeDocument/2006/extended-properties\"><Application>SkyFolio</Application></Properties>"),
            ("ppt/presentation.xml", "<p:presentation \(namespaces) saveSubsetFonts=\"1\"><p:sldMasterIdLst><p:sldMasterId id=\"2147483648\" r:id=\"rId1\"/></p:sldMasterIdLst><p:sldSz cx=\"\(width)\" cy=\"\(height)\"/><p:notesSz cx=\"6858000\" cy=\"9144000\"/><p:defaultTextStyle>\(plainLevels)</p:defaultTextStyle></p:presentation>"),
            ("ppt/_rels/presentation.xml.rels", relationships([("slideMaster", "slideMasters/slideMaster1.xml"), ("theme", "theme/theme1.xml"), ("presProps", "presProps.xml"), ("viewProps", "viewProps.xml"), ("tableStyles", "tableStyles.xml")])),
            ("ppt/presProps.xml", "<p:presentationPr \(namespaces)/>"), ("ppt/viewProps.xml", "<p:viewPr \(namespaces)/>"),
            ("ppt/tableStyles.xml", "<a:tblStyleLst xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" def=\"{5C22544A-7EE6-4342-B048-85BDC9FD1C3A}\"/>"),
            ("ppt/theme/theme1.xml", theme),
            ("ppt/slideMasters/slideMaster1.xml", master),
            ("ppt/slideMasters/_rels/slideMaster1.xml.rels", relationships(layouts.indices.map { ("slideLayout", "../slideLayouts/slideLayout\($0 + 1).xml") } + [("theme", "../theme/theme1.xml")])),
        ]
        for (index, layout) in layouts.enumerated() {
            let shapes = layout.holders.enumerated().map { shape($0 + 2, $1.name, $1.attributes, $1.frame, $1.body, list: $1.list, text: hint) }.joined()
            result.append(("ppt/slideLayouts/slideLayout\(index + 1).xml", "<p:sldLayout \(namespaces) type=\"\(layout.type)\" preserve=\"1\"><p:cSld name=\"\(layout.name)\"><p:spTree>\(group)\(shapes)</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>"))
            result.append(("ppt/slideLayouts/_rels/slideLayout\(index + 1).xml.rels", relationships([("slideMaster", "../slideMasters/slideMaster1.xml")])))
        }
        return result
    }

    private static let colorMap = "bg1=\"lt1\" tx1=\"dk1\" bg2=\"lt2\" tx2=\"dk2\" accent1=\"accent1\" accent2=\"accent2\" accent3=\"accent3\" accent4=\"accent4\" accent5=\"accent5\" accent6=\"accent6\" hlink=\"hlink\" folHlink=\"folHlink\""

    private static var master: String {
        let title = levels([4_400], left: { _ in 0 }, indent: 0, bullet: "<a:buNone/>", before: { _ in "<a:spcBef><a:spcPct val=\"0\"/></a:spcBef>" }, font: "+mj")
        let body = levels([2_800, 2_400, 2_000, 1_800], left: { 228_600 + ($0 - 1) * 457_200 }, indent: -228_600, bullet: "<a:buFont typeface=\"Arial\"/><a:buChar char=\"•\"/>",
                          before: { "<a:spcBef><a:spcPts val=\"\($0 == 1 ? 1000 : 500)\"/></a:spcBef>" }, font: "+mn")
        return "<p:sldMaster \(namespaces)><p:cSld><p:bg><p:bgRef idx=\"1001\"><a:schemeClr val=\"bg1\"/></p:bgRef></p:bg><p:spTree>\(group)"
            + shape(2, "Title Placeholder 1", "type=\"title\"", (838_200, 365_125, 10_515_600, 1_325_563), "<a:bodyPr vert=\"horz\" lIns=\"91440\" tIns=\"45720\" rIns=\"91440\" bIns=\"45720\" rtlCol=\"0\" anchor=\"ctr\"><a:normAutofit/></a:bodyPr>", text: hint)
            + shape(3, "Text Placeholder 2", "type=\"body\" idx=\"1\"", (838_200, 1_825_625, 10_515_600, 4_351_338), "<a:bodyPr vert=\"horz\" lIns=\"91440\" tIns=\"45720\" rIns=\"91440\" bIns=\"45720\" rtlCol=\"0\"><a:normAutofit/></a:bodyPr>", text: hint)
            + "</p:spTree></p:cSld><p:clrMap \(colorMap)/><p:sldLayoutIdLst>" + layouts.indices.map { "<p:sldLayoutId id=\"\(2_147_483_649 + $0)\" r:id=\"rId\($0 + 1)\"/>" }.joined()
            + "</p:sldLayoutIdLst><p:txStyles><p:titleStyle>\(title)</p:titleStyle><p:bodyStyle>\(body)</p:bodyStyle><p:otherStyle>\(plainLevels)</p:otherStyle></p:txStyles></p:sldMaster>"
    }

    private static var theme: String {
        let colors = [("dk1", "<a:sysClr val=\"windowText\" lastClr=\"000000\"/>"), ("lt1", "<a:sysClr val=\"window\" lastClr=\"FFFFFF\"/>")]
            + [("dk2", "44546A"), ("lt2", "E7E6E6"), ("accent1", "4472C4"), ("accent2", "ED7D31"), ("accent3", "A5A5A5"), ("accent4", "FFC000"), ("accent5", "5B9BD5"), ("accent6", "70AD47"), ("hlink", "0563C1"), ("folHlink", "954F72")]
                .map { ($0.0, "<a:srgbClr val=\"\($0.1)\"/>") }
        func font(_ latin: String, _ chinese: String) -> String {
            "<a:latin typeface=\"\(latin)\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/><a:font script=\"Hans\" typeface=\"\(chinese)\"/><a:font script=\"Hant\" typeface=\"新細明體\"/><a:font script=\"Jpan\" typeface=\"游ゴシック\"/><a:font script=\"Hang\" typeface=\"맑은 고딕\"/>"
        }
        let fill = "<a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill>"
        let line = [6_350, 12_700, 19_050].map { "<a:ln w=\"\($0)\" cap=\"flat\" cmpd=\"sng\" algn=\"ctr\">\(fill)<a:prstDash val=\"solid\"/><a:miter lim=\"800000\"/></a:ln>" }.joined()
        let effect = "<a:effectStyle><a:effectLst/></a:effectStyle>"
        return "<a:theme xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" name=\"Office Theme\"><a:themeElements><a:clrScheme name=\"Office\">" + colors.map { "<a:\($0.0)>\($0.1)</a:\($0.0)>" }.joined()
            + "</a:clrScheme><a:fontScheme name=\"Office\"><a:majorFont>\(font("Calibri Light", "等线 Light"))</a:majorFont><a:minorFont>\(font("Calibri", "等线"))</a:minorFont></a:fontScheme>"
            + "<a:fmtScheme name=\"Office\"><a:fillStyleLst>\(fill + fill + fill)</a:fillStyleLst><a:lnStyleLst>\(line)</a:lnStyleLst><a:effectStyleLst>\(effect + effect + effect)</a:effectStyleLst><a:bgFillStyleLst>\(fill + fill + fill)</a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>"
    }

    /// 备注母版：上面一张幻灯片的缩图，下面写字的地方。
    static func notesMaster(like root: MarkupElement, names: SlideNames) -> MarkupElement {
        let declared = root.attributes.filter { $0.name.hasPrefix("xmlns") && [.drawing, .presentation, .relationships].contains(OfficeNamespace($0.value)) }
        let text = "<x \(namespaces)><p:cSld><p:bg><p:bgRef idx=\"1001\"><a:schemeClr val=\"bg1\"/></p:bgRef></p:bg><p:spTree>\(group)"
            + "<p:sp><p:nvSpPr><p:cNvPr id=\"2\" name=\"Slide Image Placeholder 1\"/><p:cNvSpPr><a:spLocks noGrp=\"1\" noRot=\"1\" noChangeAspect=\"1\"/></p:cNvSpPr><p:nvPr><p:ph type=\"sldImg\" idx=\"2\"/></p:nvPr></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"685800\" y=\"1143000\"/><a:ext cx=\"5486400\" cy=\"3086100\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom><a:noFill/><a:ln w=\"12700\"><a:solidFill><a:prstClr val=\"black\"/></a:solidFill></a:ln></p:spPr></p:sp>"
            + shape(3, "Notes Placeholder 2", "type=\"body\" sz=\"quarter\" idx=\"3\"", (685_800, 4_400_550, 5_486_400, 3_600_450), "<a:bodyPr/>", text: hint)
            + "</p:spTree></p:cSld><p:clrMap \(colorMap)/><p:notesStyle>\(levels([1_200], left: { ($0 - 1) * 457_200 }, indent: 0, bullet: "", before: { _ in "" }, spacing: 100_000, font: "+mn"))</p:notesStyle></x>"
        let content = (try? MarkupTree(Data(text.utf8)))?.root.children ?? []
        // 前缀换成这份文件自己的。
        func named(_ element: MarkupElement) -> MarkupElement {
            let name = (element.namespace == .drawing ? names.drawing : names.presentation) + element.local
            return MarkupElement(name, element.namespace, element.attributes, element.children.map { node in node.element.map { .element(named($0)) } ?? node })
        }
        return MarkupElement(names.presentation + "notesMaster", .presentation, declared, content.map { node in node.element.map { .element(named($0)) } ?? node })
    }
}
