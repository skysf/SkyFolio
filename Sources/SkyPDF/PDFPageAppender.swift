import CoreGraphics
import Foundation
import PDFKit

/// 在原文件末尾追加标注：原来的字节一个不动，只新增标注的内容和字体、改写有标注那几页的页面对象。
/// 所以表单、目录、链接、附件、页码、图层、无障碍标签和文字层都原样留下，文件也只大一点点。
///
/// 让 PDFKit 重写整份文件的话，每一页的字体都会重新嵌一遍：中文的文字层会坏（搜不到、复制出来是部首，2026-12-24 用
/// pdftotext 实测），几个共用的字体变成几百份。那条路只留给这里做不了的：加密的、结构读不懂的、只导出部分页的
/// （没选的页会留在文件里，等于把用户不想给的页发出去了）。
struct PDFPageAppender {
    let source: Data
    /// 只读，不改它：做不成时还要拿它走另一条路。
    let document: PDFDocument
    let pages: [PDFPage]
    let markups: [Int: [PDFMarkup]]

    /// 做好并且核对过的文件；哪一步做不成、哪一条对不上，都返回 nil，由调用方走另一条路。
    func run() throws -> Data? {
        guard let reader = PDFObjectReader(source), let raw = reader.pages(), raw.count == pages.count else { return nil }
        let numbers = markups.keys.sorted()
        // 同一个页面对象出现两次的话，改一页另一页跟着变。
        guard Set(raw.map(\.reference)).count == raw.count else { return nil }

        // 每页一层画在页面内容上；被原来的注释挡住的标注，另外各画一层，放到最上面。
        var layers: [PDFOverlay.Layer] = [], plans: [(number: Int, closing: String, covering: PDFCoveringAnnotations, raised: [PDFMarkup])] = []
        for number in numbers {
            try Task.checkCancellation()
            let page = pages[number], size = PDFPageGeometry(page).size, added = markups[number] ?? []
            guard size.width > 0, size.height > 0, size.width < 100_000, size.height < 100_000,
                  let closing = page.pageRef.flatMap(PDFContentBalance.closing) else { return nil }
            let covering = PDFCoveringAnnotations(on: page, over: added).onlyFields, raised = covering.markupsBehindNotes(added), hidden = Set(raised.map(\.id))
            layers.append(PDFOverlay.Layer(size: size) { context in
                covering.draw(in: context)
                for markup in added {
                    // 放到最上面的那些，在页面内容里只留看不见的字，搜索和复制要靠它。
                    if hidden.contains(markup.id), case .text = markup.content { context.setTextDrawingMode(.invisible) }
                    defer { context.setTextDrawingMode(.fill) }
                    if hidden.contains(markup.id), case .image = markup.content { continue }
                    guard try markup.drawForExport(in: context) else { throw PDFExportError.renderFailed(page: number + 1) }
                }
            })
            layers += raised.map { markup in
                PDFOverlay.Layer(size: size) { context in
                    guard try markup.drawForExport(in: context) else { throw PDFExportError.renderFailed(page: number + 1) }
                }
            }
            plans.append((number, closing, covering, raised))
        }
        guard let overlay = try PDFOverlay.file(layers), let drawn = overlay.pages(), drawn.count == layers.count else { return nil }

        var update = PDFUpdate(reader), importer = PDFObjectImporter(overlay, pages: drawn), next = 0
        for plan in plans {
            try Task.checkCancellation()
            // 层里的坐标是转正以后、左下角原点；PDFKit 给的正好是它的反方向。
            let page = pages[plan.number], size = PDFPageGeometry(page).size, matrix = page.transform(for: .cropBox).inverted()
            guard let content = PDFOverlay.form(drawn[next], importer: &importer, area: CGRect(origin: .zero, size: size), matrix: matrix, into: &update) else { return nil }
            next += 1
            var notes: [Data] = []
            for markup in plan.raised {
                // 只露出这一项标注那么大一块，不挡着别处的链接和文字。
                let frame = CGRect(x: markup.frame.minX, y: size.height - markup.frame.maxY, width: markup.frame.width, height: markup.frame.height)
                    .insetBy(dx: -4, dy: -4).intersection(CGRect(origin: .zero, size: size))
                guard !frame.isEmpty, let look = PDFOverlay.form(drawn[next], importer: &importer, area: frame, matrix: matrix, into: &update) else { return nil }
                next += 1
                let note = update.reserve()
                update.set(note, Self.note(look, in: frame.applying(matrix), on: raw[plan.number].reference))
                notes.append(note.bytes)
            }
            guard let rewritten = marked(raw[plan.number], adding: content, closing: plan.closing, notes: notes, into: &update) else { return nil }
            update.set(raw[plan.number].reference, rewritten)
            guard try plan.covering.isEmpty || clear(plan.covering.fields, on: plan.number, raw[plan.number], in: &update) else { return nil }
        }
        let marked = Dictionary(uniqueKeysWithValues: plans.map { plan in
            (plan.number, PDFAppendCheck.Marked(markups: markups[plan.number] ?? [], raised: Set(plan.raised.map(\.id)), covering: plan.covering))
        })
        guard let result = update.written(), try PDFAppendCheck.accepts(result, source: source, original: document, pages: pages, marked: marked) else { return nil }
        return result
    }

