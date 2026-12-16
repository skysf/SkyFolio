import Foundation
import MD4C
import SkyDocs

final class MarkdownParse {
    private final class Frame {
        let tag: String
        var attributes: String
        var html = ""
        var text = ""
        var offsets: ClosedRange<Int>?
        var slot: Int?
        var heading: Int?
        var fence: CChar = 0
        var row: [String] = []
        var rows: [[String]] = []
        var rowLines: [Int?] = []
        var headers = 0
        var note: String?
        var image: String?

        init(_ tag: String, _ attributes: String = "", slot: Int? = nil) {
            self.tag = tag
            self.attributes = attributes
            self.slot = slot
        }

        func extend(_ range: ClosedRange<Int>?) {
            guard let range else { return }
            if let old = offsets { offsets = min(old.lowerBound, range.lowerBound)...max(old.upperBound, range.upperBound) }
            else { offsets = range }
        }
    }

    private let source: MarkdownSource
    private var stack: [Frame] = []
    private var builder = DocumentBuilder()
    private var body = ""
    private var images: [String: String] = [:]
    private var links: [String: String] = [:]
    private var notes: [DocumentAnnotation] = []
    private var noteAnchors: [String: [String]] = [:]
    private var slugs: Set<String> = []
    private var slugCounts: [String: Int] = [:]
    private var lastLine: Int
    private var events = 0
    private var outputBytes = 0
    private let deadline = ContinuousClock.now + .seconds(8)
    var base: UInt = 0
    private(set) var exceeded = false

    init(source: MarkdownSource) {
        self.source = source
        lastLine = source.frontMatter ?? 0
        if let end = source.frontMatter {
            let raw = source.text(1...end)
            let value = end > 2 ? source.text(2...(end - 1)) : ""
            let slot = builder.reserve(.metadata)
            builder.fill(slot, text: value, markdown: raw, lines: 1...end)
            body = "<pre class=\"metadata\" data-block=\"\(builder.id(at: slot))\">\(MarkdownHTML.escape(value))</pre>"
        }
    }

    func finish() -> MarkdownDocumentContent {
        let annotations = notes.map {
            DocumentAnnotation(id: $0.id, kind: .footnotes, text: $0.text, anchors: noteAnchors[$0.id] ?? [])
        }
        return MarkdownDocumentContent(model: builder.finish(annotations: annotations), bodyHTML: body, images: images, links: links)
    }

    func enter(_ type: MD_BLOCKTYPE, _ detail: UnsafeMutableRawPointer?) -> Int32 {
        guard checkBudget() else { return 1 }
        closeTightParagraph()
        let escape = MarkdownHTML.escape
        let frame: Frame
        switch type {
        case MD_BLOCK_DOC: frame = Frame("")
        case MD_BLOCK_QUOTE: frame = Frame("blockquote")
        case MD_BLOCK_UL: frame = Frame("ul")
        case MD_BLOCK_OL:
            let start = detail!.load(as: MD_BLOCK_OL_DETAIL.self).start
            frame = Frame("ol", start == 1 ? "" : " start=\"\(start)\"")
        case MD_BLOCK_LI:
            let item = detail!.load(as: MD_BLOCK_LI_DETAIL.self)
            frame = Frame("li")
            if item.is_task != 0 {
                let checked = item.task_mark == 32 ? "" : " checked"
                frame.html = "<input type=\"checkbox\" disabled\(checked)> "
            }
        case MD_BLOCK_HR: frame = Frame("hr", slot: reserve(.rule))
        case MD_BLOCK_H:
            let level = Int(detail!.load(as: MD_BLOCK_H_DETAIL.self).level)
            frame = Frame("h\(level)", slot: reserve(.heading))
            frame.heading = level
        case MD_BLOCK_CODE:
            let code = detail!.load(as: MD_BLOCK_CODE_DETAIL.self)
            let language = MarkdownHTML.attribute(code.lang)
            frame = Frame("pre", language.isEmpty ? "" : " data-language=\"\(escape(language))\"", slot: reserve(.code))
            frame.fence = code.fence_char
        case MD_BLOCK_TABLE: frame = Frame("table", slot: reserve(.table))
        case MD_BLOCK_THEAD:
            frame = Frame("thead")
            stack.last?.headers = 1
        case MD_BLOCK_TBODY: frame = Frame("tbody")
        case MD_BLOCK_TR: frame = Frame("tr")
        case MD_BLOCK_TH, MD_BLOCK_TD:
            let tag = type == MD_BLOCK_TH ? "th" : "td"
            let alignment = detail!.load(as: MD_BLOCK_TD_DETAIL.self).align
            let value = [MD_ALIGN_LEFT: "left", MD_ALIGN_RIGHT: "right", MD_ALIGN_CENTER: "center"][alignment]
            frame = Frame(tag, value.map { " class=\"align-\($0)\"" } ?? "")
        case MD_BLOCK_FOOTNOTE_DEF_SECTION: frame = Frame("section", " class=\"footnotes\"")
        case MD_BLOCK_FOOTNOTE_DEF:
            let note = detail!.load(as: MD_BLOCK_FOOTNOTE_DEF_DETAIL.self)
            let id = "f\(note.id)"
            frame = Frame("div", " class=\"footnote\" id=\"footnote-\(id)\" data-block=\"\(id)\"")
            frame.html = "<a class=\"note-number\" href=\"#reference-\(id)-1\">\(note.id)</a>"
            frame.note = id
        default: frame = Frame("p", slot: reserve(.paragraph))
        }
        stack.append(frame)
        return 0
    }

