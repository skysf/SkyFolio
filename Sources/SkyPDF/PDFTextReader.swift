import Foundation
import PDFKit
import SkyDocs

/// 给 AI 读的文字。每页一个二级标题（Page 1、Page 2……），下面是这一页的段落，沿用文档工具的章节和块编号。
/// 没有文字层的页（扫描件）写进 unreadable，不能让 AI 以为那页是空白。
///
/// 只给用户在屏幕上看得到的：裁剪框外的字、隐藏的表单栏和注释都不给。里面常是内部编号这类用户不知道会交出去的东西。
/// 文件自带的注释按「页面上直接看得见吗」分：写在页面上的字（FreeText）和填好的表单跟着正文，
/// 要点开才看得见的（便签、划线的批注）放进 comments，由 read_document 的 include 取，和 Word 的批注一样。
public enum PDFTextReader {
    /// 几百页要几秒，请放在后台；外面的 Task 取消时停在页与页之间，抛 CancellationError。
    public static func read(_ bytes: Data) throws -> DocumentModel {
        let document = try PDFSource.open(bytes)
        var builder = DocumentBuilder()
        var comments: [DocumentAnnotation] = []
        var unread: [Int] = []
        func add(_ kind: DocumentBlock.Kind, _ text: String, markdown: String? = nil, level: Int? = nil) -> String {
            let slot = builder.reserve(kind)
            builder.fill(slot, text: PDFRadicals.plain(text), markdown: markdown.map { PDFRadicals.plain($0) }, level: level)
            return builder.id(at: slot)
        }
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            // PDFKit 每页都留下一堆自动释放的对象，几百页攒到最后才放会占掉几百 MB。
            autoreleasepool {
                let title = "Page \(index + 1)"
                let heading = add(.heading, title, markdown: "## " + title, level: 2)
                // 单页坏了也要说读不了，不能少一页，后面的页码会跟着错。
                let page = document.page(at: index)
                let paragraphs = page.map(PDFPageText.paragraphs) ?? []
                if paragraphs.isEmpty {
                    unread.append(index + 1)
                    _ = add(.unsupported, "[Unreadable: this page has no text layer (scanned, drawn or blank)]")
                }
                for lines in paragraphs {
                    _ = add(.paragraph, PDFPageText.joined(lines), markdown: lines.joined(separator: "\n"))
                }
                guard let page else { return }
                let notes = PDFPageNotes(page)
                for text in notes.visible { _ = add(.paragraph, text) }
                if !notes.fields.isEmpty {
                    _ = add(.paragraph, (["Form fields:"] + notes.fields).joined(separator: "\n"))
                }
                for note in notes.comments {
                    comments.append(DocumentAnnotation(id: "c\(comments.count + 1)", kind: .comments, text: PDFRadicals.plain(note.contents ?? ""), anchors: [heading],
                                                       author: note.userName.map { PDFRadicals.plain($0) }, date: note.modificationDate?.ISO8601Format()))
                }
            }
        }
        return builder.finish(annotations: comments, unreadable: unread.isEmpty ? [] : [
            "\(ranges(unread)): no text layer (scanned, drawn or blank)"
        ])
    }

    /// 「page 3」「pages 2, 5-9」。扫描件整本都没有文字，一页写一条会挤满回答。
    private static func ranges(_ pages: [Int]) -> String {
        var runs: [ClosedRange<Int>] = []
        for page in pages {
            if let last = runs.last, last.upperBound == page - 1 { runs[runs.count - 1] = last.lowerBound...page }
            else { runs.append(page...page) }
        }
        let list = runs.map { $0.count == 1 ? "\($0.lowerBound)" : "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: ", ")
        return (pages.count == 1 ? "page " : "pages ") + list
    }
}

