import Foundation
import SkyOPC

extension WordFile {
    /// 在光标处插一张图，比正文宽的缩到正文那么宽。
    public mutating func insertImage(_ data: Data, description: String, in selection: RichSelection) throws -> RichPoint {
        guard let picture = RichPicture(data) else { throw EditError.unsupportedImage }
        let point = try delete(selection)
        let (first, _) = try editable(point.paragraph)
        guard first.part == main, let names = names(in: main), let root = draft.root(main) else { throw EditError.unsupportedPlace }
        let name = draft.newPartName(folder + "media/image-skyfolio", picture.pathExtension)
        draft.add(data, as: name)
        try draft.declare(picture.type, for: name, byExtension: true)
        let relationship = try draft.connect(main, to: name, type: "image")
        let (width, height) = picture.fitted(width: textWidth * 635)
        let id = Self.largestDrawingID(in: root) + 1
        let isStrict = wordNamespace.hasPrefix("http://purl.oclc.org/")
        func namespace(_ transitional: String, _ strict: String) -> String { isStrict ? "http://purl.oclc.org/ooxml/" + strict : "http://schemas.openxmlformats.org/" + transitional }
        let picturePart = namespace("drawingml/2006/picture", "drawingml/picture"), drawing = namespace("drawingml/2006/main", "drawingml/main")
        func quoted(_ text: String) -> String {
            var bytes: [UInt8] = []
            MarkupEscaping.append(text, inAttribute: true, to: &bytes)
            return String(decoding: bytes, as: UTF8.self)
        }
        // 用到的前缀都声明在图自己身上，不指望根元素上有。
        let xml = """
            <wp:inline xmlns:wp="\(namespace("drawingml/2006/wordprocessingDrawing", "drawingml/wordprocessingDrawing"))" distT="0" distB="0" distL="0" distR="0">\
            <wp:extent cx="\(width)" cy="\(height)"/><wp:docPr id="\(id)" name="Picture \(id)" descr="\(quoted(description))"/>\
            <wp:cNvGraphicFramePr><a:graphicFrameLocks xmlns:a="\(drawing)" noChangeAspect="1"/></wp:cNvGraphicFramePr>\
            <a:graphic xmlns:a="\(drawing)"><a:graphicData uri="\(picturePart)"><pic:pic xmlns:pic="\(picturePart)">\
            <pic:nvPicPr><pic:cNvPr id="\(id)" name="Picture \(id)"/><pic:cNvPicPr/></pic:nvPicPr>\
            <pic:blipFill><a:blip xmlns:r="\(namespace("officeDocument/2006/relationships", "officeDocument/relationships"))" r:embed="\(relationship)"/>\
            <a:stretch><a:fillRect/></a:stretch></pic:blipFill>\
            <pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(width)" cy="\(height)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr>\
            </pic:pic></a:graphicData></a:graphic></wp:inline>
            """
        let inline = try MarkupTree(Data(xml.utf8)).root
        var (place, content) = try editable(point.paragraph)
        content.insertObject(names.make("drawing", [], [.element(inline)]), at: point.offset)
        replace(place, with: [.element(content.rebuilt())])
        return RichPoint(paragraph: point.paragraph, offset: point.offset + 1)
    }

    private static func largestDrawingID(in element: MarkupElement) -> Int {
        let own = element.local == "docPr" ? element["id"].flatMap(Int.init).flatMap { $0 < 1_000_000_000 ? $0 : nil } ?? 0 : 0
        return element.elements.reduce(own) { max($0, largestDrawingID(in: $1)) }
    }
}
