import CoreGraphics
import Foundation
import PDFKit
import SkyPDF

/// 导出以后还是不是一份表单。这里直接读文件里的对象，不经 PDFKit 也不经 Core Graphics：
/// PDFKit 按页面上的栏认表单，登记（AcroForm / Fields）丢了它照样能填，拿它读回来查不出问题（2026-12-24 用 Poppler 查出来的）。
@MainActor
func pdfFormChecks() {
    // 带中文：系统嵌中文字体时，写出来的文件和只有英文的不完全一样。
    let ink = { (page: Int, x: CGFloat, y: CGFloat) in
        PDFMarkup(page: page, frame: CGRect(x: x, y: y, width: 60, height: 20), content: .text(PDFMarkupText(string: "Ink 墨", fontSize: 14)))
    }

    let isClassic = systemWritesClassicLayout()
    if !isClassic { print("NOTE: this system writes PDFs in a layout the regular expressions here can't read; those checks are left to Core Graphics") }
    /// 导出一次，核对表单登记，返回导出的文件。登记不成要老实提示；没有提示，就一定要登记得对，不管系统怎么写 PDF。
    /// mayWarn 是加上去的字可能搜不准，那是另一回事，提示了就行。
    func registered(_ source: Data, _ markups: [PDFMarkup], _ pages: [Int]? = nil, expected: [String: [String]], mayWarn: Bool = false, _ name: String) throws -> Data {
        let losses = try PDFExporter.losses(exporting: source, markups: markups, pages: pages).filter { !(mayWarn && $0 == .text) }
        let result = try PDFExporter.export(source, markups: markups, pages: pages), written = WrittenPDF(result)
        // 全部导出是在原文件后面追加，和系统怎么写 PDF 无关；只导出部分页时补的是系统写的那份，它换了写法，这里的正则就读不了。
        guard isClassic || pages == nil else {
            guard losses != [.forms] else { return result }
            checkEqual(losses, [], "\(name): nothing to warn about")
            let form = RegisteredForm(result)
            checkEqual(form.fields, expected, "\(name): registered names and values")
            checkEqual(form.problems, [], name)
            return result
        }
        checkEqual(losses, [], "\(name): nothing to warn about")
        // 两个互不相干的读法都要同意。上面那条路平时走不到，这里顺便保证它用的读法是准的。
        checkEqual(RegisteredForm(result).fields, expected, "\(name): Core Graphics agrees on names and values")
        checkEqual(RegisteredForm(result).problems, [], "\(name): Core Graphics agrees")
        // 只挑页的：PDFKit 写的一段、补登记的一段；再加标注又是一段。
        checkEqual(written.sections, pages != nil && !markups.isEmpty ? 3 : 2, "\(name): the fields were registered again")
        checkEqual(ExportRoute(result, from: source), pages == nil ? .appended : markups.isEmpty ? .rewritten : .trimmed, "\(name): route")
        checkEqual(written.fields, expected, "\(name): registered names and values")
        // problems 里就有这一条：Fields 指的必须是页面 /Annots 里的那个对象。
        checkEqual(written.problems, [], name)
        return result
    }

    group("pdf forms: every kept field stays registered, pointing at the field on the page") {
        let source = formSample(), secondPage: Set = ["tide", "second", "note"]
        checkEqual(WrittenPDF(source).fields, formValues, "test setup")
        checkEqual(WrittenPDF(source).problems, [], "test setup")
        checkEqual(RegisteredForm(source).fields, formValues, "test setup")
        checkEqual(RegisteredForm(source).problems, [], "test setup")
        // 单选组 tide 的两个按钮分在两页，选中的 High 在第一页。只导出第二页时，不能让人从登记里看出第一页选了什么。
        let second = formValues.filter { secondPage.contains($0.key) }.merging(["tide": []]) { $1 }
        // 「压住栏」的那一处正盖在 name 上；(220, 260) 那里什么都没有。
        let cases: [(String, [PDFMarkup], [Int]?, [String: [String]])] = [
            ("only a page without fields marked", [ink(2, 10, 10)], nil, formValues),
            ("marked beside the fields", [ink(0, 220, 260)], nil, formValues),
            ("marked over a field", [ink(0, 25, 22)], nil, formValues),
            ("every page marked", [ink(0, 25, 22), ink(0, 220, 260), ink(1, 220, 260), ink(2, 10, 10)], nil, formValues),
            ("first page only", [ink(0, 25, 22)], [0], formValues.filter { !["second", "note"].contains($0.key) }),
            ("second page only, unmarked", [], [1], second),
            ("second page only, marked", [ink(1, 220, 260)], [1], second)
        ]
        for (name, markups, pages, expected) in cases {
            do {
                let result = try registered(source, markups, pages, expected: expected, name)
                // PDFKit 自己读回来也还是那几个栏，名字、值、只读都对。
                let widgets = try PDFSource.open(result).allWidgets
                checkEqual(Set(widgets.compactMap(\.fieldName)), Set(expected.keys), "\(name): PDFKit agrees")
                for widget in widgets where widget.widgetFieldType == .text {
                    checkEqual(widget.widgetStringValue ?? "", expected[widget.fieldName ?? ""]?.first ?? "", "\(name): \(widget.fieldName ?? "")")
                    checkEqual(widget.isReadOnly, widget.fieldName == "locked", "\(name): \(widget.fieldName ?? "") read-only")
                }
                // 改过再登记的，前面那一版也还在文件里，所以整个文件都找。
                checkEqual(result.range(of: Data("High".utf8)) != nil, pages != [1], "\(name): the button chosen on the first page")
            } catch { fail("\(name): \(error)") }
        }
    }

    group("pdf forms: buttons split over pages keep only what the exported pages show") {
        for (chosen, kind) in [("High", "/Ff 49152"), ("Low", "/Ff 49152"), ("Low", ""), ("", "/Ff 49152")] {
            var pdf = RawPDF()
            let pages = pdf.reservePages(2), look = pdf.stream(Data("0 g 0 0 20 20 re f".utf8), "/Type /XObject /Subtype /Form /BBox [0 0 20 20]"), group = pdf.add()
            let buttons = ["High", "Low"].map { on in
                pdf.add("<< /Type /Annot /Subtype /Widget /F 4 /Rect [20 20 40 40] /Parent \(group) 0 R /AS /\(on == chosen ? on : "Off") /AP << /N << /\(on) \(look) 0 R /Off \(look) 0 R >> >> >>")
            }
            pdf.set(group, "<< /T (tide) /FT /Btn \(kind) \(chosen.isEmpty ? "" : "/V /\(chosen) /DV /High") /Kids [\(buttons[0]) 0 R \(buttons[1]) 0 R] >>")
            for (page, button) in zip(pages, buttons) { pdf.page(page, "/MediaBox [0 0 300 300]", content: "", annotations: [button]) }
            let source = pdf.finish(catalog: "/AcroForm << /Fields [\(group) 0 R] /DR << \(pdf.fonts) >> >>")
            for (page, own) in [(0, "High"), (1, "Low")] {
                for marks in [[], [ink(page, 100, 100)]] {
                    let name = "\(chosen.isEmpty ? "nothing" : chosen) chosen\(kind.isEmpty ? ", check boxes" : ""), page \(page + 1), \(marks.count) marked"
                    let result = try registered(source, marks, [page], expected: ["tide": chosen == own ? [own] : []], name)
                    let widget = try PDFSource.open(result).allWidgets.first
                    checkEqual(widget?.buttonWidgetState, chosen == own ? .onState : .offState, "\(name): the button itself")
                    // 另一页的按钮叫什么、选没选，都不该留下。没登记过表单的文件也一样。
                    let other = Data((own == "High" ? "Low" : "High").utf8), loose = source.replacingBytes("/AcroForm", with: "/AcroGone")
                    check(result.range(of: other) == nil, "\(name): nothing about the other page")
                    check(try PDFExporter.export(loose, markups: marks, pages: [page]).range(of: other) == nil, "\(name), never registered: nothing about the other page")
                }
            }
        }
    }

    group("pdf forms: the shared sample, marked on every page and over its field") {
        // 用户最平常的一次：每页一段会换行的中英文、一张图，还有一条正写在栏上。
        let guide = try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf")), document = try PDFSource.open(guide)
        let picture = cornerImage(type: "public.png", transparent: true)
        var markups: [PDFMarkup] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let size = PDFPageGeometry(page).size, text = PDFMarkupText(string: "Approved 已确认 page \(index + 1)\nsecond line wraps when the box is narrow", fontSize: 16)
            markups.append(PDFMarkup(page: index, frame: CGRect(x: 40, y: size.height * 0.6, width: 180, height: PDFTextLayout.height(of: text, width: 180)), content: .text(text)))
            markups.append(PDFMarkup(page: index, frame: CGRect(x: size.width - 120, y: size.height - 120, width: 80, height: 40), content: .image(picture)))
            for field in page.annotations where field.type == "Widget" {
                let place = PDFPageGeometry(page).shownRect(field.bounds)
                markups.append(PDFMarkup(page: index, frame: CGRect(x: place.minX + 60, y: place.minY, width: 140, height: 16), content: .text(PDFMarkupText(string: "OVER 压住", fontSize: 12))))
            }
        }
        checkEqual(markups.count, 9, "test setup: one of them is over the field")
        _ = try registered(guide, markups, expected: ["vessel": ["MV Lantern"]], "the shared sample")
    }

    group("pdf forms: whatever script the markup is in") {
        // 每种文字用的字体不同，系统写出来的文件也跟着变：有的会留下占了号没写的对象。CI 装的字体和本机不一样，
        // 只试一种文字，在一台机器上过了，在另一台上还会不过（2026-12-24 就是这样漏掉的）。
        let guide = try Data(contentsOf: fixtureURL("Documents/HarborGuide.pdf"))
        for text in ["Harbor", "港口", "港のひらがな", "항구", "ท่าเรือ", "ميناء", "⚓️🚢", "Harbor 港口 항구 ท่าเรือ ميناء 🚢 ∑ 𝒜 བོད"] {
            // 阿拉伯文要从右往左连着写，系统写进去的字形认不全。
            let mayWarn = text.contains("ميناء")
            let marks = (0..<4).map { PDFMarkup(page: $0, frame: CGRect(x: 150, y: 298, width: 160, height: 20), content: .text(PDFMarkupText(string: text, fontSize: 14))) }
            check(try registered(guide, marks, expected: ["vessel": ["MV Lantern"]], mayWarn: mayWarn, text).starts(with: guide), "\(text): appended")
        }
    }

    group("pdf forms: fill the exported form in, save it, open it again") {
        let exported = try PDFSource.open(PDFExporter.export(formSample(), markups: [ink(0, 25, 22), ink(1, 220, 260)]))
        for widget in exported.allWidgets {
            switch widget.fieldName {
            case "name": widget.widgetStringValue = "MV Tern 燕鸥"
            case "ship.flag": widget.widgetStringValue = "Red"
            default: break
            }
        }
        let saved = exported.dataRepresentation().flatMap(PDFDocument.init(data:))?.allWidgets ?? []
        checkEqual(saved.first { $0.fieldName == "name" }?.widgetStringValue, "MV Tern 燕鸥")
        checkEqual(saved.first { $0.fieldName == "ship.flag" }?.widgetStringValue, "Red", "a nested field")
        checkEqual(saved.filter { $0.fieldName == "tide" }.map(\.buttonWidgetState), [.onState, .offState], "radio buttons")
    }

    group("pdf forms: files without a form are left exactly as PDFKit wrote them") {
        var pdf = RawPDF()
        let pages = pdf.reservePages(2)
        for page in pages { pdf.page(page, "/MediaBox [0 0 300 300]", content: "") }
        let plain = pdf.finish()
        for (name, result) in [("no form", try PDFExporter.export(plain, markups: [], pages: [0])),
                               ("fields only on a dropped page", try PDFExporter.export(formSample(), markups: [], pages: [2]))] {
            let text = String(data: result, encoding: .isoLatin1) ?? ""
            checkEqual(text.matches(of: /startxref/).count, 1, "\(name): nothing appended")
            check(text.hasSuffix("%%EOF\n") && !text.contains("/Prev"), "\(name): ends where PDFKit ended it")
            checkEqual(WrittenPDF(result).fields, [:], "\(name): no fields")
        }
        for (name, result) in [("no form", try PDFExporter.export(plain, markups: [ink(0, 10, 10)], pages: [0])),
                               ("fields only on a dropped page", try PDFExporter.export(formSample(), markups: [ink(2, 10, 10)], pages: [2]))] {
            checkEqual(ExportRoute(result, from: plain), .trimmed, "\(name), marked: route")
            checkEqual(WrittenPDF(result).sections, 2, "\(name), marked: only the markup was added")
            checkEqual(WrittenPDF(result).fields, [:], "\(name), marked: no fields")
        }
    }

    group("pdf forms: a form that can't be registered again still exports, and says so") {
        // 套了 40 层的字段：超过了肯看的深度，不敢说补全了。
        var pdf = RawPDF()
        let pages = pdf.reservePages(2), levels = (0..<40).map { _ in pdf.add() }
        pdf.page(pages[1], "/MediaBox [0 0 300 300]", content: "")
        for (index, level) in levels.enumerated() {
            let parent = index == 0 ? "" : "/Parent \(levels[index - 1]) 0 R"
            pdf.set(level, index == 39 ? "<< /Type /Annot /Subtype /Widget /FT /Tx /T (l39) /V (Deep) /DA (/F1 9 Tf 0 g) /F 4 /Rect [20 20 120 40] \(parent) >>"
                : "<< /T (l\(index)) \(parent) /Kids [\(levels[index + 1]) 0 R] >>")
        }
        let shallow = pdf.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T (top) /V (Up) /DA (/F1 9 Tf 0 g) /F 4 /Rect [20 60 120 80] >>")
        pdf.page(pages[0], "/MediaBox [0 0 300 300]", content: "", annotations: [levels[39], shallow])
        let source = pdf.finish(catalog: "/AcroForm << /Fields [\(levels[0]) 0 R \(shallow) 0 R] /DR << \(pdf.fonts) >> >>")
        let whole = try PDFExporter.losses(exporting: source, markups: [ink(0, 200, 20)])
        check(!whole.contains(.forms), "appending leaves the form alone: \(whole)")
        let losses = try PDFExporter.losses(exporting: source, markups: [ink(0, 200, 20)], pages: [0])
        check(losses.contains(.forms), "the user is told: \(losses)")
        let result = try PDFExporter.export(source, markups: [ink(0, 200, 20)], pages: [0])
        checkEqual(try PDFSource.open(result).allWidgets.compactMap(\.widgetStringValue).sorted(), ["Deep", "Up"], "the fields are still there")
        checkEqual(ExportRoute(result, from: source), .trimmed, "route")
        checkEqual((String(data: result, encoding: .isoLatin1) ?? "").matches(of: /startxref/).count, 2, "only the markup was appended, no half-done form")

        // 只有那个太深的：登记表里一个都没看到，也不能当成没有表单；更不能说成有签名。
        pdf.page(pages[0], "/MediaBox [0 0 300 300]", content: "", annotations: [levels[39]])
        let deep = pdf.finish(catalog: "/AcroForm << /Fields [\(levels[0]) 0 R] /DR << \(pdf.fonts) >> >>")
        checkEqual(try PDFExporter.losses(exporting: deep, markups: [ink(0, 200, 20)], pages: [0]), [.forms], "only a field too deep to follow")
        checkEqual(try PDFExporter.losses(exporting: deep, markups: [], pages: [1]), [], "a page without it")
        checkEqual(try PDFExporter.losses(exporting: deep, markups: [ink(0, 200, 20)]), [], "appended: no form lost, no signature made up")
    }

    group("pdf forms: what losses prepared is only used for the same export") {
        let source = formSample()
        _ = try PDFExporter.losses(exporting: source, markups: [ink(0, 220, 260)])
        let other = PDFMarkup(page: 1, frame: CGRect(x: 200, y: 200, width: 90, height: 20), content: .text(PDFMarkupText(string: "Different")))
        let result = try PDFSource.open(PDFExporter.export(source, markups: [other]))
        checkEqual(result.findString("Different", withOptions: []).count, 1)
        checkEqual(result.findString("Ink", withOptions: []).count, 0)
        _ = try PDFExporter.losses(exporting: source, markups: [other])
        checkEqual(try PDFSource.open(PDFExporter.export(source, markups: [other], pages: [1])).pageCount, 1, "other pages")
    }
}

