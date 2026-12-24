import Foundation
import ImageIO
import SkyOPC
import UniformTypeIdentifiers

extension WordFile {
    /// 一张图：Word 认得的格式照原字节放进去，别的（HEIC、WebP）由界面那边先转好。
    private struct Picture {
        let type: String
        let pathExtension: String
        /// EMU（一英寸 914400）。
        let width: Int
        let height: Int

        init?(_ data: Data) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil), let identifier = CGImageSourceGetType(source) as String?,
                  let kind = [UTType.png: ("image/png", "png"), .jpeg: ("image/jpeg", "jpeg"), .gif: ("image/gif", "gif"),
                              .bmp: ("image/bmp", "bmp"), .tiff: ("image/tiff", "tiff")][UTType(identifier) ?? .data],
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int, let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int,
                  pixelWidth > 0, pixelHeight > 0 else { return nil }
            (type, pathExtension) = kind
            let dpi = min(1_200, max(72, properties[kCGImagePropertyDPIWidth] as? Double ?? 96))
            // 手机拍的照片像素是躺着存的，另记着要转多少。
            let isTurned = (properties[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
            let size = (Double(pixelWidth) / dpi * 914_400, Double(pixelHeight) / dpi * 914_400)
            (width, height) = isTurned ? (Int(size.1), Int(size.0)) : (Int(size.0), Int(size.1))
        }
    }

    /// 在光标处插一张图，比正文宽的缩到正文那么宽。
    public mutating func insertImage(_ data: Data, description: String, in selection: WordSelection) throws -> WordPoint {
        guard let picture = Picture(data) else { throw WordEditError.unsupportedImage }
        let point = try delete(selection)
        let (first, _) = try editable(point.paragraph)
        guard first.part == main, let names = names(in: main), let root = trees[main]?.root else { throw WordEditError.unsupportedPlace }
        let number = added.count + 1
        let name = newPartName("media/image-skyfolio\(number)", picture.pathExtension)
        add(OPCPackage.NewPart(name: name, data: data))
        try declareContentType(picture.type, extension: picture.pathExtension)
        let relationship = try addRelationship(type: "image", target: String(name.dropFirst(folder.count)))
        let limit = textWidth * 635
        let scale = picture.width > limit ? Double(limit) / Double(picture.width) : 1
        let (width, height) = (max(1, Int(Double(picture.width) * scale)), max(1, Int(Double(picture.height) * scale)))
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
        return WordPoint(paragraph: point.paragraph, offset: point.offset + 1)
    }

    private static func largestDrawingID(in element: MarkupElement) -> Int {
        let own = element.local == "docPr" ? element["id"].flatMap(Int.init).flatMap { $0 < 1_000_000_000 ? $0 : nil } ?? 0 : 0
        return element.elements.reduce(own) { max($0, largestDrawingID(in: $1)) }
    }

    /// 某个部件里引用的图片的字节（正文里的图、页眉里的图）。新插进来还没存盘的也找得到。
    public func image(_ relationship: String, in part: String) -> Data? {
        guard let target = relationships(of: part).first(where: { $0.id == relationship && !$0.isExternal })?.target else { return nil }
        return added.first { $0.name == target }?.data ?? (try? package.data(target, maxBytes: 32 * 1024 * 1024))
    }
}