/// 一页的文字怎么分段。PDF 里只有一行行字的位置，没有「段落」。
enum PDFPageText {
    /// 每段是它的几行。行距明显变大、字号变了、换到旁边一栏，就算新的一段；拿不准就合在一起，行还是分开的。
    static func paragraphs(_ page: PDFPage) -> [[String]] {
        let geometry = PDFPageGeometry(page)
        // 裁剪框外的字 PDFKit 本来就不给，这里不用再裁（2026-12-24 实测）。改成按裁剪框选反而少字：
        // 贴着底边、看得见的一行，字框有一点伸到框外就整行没了。
        let lines = (page.selection(for: page.bounds(for: .mediaBox))?.selectionsByLine() ?? []).compactMap { line -> (text: String, frame: CGRect)? in
            guard let text = PDFRadicals.plain(line)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return (text, geometry.shownRect(line.bounds(for: page)))
        }
        guard !lines.isEmpty else { return [] }
        // 并排的两块字不算上下行。平常的行距取偏小的四分之一处：标题多、正文少的页，取中间值会拿到段距。
        let steps = zip(lines, lines.dropFirst()).map { above, below -> (gap: CGFloat, height: CGFloat, sameRow: Bool) in
            let small = min(above.frame.height, below.frame.height)
            return (below.frame.minY - above.frame.maxY, small, abs(above.frame.midY - below.frame.midY) < small / 2)
        }
        let usual = steps.filter { !$0.sameRow && $0.gap > -$0.height }.map(\.gap).sorted()
        let spacing = usual.isEmpty ? 0 : usual[(usual.count - 1) / 4]
        var paragraphs = [[lines[0].text]]
        for (index, step) in steps.enumerated() {
            let resized = max(lines[index].frame.height, lines[index + 1].frame.height) > step.height * 1.3
            // 目录、表格的一行常被拆成几块，拼回一行。
            if step.sameRow, lines[index + 1].frame.minX > lines[index].frame.minX {
                paragraphs[paragraphs.count - 1][paragraphs[paragraphs.count - 1].count - 1] += " " + lines[index + 1].text
                continue
            }
            // 空了一行字以上的，再怎么平常也不算同一段。
            if !step.sameRow, step.gap > min(spacing, step.height * 0.8) + step.height * 0.4 || step.gap < -step.height * 1.5 || resized {
                paragraphs.append([])
            }
            paragraphs[paragraphs.count - 1].append(lines[index + 1].text)
        }
        return paragraphs
    }

    /// 搜索用的一整段：跨行的词组要搜得到。英文行间补空格，中文行间不补。
    static func joined(_ lines: [String]) -> String {
        lines.dropFirst().reduce(into: lines.first ?? "") { text, line in
            let tight = text.unicodeScalars.last.map(isWide) == true && line.unicodeScalars.first.map(isWide) == true
            text += tight ? line : " " + line
        }
    }

    /// 中文、日文的字和全角标点。
    private static func isWide(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFFEF, 0x20000...0x3FFFF: true
        default: false
        }
    }
}

/// 把部首字符换回长得一模一样的普通汉字。
///
/// 字体里「口」和部首「⼝」（U+2F1D）是同一个字形。PDF 没写清哪个字形是什么字时，系统从字形倒推，挑中的常是部首，
/// Mac 重新存过的中文 PDF 尤其多。看着没有区别，搜「港口」却找不到。
enum PDFRadicals {
    /// 页面上的一行。有几个部首在不同字体里是不同的字，要看它用的什么字体。
    static func plain(_ line: PDFSelection) -> String? {
        guard let text = line.string, text.unicodeScalars.contains(where: fontSpecific.contains), let styled = line.attributedString else {
            return line.string.map { plain($0) }
        }
        var result = ""
        styled.enumerateAttribute(.font, in: NSRange(location: 0, length: styled.length)) { font, range, _ in
            result += plain((styled.string as NSString).substring(with: range), font: (font as? Font)?.fontName)
        }
        return result
    }