/// 系统现在是不是还用传统的写法：一段明文的 xref，对象不压缩。直接看它原样写出来的一份，不问产品代码。
private func systemWritesClassicLayout() -> Bool {
    guard let data = PDFDocument(data: formSample())?.dataRepresentation(), let text = String(data: data, encoding: .isoLatin1),
          let start = text.matches(of: /startxref\s+(\d+)/).last.flatMap({ Int($0.1) }) else { return false }
    return data.dropFirst(start).starts(with: Data("xref".utf8)) && text.contains("trailer")
        && !["/ObjStm", "/XRef", "/Prev", "/Encrypt"].contains(where: text.contains)
}

private extension Data {
    /// 换成一样长的，后面的位置不用改。
    func replacingBytes(_ old: String, with new: String) -> Data {
        var copy = self
        while let place = copy.range(of: Data(old.utf8)) { copy.replaceSubrange(place, with: Data(new.utf8)) }
        return copy
    }
}

private extension PDFDocument {
    var allWidgets: [PDFAnnotation] { (0..<pageCount).flatMap { page(at: $0)?.annotations ?? [] }.filter { $0.type == "Widget" } }
}

private let formValues: [String: [String]] = [
    "name": ["MV Heron"], "plain": [], "locked": ["Fixed"], "ship.flag": ["Blue"], "ship.port": ["North"], "ship.crew.mate": ["Lin 林"], "aboard": ["Yes"],
    "days": ["Mon", "Wed"], "tide": ["High"], "second": ["Two (2)"], "note": ["Both"]
]