    /// 改写过的页面对象。原来的内容流一个不动，前后各接一小段：前面存一份图形状态，后面收好、还原，再画标注。
    private func marked(_ page: PDFObjectReader.Page, adding form: PDFSyntax.Reference, closing: String, notes: [Data],
                      into update: inout PDFUpdate) -> PDFSyntax.Dictionary? {
        let reader = update.reader
        var dictionary = page.dictionary, resources = PDFSyntax.Dictionary(), objects = PDFSyntax.Dictionary()
        if let value = page.value("Resources") {
            guard let old = reader.dictionary(value) else { return nil }
            resources = old
        }
        if let value = resources["XObject"] {
            guard let old = reader.dictionary(value) else { return nil }
            objects = old
        }
        var name = "SkyFolioMarkup", suffix = 1
        while objects[name] != nil { suffix += 1; name = "SkyFolioMarkup\(suffix)" }
        objects[name] = form.bytes
        resources["XObject"] = objects.bytes
        dictionary["Resources"] = resources.bytes

        var contents: [Data] = []
        if let value = page.dictionary["Contents"] {
            if let resolved = reader.resolved(value), let items = PDFSyntax.items(resolved) { contents = items } else {
                guard let reference = PDFSyntax.Reference(value), reader.stream(of: reference) != nil else { return nil }
                contents = [value]
            }
            guard contents.allSatisfy({ PDFSyntax.Reference($0) != nil }) else { return nil }
        }
        let before = update.reserve(), after = update.reserve()
        update.set(before, stream: Data("q\n".utf8))
        update.set(after, stream: Data("\n\(closing)\nq /\(name) Do Q\n".utf8))
        dictionary["Contents"] = PDFSyntax.list([before.bytes] + contents + [after.bytes])

        if !notes.isEmpty {
            var annotations: [Data] = []
            if let value = page.dictionary["Annots"] {
                guard let items = PDFSyntax.items(reader.resolved(value)) else { return nil }
                annotations = items
            }
            dictionary["Annots"] = PDFSyntax.list(annotations + notes)
        }
        return dictionary
    }

