import CoreGraphics
import Foundation

/// 只画着标注的一份小 PDF，由系统来画：字体子集、图片、颜色都交给它，再把画好的搬进原文件。
/// 所有页画在同一份里，共用的字体和图片只存一份。
struct PDFOverlay {
    struct Layer {
        /// 页面坐标里的 [0, 0, 宽, 高]，左下角原点。
        let size: CGSize
        /// 用户看到的坐标：左上角原点、y 向下。
        let draw: (CGContext) throws -> Void
    }

    static func file(_ layers: [Layer]) throws -> PDFObjectReader? {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: nil, nil) else { return nil }
        for layer in layers {
            try Task.checkCancellation()
            var box = CGRect(origin: .zero, size: layer.size)
            context.beginPDFPage([kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)] as CFDictionary)
            context.translateBy(x: 0, y: layer.size.height)
            context.scaleBy(x: 1, y: -1)
            try layer.draw(context)
            context.endPDFPage()
        }
        context.closePDF()
        return PDFObjectReader(data as Data, trusted: true)
    }

    /// 把一层放进 update，返回那个 Form：自己带着字体，只等摆上去。matrix 是这一层的坐标 → 页面坐标，area 是要露出来的一块（层里的坐标）。
    static func form(_ page: PDFObjectReader.Page, importer: inout PDFObjectImporter, area: CGRect, matrix: CGAffineTransform,
                     into update: inout PDFUpdate) -> PDFSyntax.Reference? {
        guard let contents = PDFSyntax.Reference(page.value("Contents")), let (dictionary, raw) = importer.source.stream(of: contents),
              let resources = page.value("Resources").flatMap({ importer.bring($0, into: &update) }) else { return nil }
        var form = PDFSyntax.Dictionary()
        form["Type"] = Data("/XObject".utf8)
        form["Subtype"] = Data("/Form".utf8)
        form["BBox"] = numbers([area.minX, area.minY, area.maxX, area.maxY])
        form["Matrix"] = numbers([matrix.a, matrix.b, matrix.c, matrix.d, matrix.tx, matrix.ty])
        form["Resources"] = resources
        let reference = update.reserve()
        if let plain = importer.actualText.cleaned(page) {
            update.set(reference, stream: plain, form)
        } else {
            // 压缩方式照抄，内容不用解开。
            for key in ["Filter", "DecodeParms"] { form[key] = dictionary[key].flatMap(importer.source.resolved) }
            update.set(reference, stream: raw, form)
        }
        return reference
    }

    static func numbers(_ values: [CGFloat]) -> Data {
        PDFSyntax.list(values.map { value in
            // PDF 不认 1e-16 这种写法。
            Data(String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), Double(value)).utf8)
        })
    }
}