/// 三页：第 1 页各种栏（普通、只读、一级和两级上级、复选框、多选列表）和单选组的一半；第 2 页是单选组的另一半、一个普通栏，
/// 和同一个字段的两个栏；第 3 页没有栏。
private func formSample() -> Data {
    var pdf = RawPDF()
    let pages = pdf.reservePages(3)
    let look = pdf.stream(Data("1 g 0 0 100 20 re f".utf8), "/Type /XObject /Subtype /Form /BBox [0 0 100 20]")
    func widget(_ x: Int, _ y: Int, _ entries: String, width: Int = 100) -> Int {
        pdf.add("<< /Type /Annot /Subtype /Widget /F 4 /Rect [\(x) \(y) \(x + width) \(y + 20)] \(entries) >>")
    }
    let normal = "/AP << /N \(look) 0 R >>", font = "/DA (/F1 12 Tf 0 g)"
    let name = widget(20, 255, "/FT /Tx /T (name) /V (MV Heron) \(font) \(normal)"), plain = widget(20, 230, "/FT /Tx /T (plain) \(font) \(normal)")
    let locked = widget(20, 205, "/FT /Tx /Ff 1 /T (locked) /V (Fixed) \(font) \(normal)")
    let ship = pdf.add(), crew = pdf.add(), tide = pdf.add(), note = pdf.add()
    let flag = widget(20, 180, "/Parent \(ship) 0 R /T (flag) /V (Blue) \(normal)"), port = widget(20, 155, "/Parent \(ship) 0 R /T (port) /V (North) \(normal)")
    let mate = widget(20, 130, "/Parent \(crew) 0 R /T (mate) /V <FEFF004C0069006E00206797> /DA (/F3 12 Tf 0 g) \(normal)")
    pdf.set(ship, "<< /T (ship) /FT /Tx \(font) /Kids [\(flag) 0 R \(port) 0 R \(crew) 0 R] >>")
    pdf.set(crew, "<< /T (crew) /Parent \(ship) 0 R /Kids [\(mate) 0 R] >>")
    func button(_ x: Int, _ y: Int, _ on: String, _ entries: String) -> Int {
        widget(x, y, "/AP << /N << /\(on) \(look) 0 R /Off \(look) 0 R >> >> \(entries)", width: 20)
    }
    let aboard = button(20, 105, "Yes", "/FT /Btn /T (aboard) /V /Yes /AS /Yes")
    let days = widget(20, 80, "/FT /Ch /Ff 2097152 /T (days) /Opt [(Mon) (Tue) (Wed)] /V [(Mon) (Wed)] \(font) \(normal)")
    let high = button(20, 55, "High", "/Parent \(tide) 0 R /AS /High"), low = button(20, 55, "Low", "/Parent \(tide) 0 R /AS /Off")
    pdf.set(tide, "<< /T (tide) /FT /Btn /Ff 49152 /V /High /Kids [\(high) 0 R \(low) 0 R] >>")
    let second = widget(20, 200, "/FT /Tx /T (second) /V (Two \\(2\\)) \(font) \(normal)")
    let upper = widget(20, 150, "/Parent \(note) 0 R \(normal)"), lower = widget(20, 120, "/Parent \(note) 0 R \(normal)")
    pdf.set(note, "<< /T (note) /FT /Tx /V (Both) \(font) /Kids [\(upper) 0 R \(lower) 0 R] >>")
    pdf.page(pages[0], "/MediaBox [0 0 300 300]", content: "", annotations: [name, plain, locked, flag, port, mate, aboard, days, high])
    pdf.page(pages[1], "/MediaBox [0 0 300 300]", content: "", annotations: [low, second, upper, lower])
    pdf.page(pages[2], "/MediaBox [0 0 300 300]", content: "")
    let fields = [name, plain, locked, ship, aboard, days, tide, second, note].map { "\($0) 0 R" }.joined(separator: " ")
    return pdf.finish(catalog: "/AcroForm << /Fields [\(fields)] \(font) /DR << \(pdf.fonts) >> >>")
}