    /// 放到最上面的一项标注。阅读器按先后画注释，排在最后的压在最上面。锁着、只读，点不动也拖不走。
    private static func note(_ look: PDFSyntax.Reference, in rect: CGRect, on page: PDFSyntax.Reference) -> PDFSyntax.Dictionary {
        var note = PDFSyntax.Dictionary()
        note["Type"] = Data("/Annot".utf8)
        note["Subtype"] = Data("/Stamp".utf8)
        note["Rect"] = PDFOverlay.numbers([rect.minX, rect.minY, rect.maxX, rect.maxY])
        // 打印 4、只读 64、锁定 128、内容锁定 512。
        note["F"] = Data("708".utf8)
        note["P"] = page.bytes
        note["AP"] = Data("<< /N ".utf8) + look.bytes + Data(" >>".utf8)
        return note
    }

    /// 压住标注的表单栏换成透明底：底色已经画进页面、垫在标注下面了。栏还是原来那个对象，值、名字、能不能填都不动，
    /// 只换外观。新外观由 PDFKit 在一张白纸上画出来，搬过来用。
    private func clear(_ fields: [PDFAnnotation], on number: Int, _ page: PDFObjectReader.Page, in update: inout PDFUpdate) throws -> Bool {
        let reader = update.reader
        guard let items = PDFSyntax.items(reader.resolved(page.dictionary["Annots"])), let copy = PDFDocument(data: source)?.page(at: number) else { return false }
        let places = fields.compactMap { field in pages[number].annotations.firstIndex { $0 === field } }, copies = copy.annotations
        guard places.count == fields.count, places.allSatisfy(copies.indices.contains) else { return false }
        let blank = PDFPage(), paper = PDFDocument()
        blank.setBounds(pages[number].bounds(for: .mediaBox), for: .mediaBox)
        paper.insert(blank, at: 0)
        for place in places {
            let field = copies[place]
            copy.removeAnnotation(field)
            PDFCoveringAnnotations.clearBackground(of: field)
            blank.addAnnotation(field)
        }
        guard let drawn = paper.dataRepresentation().flatMap(PDFObjectReader.init), let sheet = drawn.pages()?.first,
              let looks = PDFSyntax.items(drawn.resolved(sheet.value("Annots"))),
              looks.count == fields.count else { return false }
        var importer = PDFObjectImporter(drawn, pages: [sheet]), changed: Set<PDFSyntax.Reference> = []
        for (field, look) in zip(fields, looks) {
            // 按位置找原来的对象：同一个地方只有一个栏才算数。
            let matches = items.compactMap(PDFSyntax.Reference.init).filter { reference in
                guard let widget = reader.dictionary(of: reference), PDFSyntax.name(widget["Subtype"]) == "Widget",
                      let box = PDFSyntax.numbers(reader.resolved(widget["Rect"])), box.count == 4 else { return false }
                // 拆开写、类型写明：连成一长串时，CI 上旧一点的编译器推断不出来，编不过。
                let sides: [Double] = [min(box[0], box[2]), min(box[1], box[3]), max(box[0], box[2]), max(box[1], box[3])]
                let bounds = field.bounds
                let edges: [CGFloat] = [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY]
                var distance = 0.0
                for (side, edge) in zip(sides, edges) { distance += abs(side - Double(edge)) }
                return distance < 1
            }
            guard matches.count == 1, changed.insert(matches[0]).inserted, var widget = reader.dictionary(of: matches[0]),
                  let appearance = drawn.dictionary(look)?["AP"].flatMap(drawn.resolved).flatMap({ importer.bring($0, into: &update) }) else { return false }
            widget["AP"] = appearance
            if var style = widget["MK"].flatMap(reader.dictionary) {
                style["BG"] = nil
                widget["MK"] = style.bytes
            }
            update.set(matches[0], widget)
        }
        return true
    }
}

extension PDFMarkup {
    /// 照片先换成适合放进 PDF 的字节。解不开返回 false。
    func drawForExport(in context: CGContext) throws -> Bool {
        guard case .image(let data) = content else { return draw(in: context) }
        guard let safe = PDFMarkupImage.forExport(data) else { return false }
        var copy = self
        copy.content = .image(safe)
        return copy.draw(in: context)
    }
}