    func enter(_ type: MD_SPANTYPE, _ detail: UnsafeMutableRawPointer?) -> Int32 {
        guard checkBudget() else { return 1 }
        openTightParagraph()
        let escape = MarkdownHTML.escape
        let frame: Frame
        switch type {
        case MD_SPAN_EM: frame = Frame("em")
        case MD_SPAN_STRONG: frame = Frame("strong")
        case MD_SPAN_CODE: frame = Frame("code")
        case MD_SPAN_DEL: frame = Frame("del")
        case MD_SPAN_A:
            let link = detail!.load(as: MD_SPAN_A_DETAIL.self)
            let destination = MarkdownHTML.attribute(link.href)
            frame = Frame("a", " href=\"\(escape(linkURL(destination)))\"")
        case MD_SPAN_IMG:
            let image = detail!.load(as: MD_SPAN_IMG_DETAIL.self)
            let destination = MarkdownHTML.attribute(image.src)
            frame = Frame("img", slot: reserve(.image))
            frame.image = destination
            if let slot = frame.slot { images[builder.id(at: slot)] = destination }
        case MD_SPAN_FOOTNOTE_REF:
            let reference = detail!.load(as: MD_SPAN_FOOTNOTE_REF_DETAIL.self)
            let id = "f\(reference.id)"
            if let slot = stack.reversed().compactMap(\.slot).first {
                let block = builder.id(at: slot)
                if noteAnchors[id]?.last != block { noteAnchors[id, default: []].append(block) }
            }
            frame = Frame("sup", " id=\"reference-\(id)-\(reference.ref_id)\"")
            frame.html = "<a href=\"#footnote-\(id)\">\(reference.id)</a>"
        default: frame = Frame("span")
        }
        stack.append(frame)
        return 0
    }

    func text(_ type: MD_TEXTTYPE, _ bytes: UnsafePointer<CChar>, _ count: Int) -> Int32 {
        guard checkBudget(bytes: count) else { return 1 }
        openTightParagraph()
        guard let frame = stack.last else { return 0 }
        let value: String
        switch type {
        case MD_TEXT_NULLCHAR: value = "�"
        case MD_TEXT_BR, MD_TEXT_SOFTBR: value = "\n"
        case MD_TEXT_ENTITY: value = MarkdownHTML.entity(bytes, count: count)
        default: value = String(decoding: UnsafeRawBufferPointer(start: bytes, count: count), as: UTF8.self)
        }
        frame.text += value
        frame.html += type == MD_TEXT_BR ? "<br>\n" : MarkdownHTML.escape(value)
        let address = UInt(bitPattern: bytes)
        if address >= base, address - base < source.bytes.count, count > 0,
           count <= source.bytes.count - Int(address - base) {
            let start = Int(address - base)
            frame.extend(start...(start + count - 1))
        }
        return 0
    }