/// 同样的核对，由 Core Graphics 来读：不管文件是哪种写法都读得了。认对象看指针，同一个对象拿到的总是同一个。
private struct RegisteredForm {
    private(set) var fields: [String: [String]] = [:]
    private(set) var problems: [String] = []

    init(_ data: Data) {
        guard let document = CGDataProvider(data: data as CFData).flatMap({ CGPDFDocument($0) }), let catalog = document.catalog else { problems = ["can't be read"]; return }
        let onPages = (1...max(1, document.numberOfPages)).flatMap { Self.dictionaries("Annots", in: document.page(at: $0)?.dictionary) }.filter { Self.text("Subtype", in: $0) == "Widget" }
        var form: CGPDFDictionaryRef?, resources: CGPDFDictionaryRef?, fonts: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form else {
            if !onPages.isEmpty { problems.append("there are fields on the pages but no AcroForm") }
            return
        }
        var registered: [CGPDFDictionaryRef] = []
        func walk(_ nodes: [CGPDFDictionaryRef], _ path: [String], _ inherited: [String], _ parent: CGPDFDictionaryRef?) {
            for node in nodes {
                var above: CGPDFDictionaryRef?
                CGPDFDictionaryGetDictionary(node, "Parent", &above)
                let name = Self.text("T", in: node), values = Self.texts("V", in: node) ?? inherited, kids = Self.dictionaries("Kids", in: node), own = name.map { path + [$0] } ?? path
                if above != parent { problems.append("\(own) has the wrong parent") }
                if Self.text("Subtype", in: node) == "Widget" { registered.append(node) }
                if name != nil, !kids.contains(where: { Self.text("T", in: $0) != nil }) { fields[own.joined(separator: ".")] = values }
                walk(kids, own, values, node)
            }
        }
        walk(Self.dictionaries("Fields", in: form), [], [], nil)
        if Set(registered) != Set(onPages) || registered.count != onPages.count { problems.append("\(registered.count) registered, \(onPages.count) on the pages, not the same ones") }
        if Self.text("DA", in: form) == nil { problems.append("no DA") }
        if !CGPDFDictionaryGetDictionary(form, "DR", &resources) || !CGPDFDictionaryGetDictionary(resources!, "Font", &fonts) { problems.append("no fonts") }
    }

