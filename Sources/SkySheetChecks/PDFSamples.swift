import Foundation

/// 直接写 PDF 语法。样例和自检要的东西（命名目标、签名栏、原点不在 0 的 mediaBox、各种旋转写法）
/// 用系统的画图接口造不出来；手写还有一个好处：每次生成的字节都一样，样例可以逐字节核对。
struct RawPDF {
    private(set) var objects: [Data] = []
    let pageTree: Int
    private var pages: [Int] = []
    /// 页树中间还有一层时，底下一共几页。不写就是 reservePages 占的那几个。
    var leafCount: Int?
    /// 字体资源：F1 Helvetica、F2 粗体、F3 中文。都不内嵌字体文件，由系统替换。
    let fonts: String

    init() {
        objects = [
            Data(),
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>".utf8),
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>".utf8),
            Data("""
            << /Type /Font /Subtype /Type0 /BaseFont /STSong-Light /Encoding /UniGB-UCS2-H /DescendantFonts [\
            << /Type /Font /Subtype /CIDFontType0 /BaseFont /STSong-Light /DW 1000 \
            /CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) /Supplement 4 >> \
            /FontDescriptor << /Type /FontDescriptor /FontName /STSong-Light /Flags 6 /FontBBox [-25 -254 1000 880] \
            /ItalicAngle 0 /Ascent 880 /Descent -120 /CapHeight 880 /StemV 93 >> >>] >>
            """.utf8)
        ]
        pageTree = 1
        fonts = "/Font << /F1 2 0 R /F2 3 0 R /F3 4 0 R >>"
    }

    /// 返回对象号，别处写成「号 0 R」引用。
    mutating func add(_ body: String = "null") -> Int {
        objects.append(Data(body.utf8))
        return objects.count
    }

    mutating func set(_ number: Int, _ body: String) { set(number, Data(body.utf8)) }
    mutating func set(_ number: Int, _ body: Data) { objects[number - 1] = body }

    mutating func stream(_ body: Data, _ dictionary: String = "") -> Int {
        objects.append(Data("<< \(dictionary) /Length \(body.count) >>\nstream\n".utf8) + body + Data("\nendstream".utf8))
        return objects.count
    }

    /// 先占好页的对象号，链接和目录才能指到后面的页。
    mutating func reservePages(_ count: Int) -> [Int] {
        pages = (0..<count).map { _ in add() }
        return pages
    }

    mutating func page(_ number: Int, _ attributes: String, content: String, resources: String = "", annotations: [Int] = []) {
        let contents = stream(Data(content.utf8))
        let list = annotations.isEmpty ? "" : " /Annots [\(annotations.map { "\($0) 0 R" }.joined(separator: " "))]"
        set(number, "<< /Type /Page /Parent \(pageTree) 0 R \(attributes) /Contents \(contents) 0 R /Resources << \(fonts) \(resources) >>\(list) >>")
    }

    mutating func finish(catalog: String = "", info: String = "") -> Data {
        let (root, information) = close(catalog: catalog, info: info)
        var output = Data("%PDF-1.6\n%".utf8) + Data([0xE2, 0xE3, 0xCF, 0xD3, 0x0A])
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(output.count)
            output += Data("\(index + 1) 0 obj\n".utf8) + object + Data("\nendobj\n".utf8)
        }
        let table = output.count
        output += Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8)
        for offset in offsets { output += Data(String(format: "%010d 00000 n \n", offset).utf8) }
        output += Data("trailer\n<< /Size \(objects.count + 1) /Root \(root) 0 R /Info \(information) 0 R >>\nstartxref\n\(table)\n%%EOF\n".utf8)
        return output
    }

    /// 补上页树、目录对象和文件信息，返回后两个的号。
    mutating func close(catalog: String = "", info: String = "") -> (root: Int, info: Int) {
        set(pageTree, "<< /Type /Pages /Kids [\(pages.map { "\($0) 0 R" }.joined(separator: " "))] /Count \(leafCount ?? pages.count) >>")
        return (add("<< /Type /Catalog /Pages \(pageTree) 0 R \(catalog) >>"), add("<< \(info) >>"))
    }

    /// 一行字。matrix 默认正着放；转过的页要配上转的方向，才是用户看到的正字。
    static func text(_ string: String, x: Double, y: Double, size: Double, font: String = "F1", turned: Bool = false) -> String {
        let matrix = turned ? "0 1 -1 0" : "1 0 0 1"
        let shown = string.allSatisfy(\.isASCII)
            ? "(" + string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "(", with: "\\(")
                .replacingOccurrences(of: ")", with: "\\)") + ")"
            : "<" + string.utf16.map { String(format: "%04X", $0) }.joined() + ">"
        return "BT /\(font) \(size) Tf \(matrix) \(x) \(y) Tm \(shown) Tj ET\n"
    }
}