    func leaveBlock() -> Int32 {
        closeTightParagraph()
        return leave()
    }

    func leave() -> Int32 {
        guard checkBudget(), let frame = stack.popLast() else { return 1 }
        let parent = stack.last
        parent?.extend(frame.offsets)
        if let parent, !parent.tag.isEmpty {
            if !parent.text.isEmpty, ["p", "tr", "li"].contains(frame.tag) { parent.text += "\n" }
            parent.text += frame.text
        }
        switch frame.tag {
        case "th", "td": parent?.row.append(frame.text)
        case "tr":
            parent?.rows.append(frame.row)
            parent?.rowLines.append(frame.offsets.map { source.line(at: $0.lowerBound) })
        case "thead", "tbody":
            parent?.rows.append(contentsOf: frame.rows)
            parent?.rowLines.append(contentsOf: frame.rowLines)
        default: break
        }

        if let id = frame.note {
            notes.append(DocumentAnnotation(id: id, kind: .footnotes, text: frame.text, anchors: []))
        }
        var attributes = frame.attributes
        if let slot = frame.slot {
            let id = builder.id(at: slot)
            if frame.heading != nil {
                attributes += " id=\"\(MarkdownHTML.escape(slug(frame.text)))\""
            }
            attributes += " data-block=\"\(id)\""
            let lines = sourceLines(frame)
            let table = frame.tag == "table" ? DocumentTable(rows: frame.rows, headerRows: frame.headers) : nil
            let value = table.map { $0.rows.map { $0.joined(separator: " | ") }.joined(separator: "\n") } ?? frame.text
            // 表格与图片也有各自的编号，可由 AI 单独引用。
            let markdown = frame.image.map { "![\(frame.text)](\($0))" } ?? lines.map(source.text)
                ?? (frame.tag == "hr" ? "---" : value)
            builder.fill(slot, text: value, markdown: markdown, lines: lines, level: frame.heading, table: table)
        }

        let html: String
        switch frame.tag {
        case "": html = frame.html
        case "hr": html = "<hr\(attributes)>"
        case "pre": html = "<pre\(attributes)><code>\(frame.html)</code></pre>"
        case "table": html = "<div class=\"table-scroll\"><table\(attributes)>\(frame.html)</table></div>"
        case "img":
            guard let slot = frame.slot else {
                parent?.html += MarkdownHTML.escape(frame.text)
                return 0
            }
            let id = builder.id(at: slot)
            let alt = MarkdownHTML.escape(frame.text)
            let destination = frame.image ?? ""
            let url = URLComponents(string: destination, encodingInvalidCharacters: true)
            let insideLink = stack.contains { $0.tag == "a" }
            if url?.scheme == nil, url?.host == nil, url?.path.isEmpty == false, url?.path.hasPrefix("/") == false {
                let label = alt.isEmpty ? MarkdownHTML.escape(String(localized: "Show local image")) : alt
                let fallback = insideLink ? "<span data-image-fallback>\(label)</span>"
                    : "<a data-image-fallback href=\"skyfolio-image-link://document/\(id)\">\(label)</a>"
                html = "<span\(attributes) class=\"local-image\"><img src=\"skyfolio-image://local/\(id)\" alt=\"\(alt)\">\(fallback)</span>"
            } else if let scheme = url?.scheme?.lowercased(), ["http", "https"].contains(scheme), url?.host != nil, !insideLink {
                let label = frame.text.isEmpty ? String(localized: "Open remote image") : frame.text
                html = "<a\(attributes) class=\"image-placeholder\" href=\"\(MarkdownHTML.escape(linkURL(destination)))\">\(MarkdownHTML.escape(label))</a>"
            } else {
                html = "<span\(attributes) class=\"image-placeholder\">\(alt)</span>"
            }
        default: html = "<\(frame.tag)\(attributes)>\(frame.html)</\(frame.tag)>"
        }
        if let parent { parent.html += html } else { body += html }
        return 0
    }

    private func reserve(_ kind: DocumentBlock.Kind) -> Int? {
        stack.contains(where: { $0.note != nil || $0.image != nil }) ? nil : builder.reserve(kind)
    }