    private static func dictionaries(_ key: String, in dictionary: CGPDFDictionaryRef?) -> [CGPDFDictionaryRef] {
        var array: CGPDFArrayRef?
        guard let dictionary, CGPDFDictionaryGetArray(dictionary, key, &array), let array else { return [] }
        return (0..<CGPDFArrayGetCount(array)).compactMap { index in
            var item: CGPDFDictionaryRef?
            return CGPDFArrayGetDictionary(array, index, &item) ? item : nil
        }
    }

    private static func text(_ key: String, in dictionary: CGPDFDictionaryRef) -> String? { texts(key, in: dictionary)?.first }

    /// 没有这个键是 nil。Off 和没写算一样。
    private static func texts(_ key: String, in dictionary: CGPDFDictionaryRef) -> [String]? {
        var name: UnsafePointer<CChar>?, string: CGPDFStringRef?, array: CGPDFArrayRef?
        if CGPDFDictionaryGetName(dictionary, key, &name), let name { return [String(cString: name)].filter { $0 != "Off" } }
        if CGPDFDictionaryGetString(dictionary, key, &string), let string { return [(CGPDFStringCopyTextString(string) as String?) ?? ""].filter { !$0.isEmpty } }
        guard CGPDFDictionaryGetArray(dictionary, key, &array), let array else { return nil }
        return (0..<CGPDFArrayGetCount(array)).compactMap { index in
            var item: CGPDFStringRef?
            return CGPDFArrayGetString(array, index, &item) ? item.flatMap { CGPDFStringCopyTextString($0) as String? } : nil
        }
    }
}