    static func plain(_ text: String, font: String? = nil) -> String {
        guard text.unicodeScalars.contains(where: { 0x2E80...0x2FDF ~= $0.value }) else { return text }
        let special = fonts.first { font?.hasPrefix($0.prefix) == true }?.characters ?? [:]
        var plain = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if let character = special[scalar] {
                plain.append(character)
                continue
            }
            switch scalar.value {
            case 0x2E80...0x2EFF: plain.append(supplement[scalar] ?? scalar)
            // 康熙部首在 Unicode 里都有唯一对应的汉字。只对这一个字符做：整段做 NFKC 会改掉全角标点、上标和连字。
            case 0x2F00...0x2FDF: plain.append(contentsOf: String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars)
            default: plain.append(scalar)
            }
        }
        return String(plain)
    }

    #if os(macOS)
    private typealias Font = NSFont
    #else
    private typealias Font = UIFont
    #endif

    /// 这些字体里，部首借的是另一个字的字形：宋体的「口」存出来是 ⼜（又），黑体的「广」是 ⼲（干），照 Unicode 换就成了错字。
    /// 逐个字体比过字形，宋体和黑体还存成 PDF 读回来核对过（2026-12-24）。
    private static let fonts: [(prefix: String, characters: [Unicode.Scalar: Unicode.Scalar])] = [
        ("STSong", ["⼜": "口"]),
        ("STHeiti", ["⼲": "广", "⾶": "飘", "⿐": "鼸", "⻯": "龍", "⺴": "网"]),
        ("NotoSansSC", ["⼾": "户"]), ("SourceHanSansCN", ["⼾": "户"]),
        ("HiraginoSans-", ["⼾": "戸", "⿊": "黒"]), ("HiraMin", ["⼾": "戸", "⿊": "黒"]), ("HiraMaru", ["⼾": "戸", "⿊": "黒"])
    ]
    private static let fontSpecific = Set(fonts.flatMap(\.characters.keys))

    /// 部首补充区，一个部首跟着一个汉字。取自 Unicode 的 EquivalentUnifiedIdeograph，只留常用区里的字，
    /// 而且 Mac 上真有字体让两者共用字形的（2026-12-24 查了 137 个）。其余的不换：⺈ 换成「刀」、⺌ 换成「小」，看到的字就变了。
    private static let supplement: [Unicode.Scalar: Unicode.Scalar] = {
        let pairs = Array("""
            ⺂乛⺃乚⺅亻⺉刂⺎兀⺏尣⺐尢⺒巳⺓幺⺔彑⺖忄⺘扌⺙攵⺛旡⺞歺⺟母⺠民⺡氵⺢氺⺣灬⺤爫⺥爫⺦丬⺨犭⺩王⺫目⺬示⺭礻⺯糹⺰纟⺱罓⺲罒\
            ⺹耂⺺肀⺾艹⺿艹⻀艹⻁虎⻂衤⻃覀⻄西⻅见⻆角⻈讠⻉贝⻋车⻌辶⻍辶⻎辶⻐钅⻑長⻒镸⻓长⻔门⻖阝⻘青⻙韦⻚页⻛风⻜飞⻝食⻟飠⻠饣\
            ⻢马⻣骨⻤鬼⻥鱼⻦鸟⻧卤⻨麦⻩黄⻪黾⻫斉⻬齐⻭歯⻮齿⻯竜⻰龙⻱龜⻲亀⻳龟
            """.unicodeScalars)
        return Dictionary(uniqueKeysWithValues: stride(from: 0, to: pairs.count, by: 2).map { (pairs[$0], pairs[$0 + 1]) })
    }()
}

/// 一页上自带的注释和表单值。
struct PDFPageNotes {
    var visible: [String] = []
    var fields: [String] = []
    var comments: [PDFAnnotation] = []

    init(_ page: PDFPage) {
        let crop = page.bounds(for: .cropBox)
        for annotation in page.annotations where Self.isShown(annotation, in: crop) {
            let contents = annotation.contents?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            switch annotation.type {
            case "Widget": if let field = Self.field(annotation) { fields.append(field) }
            case "Link", "Popup": break
            case "FreeText": if !contents.isEmpty { visible.append(contents) }
            default: if !contents.isEmpty { comments.append(annotation) }
            }
        }
    }

    /// 用户在屏幕上看得到它吗。shouldDisplay 只管「不上屏幕」（NoView），「隐藏」（Hidden）的照样是 true，
    /// 而 PDFKit 两种都不画（2026-12-24 实测），所以隐藏那一位要自己看。
    private static func isShown(_ annotation: PDFAnnotation, in crop: CGRect) -> Bool {
        let hidden = 1 << 1
        let flags = (annotation.value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
        guard annotation.shouldDisplay, flags & hidden == 0 else { return false }
        let visible = annotation.bounds.intersection(crop)
        // 表单栏和写在页面上的字，没有面积就什么也不画，表单拿它当看不见的存储格。
        // 批注只记了一个点的也算看得见：别的阅读器会在那里画图标，或者列在批注栏里。
        return ["Widget", "FreeText"].contains(annotation.type) ? !visible.isEmpty : !visible.isNull
    }

    /// 只给填了的：没填的一张表能有几百个，名字又多半是机器起的。
    private static func field(_ annotation: PDFAnnotation) -> String? {
        let name = annotation.fieldName ?? "(unnamed)"
        switch annotation.widgetFieldType {
        case .button:
            guard annotation.widgetControlType != .pushButtonControl, annotation.buttonWidgetState == .onState else { return nil }
            let state = annotation.buttonWidgetStateString
            return "\(name): \(state.isEmpty ? "on" : state)"
        case .text, .choice:
            guard let value = annotation.widgetStringValue, !value.isEmpty else { return nil }
            return "\(name): \(annotation.isPasswordField ? "(hidden)" : value)"
        default: return nil
        }
    }
}