/// `Fixtures/Documents/HarborGuide.pdf` 就是这里生成的（`SkySheetChecks --write-pdf-sample <路径>`），自检逐字节核对两边一致。
/// 四页：网址链接、页内链接、表单和批注；转 90 度的表；有裁剪框、原点不在 0 的页；只有图、没有文字层的页。
func harborGuidePDF() -> Data {
    var (pdf, catalog, info) = harborGuide()
    return pdf.finish(catalog: catalog, info: info)
}

/// 同一份样例，还没写成文件：换不同的 xref 写法用。
func harborGuide() -> (pdf: RawPDF, catalog: String, info: String) {
    var pdf = RawPDF()
    let pages = pdf.reservePages(4)
    let text = RawPDF.text

    let look = pdf.stream(Data("0.93 0.96 1 rg 0 0 200 24 re f 0 g BT /F1 12 Tf 6 8 Td (MV Lantern) Tj ET".utf8),
                          "/Type /XObject /Subtype /Form /BBox [0 0 200 24] /Resources << \(pdf.fonts) >>")
    let field = pdf.add("""
    << /Type /Annot /Subtype /Widget /FT /Tx /T (vessel) /V (MV Lantern) /DA (/F1 12 Tf 0 g) /F 4 \
    /Rect [140 520 340 544] /P \(pages[0]) 0 R /AP << /N \(look) 0 R >> >>
    """)
    let web = pdf.add("""
    << /Type /Annot /Subtype /Link /Rect [60 470 230 488] /Border [0 0 0] /A << /S /URI /URI (https://example.com/harbor) >> >>
    """)
    let jump = pdf.add("<< /Type /Annot /Subtype /Link /Rect [60 440 230 458] /Border [0 0 0] /Dest [\(pages[2]) 0 R /XYZ 130 910 0] >>")
    let note = pdf.add("""
    << /Type /Annot /Subtype /Text /Rect [500 760 520 780] /Name /Comment /F 4 /C [1 0.8 0.2] /T (Harbor Office) \
    /M (D:20261201090000Z) /Contents (Check the tide table before printing.) >>
    """)
    pdf.page(pages[0], "/MediaBox [0 0 595 842]", content:
        text("Harbor Pilot Guide", 60, 760, 26, "F2", false)
        + text("港口引航手册", 60, 725, 18, "F3", false)
        + text("Ships longer than 120 metres take a pilot at the", 60, 680, 13, "F1", false)
        + text("outer buoy. The pilot boat leaves the east quay", 60, 664, 13, "F1", false)
        + text("one hour before high water.", 60, 648, 13, "F1", false)
        + text("Small craft keep to the south channel and listen", 60, 616, 13, "F1", false)
        + text("on channel 12.", 60, 600, 13, "F1", false)
        + text("Vessel", 60, 528, 13, "F1", false)
        + "0 0 0.8 rg\n" + text("Harbor office website", 60, 474, 13, "F1", false)
        + text("Go to signal stations", 60, 444, 13, "F1", false),
        annotations: [field, web, jump, note])

    // 页面本身是竖的，/Rotate 90 以后横着看；字沿页面的 y 方向写，用户看到的才是正的。
    let rows = [("Berth", "Vessel", "Arrives"), ("North 1", "MV Lantern", "06:40"), ("North 2", "MV Heron", "09:15"), ("East 4", "Barge 27", "13:30")]
    var schedule = text("Berth schedule", 65, 60, 24, "F2", true)
    for (index, row) in rows.enumerated() {
        let x = 120.0 + Double(index) * 28, font = index == 0 ? "F2" : "F1"
        schedule += text(row.0, x, 60, 14, font, true) + text(row.1, x, 220, 14, font, true) + text(row.2, x, 420, 14, font, true)
        schedule += "0.7 G \(x + 9) 60 m \(x + 9) 520 l S\n"
    }
    pdf.page(pages[1], "/MediaBox [0 0 595 842] /Rotate 90", content: schedule)

    let back = pdf.add("<< /Type /Annot /Subtype /Link /Rect [160 640 300 658] /Border [0 0 0] /A << /S /GoTo /D (cover) >> >>")
    pdf.page(pages[2], "/MediaBox [100 200 600 950] /CropBox [130 240 570 910]", content:
        "0.85 0.92 1 rg 130 850 440 60 re f 0 g\n"
        + text("Signal stations", 160, 870, 22, "F2", false)
        + text("North light: white, two flashes every ten seconds.", 160, 800, 13, "F1", false)
        + text("South light: red, steady.", 160, 770, 13, "F1", false)
        + text("雾天每两分钟鸣笛一次。", 160, 730, 14, "F3", false)
        + "0 0 0.8 rg\n" + text("Back to the cover", 160, 644, 13, "F1", false),
        annotations: [back])

    let chart = pdf.stream(runLength(harborChart), """
    /Type /XObject /Subtype /Image /Width 240 /Height 320 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /RunLengthDecode
    """)
    pdf.page(pages[3], "/MediaBox [0 0 480 640]", content: "q 480 0 0 640 0 0 cm /Chart Do Q", resources: "/XObject << /Chart \(chart) 0 R >>")

    let outline = pdf.add(), items = (0..<5).map { _ in pdf.add() }
    pdf.set(outline, "<< /Type /Outlines /First \(items[0]) 0 R /Last \(items[4]) 0 R /Count 5 >>")
    pdf.set(items[0], "<< /Title (Cover) /Parent \(outline) 0 R /Next \(items[1]) 0 R /Dest [\(pages[0]) 0 R /XYZ 0 842 0] >>")
    pdf.set(items[1], "<< /Title (Berth schedule) /Parent \(outline) 0 R /Prev \(items[0]) 0 R /Next \(items[2]) 0 R /Dest [\(pages[1]) 0 R /Fit] >>")
    pdf.set(items[2], """
    << /Title (Signal stations) /Parent \(outline) 0 R /Prev \(items[1]) 0 R /Next \(items[4]) 0 R \
    /First \(items[3]) 0 R /Last \(items[3]) 0 R /Count 1 /Dest [\(pages[2]) 0 R /XYZ 130 910 0] >>
    """)
    pdf.set(items[3], "<< /Title (Fog signals) /Parent \(items[2]) 0 R /Dest [\(pages[2]) 0 R /XYZ 130 750 0] >>")
    pdf.set(items[4], "<< /Title (Harbor chart) /Parent \(outline) 0 R /Prev \(items[2]) 0 R /A << /S /GoTo /D [\(pages[3]) 0 R /Fit] >> >>")
    let catalog = """
    /Outlines \(outline) 0 R /AcroForm << /Fields [\(field) 0 R] /DA (/F1 12 Tf 0 g) /DR << \(pdf.fonts) >> >> \
    /Names << /Dests << /Names [(cover) [\(pages[0]) 0 R /XYZ 0 842 0]] >> >>
    """
    return (pdf, catalog, "/Title (Harbor Pilot Guide) /Author (SkyFolio) /CreationDate (D:20261201090000Z)")
}

/// 「扫描」出来的海图：岸线、航道和几个浮标，全是算出来的灰度点。
private let harborChart: Data = {
    var pixels = Data(count: 240 * 320)
    for y in 0..<320 {
        for x in 0..<240 {
            let shore = 60 + (y / 16) * 3 - (y / 40) * 7
            var shade: UInt8 = x < shore ? 150 : 235
            if abs(x - 150 - y / 8) < 2, y % 12 < 7 { shade = 90 }
            for (cx, cy) in [(120, 60), (140, 150), (165, 240)] where (x - cx) * (x - cx) + (y - cy) * (y - cy) < 64 { shade = 30 }
            pixels[y * 240 + x] = shade
        }
    }
    return pixels
}()

/// PDF 的 RunLengthDecode。不用系统的 zlib：不同系统版本压出来的字节可能不一样，样例就没法逐字节核对。
private func runLength(_ data: Data) -> Data {
    var output = Data(), index = 0
    while index < data.count {
        var count = 1
        while count < 128, index + count < data.count, data[index + count] == data[index] { count += 1 }
        output += count == 1 ? Data([0, data[index]]) : Data([UInt8(257 - count), data[index]])
        index += count
    }
    return output + Data([128])
}