/// 按文件里写的样子看对象，用正则，不借产品代码。够看系统写出来的 PDF 和自造的样例。
struct WrittenPDF {
    private let text: String
    private var objects: [Int: String] = [:]
    private let root: Int
    private(set) var fields: [String: [String]] = [:]
    /// 结构上不对的地方，空的才算好。
    private(set) var problems: [String] = []
    /// 有几段 xref：1 是没追加过。
    private(set) var sections = 0

    init(_ data: Data) {
        text = String(data: data, encoding: .isoLatin1) ?? ""
        // 后写的盖掉先写的，和增量更新的规矩一样。
        for match in text.matches(of: /(?:^|\s)(\d+) 0 obj([\s\S]*?)endobj/) { objects[Int(match.1) ?? 0] = String(match.2) }
        root = text.matches(of: /\/Root (\d+) 0 R/).last.flatMap { Int($0.1) } ?? 0
        checkForm()
        checkOffsets()
    }

    private mutating func checkForm() {
        let onPages = pageNumbers(of: value("Pages", in: objects[root] ?? "")).flatMap { references(value("Annots", in: objects[$0] ?? "")) }
            .filter { objects[$0]?.contains("/Subtype /Widget") == true }
        guard let form = value("AcroForm", in: objects[root] ?? "") else {
            if !onPages.isEmpty { problems.append("there are fields on the pages but no AcroForm") }
            return
        }
        guard let roots = value("Fields", in: form) else { return problems.append("no Fields") }
        var registered: [Int] = [], looks: [String] = []
        func walk(_ numbers: [Int], path: [String], inherited: [String], parent: Int?) {
            for number in numbers {
                guard let node = objects[number] else { problems.append("field \(number) is missing"); continue }
                if reference("Parent", in: node) != parent { problems.append("field \(number) has the wrong parent") }
                let name = string("T", in: node), values = strings("V", in: node) ?? inherited, kids = references(value("Kids", in: node))
                let own = name.map { path + [$0] } ?? path
                if name?.contains(".") == true { problems.append("\(name ?? "") has a period in its own name") }
                if let look = string("DA", in: node) { looks.append(look) }
                if node.contains("/Subtype /Widget") { registered.append(number) }
                // 只起归类作用的上级不算字段；单选组的几个栏没有自己的名字，算在上级头上。
                if name != nil, !kids.contains(where: { string("T", in: objects[$0] ?? "") != nil }) { fields[own.joined(separator: ".")] = values }
                walk(kids, path: own, inherited: values, parent: number)
            }
        }
        walk(references(roots), path: [], inherited: [], parent: nil)
        if Set(registered) != Set(onPages) || registered.count != onPages.count {
            problems.append("fields point at \(registered.sorted()), the pages show \(onPages.sorted())")
        }
        guard string("DA", in: form) != nil else { return problems.append("no DA") }
        let fonts = value("Font", in: value("DR", in: form) ?? "") ?? ""
        for look in looks {
            for font in look.matches(of: /\/(\S+) [\d.]+ Tf/) where !fonts.contains("/\(font.1) ") { problems.append("no \(font.1) in DR") }
        }
    }