    private func openTightParagraph() {
        guard stack.last?.tag == "li" else { return }
        let frame = Frame("p", slot: reserve(.paragraph))
        stack.append(frame)
        tightParagraph = frame
    }

    private func closeTightParagraph() {
        // 紧列表的段落 md4c 不发回调，先把直接属于 li 的文字收成独立块。
        if stack.count >= 2, stack.last?.tag == "p", stack[stack.count - 2].tag == "li",
           tightParagraph === stack.last {
            tightParagraph = nil
            _ = leave()
        }
    }

    private weak var tightParagraph: Frame?

    private func sourceLines(_ frame: Frame) -> ClosedRange<Int>? {
        var start = frame.offsets.map { source.line(at: $0.lowerBound) }
        var end = frame.offsets.map { source.line(at: $0.upperBound) }
        if frame.tag == "hr", start == nil {
            var candidate = lastLine + 1
            while candidate <= source.line(at: source.bytes.count), content(in: candidate).isEmpty { candidate += 1 }
            let marker = content(in: candidate).filter { !$0.isWhitespace }
            if marker.count >= 3, let first = marker.first, "-*_".contains(first), marker.allSatisfy({ $0 == first }) {
                start = candidate
                end = candidate
            }
        }
        if let first = start, let last = end, frame.heading != nil, !content(in: first).hasPrefix("#") {
            let underline = content(in: last + 1)
            if let mark = underline.first, "-=".contains(mark), underline.allSatisfy({ $0 == mark }) { end = last + 1 }
        }
        if frame.tag == "table" {
            // 用有文字的实际行反推出表头。空表头不发回调，不能把数据行当成表头去扩范围。
            let heads = Set(frame.rowLines.enumerated().compactMap { index, line in
                line.map { $0 - index - (index == 0 ? 0 : 1) }
            })
            guard heads.count == 1, let first = heads.first, first > lastLine else { return nil }
            start = first
            end = first + frame.rows.count
        }
        if frame.fence != 0, let mark = Unicode.Scalar(Int(frame.fence)) {
            let fence = Character(mark)
            var markerLine = (start ?? lastLine + 2) - 1
            while markerLine > lastLine + 1, content(in: markerLine).isEmpty { markerLine -= 1 }
            if content(in: markerLine).prefix(while: { $0 == fence }).count >= 3 {
                start = markerLine
                var next = (end ?? markerLine) + 1
                let last = source.line(at: source.bytes.count)
                while next < last, content(in: next).isEmpty { next += 1 }
                let closing = content(in: next)
                let minimum = content(in: markerLine).prefix(while: { $0 == fence }).count
                if closing.count >= minimum && closing.allSatisfy({ $0 == fence }) {
                    end = next
                } else if next >= last && closing.isEmpty {
                    end = max(end ?? markerLine, last - (source.line(last).isEmpty ? 1 : 0))
                } else {
                    return nil
                }
            }
        }
        guard let start, let end, start <= end else { return nil }
        if frame.image == nil { lastLine = max(lastLine, end) }
        return start...end
    }

    private func content(in line: Int) -> Substring {
        source.line(line).trimmingCharacters(in: .whitespaces).drop(while: { $0 == ">" || $0 == " " })
    }

    private func slug(_ title: String) -> String {
        let normalized = title.lowercased()
        let base = String(normalized.compactMap { character -> Character? in
            if character.isWhitespace { return "-" }
            return character.isLetter || character.isNumber || character == "-" || character == "_" ? character : nil
        })
        let name = base.isEmpty ? "heading" : base
        var alternative = name
        var number = slugCounts[name, default: 1]
        while !slugs.insert(alternative).inserted { alternative = "\(name)-\(number)"; number += 1 }
        slugCounts[name] = number
        return alternative
    }

    private func linkURL(_ destination: String) -> String {
        if destination.hasPrefix("#") { return destination }
        let id = "l\(links.count + 1)"
        links[id] = destination
        return "skyfolio-link://document/\(id)"
    }

    private func checkBudget(bytes: Int = 0) -> Bool {
        events += 1
        outputBytes += bytes
        if stack.count > 96 || events > 500_000 || outputBytes > 12 * 1024 * 1024
            || (events.isMultiple(of: 1024) && ContinuousClock.now > deadline) { exceeded = true }
        return !exceeded
    }
}