    /// 从最后一个 startxref 顺着 Prev 往回。追加的那段每一条都要正好指到那个对象；系统自己写的那段，
    /// 可以有占了号没写的，只要没有谁指着它。
    private mutating func checkOffsets() {
        let bytes = Array(text.unicodeScalars)
        func slice(_ from: Int, _ count: Int) -> String { from >= 0 && from < bytes.count ? String(String.UnicodeScalarView(bytes[from..<min(bytes.count, from + count)])) : "" }
        var next = text.matches(of: /startxref\s+(\d+)/).last.flatMap { Int($0.1) }
        while let start = next, sections < 5 {
            sections += 1
            guard let table = slice(start, bytes.count).prefixMatch(of: /xref\s+((?:\d+ \d+\s+(?:\d{10} \d{5} [nf]\s{1,2})*)+)trailer\s*<<([\s\S]*?)startxref/) else {
                return problems.append("no xref table at \(start)")
            }
            next = table.2.firstMatch(of: /\/Prev (\d+)/).flatMap { Int($0.1) }
            var number = 0
            for line in table.1.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: " ")
                if parts.count == 2 { number = Int(parts[0]) ?? 0; continue }
                if parts.last == "n", !slice(Int(parts[0]) ?? -1, 20).hasPrefix("\(number) 0 obj"),
                   next != nil || [" ", "["].contains(where: { text.contains("\($0)\(number) 0 R") }) { problems.append("xref entry \(number) is wrong") }
                number += 1
            }
        }
    }

    private func pageNumbers(of tree: String?) -> [Int] {
        guard let tree else { return [] }
        return references(value("Kids", in: tree)).flatMap { number in
            objects[number]?.contains("/Type /Pages") == true ? pageNumbers(of: objects[number]) : [number]
        }
    }

    private func references(_ body: String?) -> [Int] { (body ?? "").matches(of: /(\d+) 0 R/).compactMap { Int($0.1) } }

    private func reference(_ key: String, in body: String) -> Int? {
        body.range(of: "/\(key) ").flatMap { body[$0.upperBound...].prefixMatch(of: /(\d+) 0 R/) }.flatMap { Int($0.1) }
    }

    /// 一个键的值；引用的对象已经取出来，字典给出从它开头往后的全部。
    private func value(_ key: String, in body: String) -> String? {
        if let number = reference(key, in: body) { return objects[number] }
        guard let start = body.range(of: "/\(key) ") else { return nil }
        let rest = body[start.upperBound...]
        return rest.hasPrefix("[") ? rest.firstIndex(of: "]").map { String(rest[...$0]) } : String(rest)
    }

    private func string(_ key: String, in body: String) -> String? { strings(key, in: body)?.first }

    /// 文字、名字，或者一列文字。没有这个键是 nil，空的是空列表；按钮写着 Off 和没写算一样。
    private func strings(_ key: String, in body: String) -> [String]? {
        guard let start = body.range(of: "/\(key) ") else { return nil }
        let rest = body[start.upperBound...]
        let token = /\/(\w+)|<([0-9A-Fa-f]*)>|\(((?:\\[\s\S]|[^\\()])*)\)/
        let matches = rest.hasPrefix("[") ? rest[..<(rest.firstIndex(of: "]") ?? rest.endIndex)].matches(of: token) : rest.prefixMatch(of: token).map { [$0] } ?? []
        return matches.map { match in
            if let name = match.1 { return String(name) }
            var bytes: [UInt8] = []
            if let hex = match.2 {
                let digits = Array(hex)
                bytes = stride(from: 0, to: digits.count - 1, by: 2).compactMap { UInt8(String(digits[$0...($0 + 1)]), radix: 16) }
            } else {
                let plain = String(match.3 ?? "").replacing(/\\([0-7]{1,3}|[\s\S])/) { escape in
                    UInt8(escape.1, radix: 8).map { String(UnicodeScalar($0)) } ?? String(escape.1)
                }
                bytes = plain.unicodeScalars.compactMap { UInt8(exactly: $0.value) }
            }
            if bytes.starts(with: [0xFE, 0xFF]) { return String(data: Data(bytes.dropFirst(2)), encoding: .utf16BigEndian) ?? "" }
            return String(data: Data(bytes), encoding: .isoLatin1) ?? ""
        }.filter { !$0.isEmpty && $0 != "Off" }
    }
}
