import AppKit
import SkyDocs
import SkySheetMCPKit
import SkyMarkdown
import SkyText

@MainActor
enum AIDocumentTools {
    private static weak var lastUsed: ReadOnlyDocument?
    static var open: [ReadOnlyDocument] {
        NSDocumentController.shared.documents.compactMap { $0 as? ReadOnlyDocument }.filter { $0.snapshot != nil }
    }

    static var current: ReadOnlyDocument? {
        let documents = open
        if let lastUsed, documents.contains(where: { $0 === lastUsed }) { return lastUsed }
        if let active = WorkspaceWindowController.shared.activeDocument as? ReadOnlyDocument,
           documents.contains(where: { $0 === active }) { return active }
        if let front = NSDocumentController.shared.currentDocument as? ReadOnlyDocument,
           documents.contains(where: { $0 === front }) { return front }
        return documents.count == 1 ? documents[0] : nil
    }

    static func label(_ document: ReadOnlyDocument) -> String {
        document.fileURL?.lastPathComponent ?? document.displayName ?? "Untitled"
    }

    static func makeCurrent(_ document: ReadOnlyDocument) { lastUsed = document }

    static func resolve(_ arguments: AIToolArguments) throws -> ReadOnlyDocument {
        let documents = open
        guard !documents.isEmpty else { throw AIToolError("No document is open. Use open_file with a path the user provided.") }
        if let name = try arguments.string("document"), !name.isEmpty {
            let path = (name as NSString).expandingTildeInPath
            let matches = documents.filter { document in
                if path.hasPrefix("/") {
                    return document.fileURL?.standardizedFileURL == URL(fileURLWithPath: path).standardizedFileURL
                }
                return label(document).caseInsensitiveCompare(name) == .orderedSame
            }
            guard let document = matches.first, matches.count == 1 else {
                throw AIToolError(matches.isEmpty ? "No open document matches \(name). See get_status."
                                  : "Several open documents match \(name). Pass the full path.")
            }
            return document
        }
        guard let current else { throw AIToolError("Several documents are open. Pass a name or path from get_status.") }
        return current
    }

    static func clearReadMarks() {
        for document in open where !document.readBlocks.isEmpty { document.readBlocks = [] }
        AIMarkdownTools.advanceRound()
    }

    static func summary(_ document: ReadOnlyDocument, current: Bool, withPosition: Bool = true) async -> [String: JSONValue] {
        let markdown = document as? MarkdownDocument
        let office = document as? OfficeDocument
        let pdf = document as? SkyPDFDocument
        // PDF 的文字可能要读好几秒：概况不等，先开始读，读完之前文字这几项给 null。
        pdf?.startReadingText()
        let model = try? openModel(document)
        let sourcePosition = withPosition ? markdown?.editor?.sourcePosition() : nil
        let shownPosition = withPosition && sourcePosition == nil ? await office?.position() : nil
        let position = withPosition && sourcePosition == nil && office == nil ? await document.markdownPreview?.position() : sourcePosition ?? shownPosition
        let selection: JSONValue
        if let position, !position.selectedText.isEmpty {
            selection = [
                "blocks": .array(position.selectedBlocks.map(JSONValue.string)),
                "text": .string(position.selectedText)
            ]
        } else {
            selection = .null
        }
        var result: [String: JSONValue] = [
            "document": .string(label(document)),
            "path": document.fileURL.map { .string($0.path) } ?? .null,
            "kind": .string(document.kind.rawValue),
            "current": .bool(current),
            "editable": .bool(markdown != nil || office?.content.map { $0.lockMessage == nil } ?? false),
            "unsaved_changes": .bool(markdown?.isDocumentEdited ?? office?.isDocumentEdited ?? pdf?.isDocumentEdited ?? false),
            "save_error": (markdown?.saveErrorDescription ?? office?.saving?.problem ?? pdf?.draftError?.localizedDescription).map(JSONValue.string) ?? .null,
            "title": .string((pdf == nil ? model?.title : nil) ?? label(document)),
            "blocks": .number(Double(model?.blocks.count ?? 0)),
            "tables": .number(Double(model?.blocks.count(where: { $0.table != nil }) ?? 0)),
            "unreadable": .number(Double(model?.unreadable.count ?? 0)),
            "user_is_on": position?.block.map(JSONValue.string) ?? .null,
            "selection": selection,
            "reloaded_at": document.reloadedAt.map { .string($0.ISO8601Format()) } ?? .null,
            "reload_error": document.reloadError.map(JSONValue.string) ?? .null
        ]
        if let size = office?.content?.pageSize {
            result["slides"] = .number(Double(model?.blocks.count(where: { $0.kind == .slide }) ?? 0))
            result["slide_size"] = ["width": .number(size.width), "height": .number(size.height)]
        }
        if let pdf, let session = pdf.session {
            result["pages"] = .number(Double(session.pageSizes.count))
            result["user_is_on_page"] = .number(Double(session.page + 1))
            result["user_is_on"] = model.flatMap { SkyPDFDocument.heading(ofPage: session.page, in: $0) }.map { .string($0) } ?? .null
            result["text_ready"] = .bool(model != nil)
            result["text_error"] = pdf.textError.map { .string($0.localizedDescription) } ?? .null
            if model == nil {
                for key in ["blocks", "tables", "unreadable"] { result[key] = .null }
                result["text_note"] = pdf.textError == nil
                    ? "SkyFolio is still reading this PDF's text. describe_document, read_document and find_in_document wait for it."
                    : "SkyFolio could not read this PDF's text. describe_document, read_document and find_in_document try again."
            }
        }
        return result
    }

    static func describe(_ arguments: AIToolArguments, _ call: AIToolCall) async throws -> AIToolResult {
        let document = try resolve(arguments)
        makeCurrent(document)
        let model = try await currentModel(document, call)
        var result = await summary(document, current: document === current)
        var tables: [JSONValue] = [], headings: [JSONValue] = []
        var parents: [(id: String, level: Int)] = []
        for block in model.blocks {
            if let level = block.level {
                while let parent = parents.last, parent.level >= level { parents.removeLast() }
                if headings.count < 500 {
                    headings.append([
                        "block": .string(block.id), "title": .string(String(block.text.prefix(250))),
                        "level": .number(Double(level)), "parent": parents.last.map { .string($0.id) } ?? .null,
                        "line": block.lines.map { .number(Double($0.lowerBound)) } ?? .null
                    ])
                }
                parents.append((block.id, level))
            }
            if let table = block.table, tables.count < 500 {
                tables.append([
                    "table": .string(block.id), "rows": .number(Double(table.rows.count)),
                    "columns": .number(Double(table.columns)), "section": parents.last.map { .string($0.id) } ?? .null
                ])
            }
        }
        result["outline"] = .array(headings)
        result["table_list"] = .array(tables)
        result["outline_truncated"] = .bool(model.blocks.count(where: { $0.level != nil }) > headings.count)
        result["tables_truncated"] = .bool(model.blocks.count(where: { $0.table != nil }) > tables.count)
        result["images"] = .number(Double(model.blocks.count(where: { $0.kind == .image })))
        for kind in DocumentAnnotation.Kind.allCases {
            result[kind.rawValue] = .number(Double(model.annotations.count(where: { $0.kind == kind })))
        }
        result["unreadable_types"] = .array(model.unreadable.map(JSONValue.string))
        addReloadNotice(document, to: &result)
        return .ok(.object(result))
    }

    static func read(_ arguments: AIToolArguments, _ call: AIToolCall) async throws -> AIToolResult {
        let document = try resolve(arguments)
        let model = try await currentModel(document, call)
        let source = (document as? MarkdownDocument)?.source
        let index = source.map { MarkdownLineIndex($0.text) }
        func rawBlock(_ block: DocumentBlock) -> String? {
            guard let source, let index, let range = AIMarkdownTools.editableRange(block, index: index) else { return nil }
            return try? source.substring(in: range)
        }
        var result: [String: JSONValue] = ["document": .string(label(document))]
        if let source { result["document_fingerprint"] = .string(AIMarkdownTools.fingerprint(source.text)) }
        let isWord = document is OfficeDocument
        var includes = try arguments.stringArray("include") ?? []
        let wantsLayout = includes.contains("layout")
        includes.removeAll { $0 == "layout" }
        guard let kinds = try? Set(includes.map({ name in
            guard let kind = DocumentAnnotation.Kind(rawValue: name) else { throw AIToolError(name) }
            return kind
        })) else { throw AIToolError("include accepts footnotes, endnotes, comments, revisions, notes and layout.") }

        if let tableID = try arguments.string("table") {
            guard !["section", "from", "to", "next"].contains(where: arguments.has),
                  let index = model.index(of: tableID), let table = model.blocks[index].table else {
                throw AIToolError("Pass a table id from describe_document without a section, block range or next cursor.")
            }
            try readTable(table, id: model.blocks[index].id, arguments: arguments, result: &result)
            if let text = rawBlock(model.blocks[index]) ?? (isWord ? model.blocks[index].markdown : nil) { result["fingerprint"] = .string(AIMarkdownTools.fingerprint(text)) }
            mark([model.blocks[index].id], in: document)
        } else {
            guard !arguments.has("start_row") else { throw AIToolError("start_row requires a table id.") }
            let range = try blockRange(arguments, model: model)
            // Word 的块照 Markdown 写法给，指纹就是这段写法的。
            let page = try readPage(arguments, model: model, range: range, includes: kinds,
                                    rawBlock: isWord ? { [.paragraph, .heading, .table, .slide, .image].contains($0.kind) ? $0.markdown : nil } : rawBlock)
            result["blocks"] = .array(page.items)
            result["annotations"] = .array(page.annotations)
            result["next"] = page.next.map(JSONValue.string) ?? .null
            result["has_revisions"] = .bool(model.annotations.contains { $0.kind == .revisions })
            // 这几页上的形状各在哪：挪东西、加文本框之前要看。
            if wantsLayout, let content = (document as? OfficeDocument)?.content {
                let slides = model.blocks[range].filter { $0.kind == .slide && page.ids.contains($0.id) }.map(\.id)
                result["layout"] = content.layout(of: slides) ?? .null
            }
            mark(page.ids, in: document)
        }
        if call.isQueued { makeCurrent(document) }
        addReloadNotice(document, to: &result)
        return .ok(.object(result))
    }

    static func find(_ arguments: AIToolArguments, _ call: AIToolCall) async throws -> AIToolResult {
        let query = try arguments.requiredString("query")
        let named = arguments.has("document")
        let documents = named ? [try resolve(arguments)] : open
        let options: String.CompareOptions = try arguments.bool("case_sensitive") == true ? [.literal] : [.caseInsensitive]
        let limit = min(100, max(1, try arguments.int("limit") ?? 100))
        var matches: [JSONValue] = []
        var notices: [JSONValue] = []
        // 单独点名的文件读不了要说清楚；一起搜很多文件时跳过它，但要告诉 AI 这份没搜到。
        func skip(_ document: ReadOnlyDocument, _ error: any Error) throws {
            if named { throw error }
            let reason = (error as? AIToolError)?.message ?? error.localizedDescription
            notices.append(["document": .string(label(document)), "notice": .string("Not searched. \(reason)")])
        }
        func searchDocument(_ document: ReadOnlyDocument, _ model: DocumentModel) {
            var ids: Set<String> = []
            func search(_ text: String, id: String) {
                var offset = text.startIndex
                while matches.count < limit,
                      let hit = text.range(of: query, options: options, range: offset..<text.endIndex),
                      !hit.isEmpty {
                    let start = text.index(hit.lowerBound, offsetBy: -44, limitedBy: text.startIndex) ?? text.startIndex
                    let end = text.index(hit.upperBound, offsetBy: 44, limitedBy: text.endIndex) ?? text.endIndex
                    matches.append([
                        "document": .string(label(document)), "path": document.fileURL.map { .string($0.path) } ?? .null,
                        "block": .string(id), "excerpt": .string(String(text[start..<end].prefix(240)))
                    ])
                    ids.insert(id)
                    offset = hit.upperBound
                }
            }
            for block in model.blocks where matches.count < limit {
                search(block.text.isEmpty ? block.markdown : block.text, id: block.id)
            }
            for annotation in model.annotations where matches.count < limit { search(annotation.text, id: annotation.id) }
            mark(ids, in: document)
            var notice: [String: JSONValue] = [:]
            addReloadNotice(document, to: &notice)
            if !notice.isEmpty {
                notice["document"] = .string(label(document))
                notices.append(.object(notice))
            }
        }
        // 现在就有内容的先搜完，它们可能马上被后面的调用改掉。没读好的 PDF 一起开始读，让出队伍以后再等，
        // 所有的共用一个时限：一份一份各等各的，几份慢的加起来客户端早就超时了。
        var unread: [SkyPDFDocument] = []
        for document in documents where matches.count < limit {
            if let pdf = document as? SkyPDFDocument, pdf.text == nil {
                pdf.startReadingText()
                unread.append(pdf)
                continue
            }
            do { searchDocument(document, try openModel(document)) } catch { try skip(document, error) }
        }
        if named { makeCurrent(documents[0]) }
        if !unread.isEmpty, matches.count < limit { call.leaveQueue() }
        for pdf in unread where matches.count < limit {
            do { searchDocument(pdf, try await text(of: pdf, until: call.textDeadline)) } catch { try skip(pdf, error) }
        }
        return .ok(["matches": .array(matches), "limit_reached": .bool(matches.count == limit), "notices": .array(notices)])
    }

    /// 翻页、切标签分先后，等文字时不能让出队伍（两次 show 会倒过来），所以只短等。
    /// 块编号来自 describe、read、find，它们已经等过文字，平常这里不用等。
    private static let showWait: Duration = .seconds(5)

    static func show(_ arguments: AIToolArguments, _ call: AIToolCall) async throws -> AIToolResult {
        let document = try resolve(arguments)
        let requested = try arguments.string("block")?.lowercased()
        var page: Int?
        if let requested {
            let model: DocumentModel
            if let pdf = document as? SkyPDFDocument { model = try await text(of: pdf, until: min(call.textDeadline, .now + showWait)) }
            else { model = try openModel(document) }
            guard model.index(of: requested) != nil || model.annotations.contains(where: { $0.id == requested }) else {
                throw AIToolError("No block \(requested) in this document. Use describe_document or read_document.")
            }
            page = document.kind == .pdf ? SkyPDFDocument.page(of: requested, in: model) : nil
        }
        // 用户正在这份 PDF 上打字：不把页面从他眼前翻走。
        let session = (document as? SkyPDFDocument)?.session
        let turnsPage = page != nil && session?.isEditingText == false
        if let page, let session, turnsPage { session.page = min(page, session.pageSizes.count - 1) }
        if let requested {
            if let markdown = document as? MarkdownDocument, let editor = markdown.editor { editor.show(requested) }
            else if let office = document as? OfficeDocument { office.show(requested) }
            else { document.markdownPreview?.show(requested) }
        }
        let isInView = AIWorkbookTools.bringForward(document)
        makeCurrent(document)
        var result: [String: JSONValue] = ["shown": isInView ? .string(label(document)) : .null, "block": requested.map(JSONValue.string) ?? .null]
        result["navigation_available"] = .bool(isInView && (document.markdownPreview != nil || session != nil || document is OfficeDocument))
        if let page { result["page"] = .number(Double(page + 1)) }
        if page != nil, !turnsPage {
            result["navigation_available"] = false
            result["message"] = "The user is typing on this PDF, so SkyFolio did not turn the page."
        }
        if !isInView { result["message"] = .string(AIWorkbookTools.notInView(label(document))) }
        addReloadNotice(document, to: &result)
        return .ok(.object(result))
    }

    /// 文档的内容。PDF 的文字还没读好就先记下「当前文档」、让出队伍，再等。
    private static func currentModel(_ document: ReadOnlyDocument, _ call: AIToolCall) async throws -> DocumentModel {
        guard let pdf = document as? SkyPDFDocument, pdf.text == nil else { return try openModel(document) }
        makeCurrent(pdf)
        pdf.startReadingText()
        call.leaveQueue()
        return try await text(of: pdf, until: call.textDeadline)
    }

    private static func text(of pdf: SkyPDFDocument, until deadline: ContinuousClock.Instant) async throws -> DocumentModel {
        do { return try await pdf.readText(until: deadline) }
        catch is PDFTextStillReading { throw AIToolError("SkyFolio is still reading the text of \(label(pdf)). Try again in a minute.") }
        catch is PDFTextClosed { throw AIToolError("\(label(pdf)) was closed before SkyFolio finished reading it. Ask the user before opening it again.") }
        catch { throw AIToolError("SkyFolio could not read the text of \(label(pdf)): \(error.localizedDescription)") }
    }

    /// 现在就有的内容。PDF 以外的文档打开时就有；PDF 要等文字读好。
    private static func openModel(_ document: ReadOnlyDocument) throws -> DocumentModel {
        if let pdf = document as? SkyPDFDocument {
            guard let text = pdf.text else { throw AIToolError("SkyFolio is still reading the text of \(label(document)). Try again in a minute.") }
            return text
        }
        if let markdown = document as? MarkdownDocument {
            do { return try markdown.currentContent().model }
            catch { throw AIToolError("The current Markdown cannot be parsed. Open Source in SkyFolio.") }
        }
        if let content = (document as? OfficeDocument)?.content {
            do { return try content.model() } catch { throw AIToolError("SkyFolio could not read the current text of \(label(document)).") }
        }
        guard let model = document.snapshot?.model else { throw AIToolError("This document is still opening.") }
        return model
    }

    static func addReloadNotice(_ document: ReadOnlyDocument, to result: inout [String: JSONValue]) {
        if let date = document.reloadedAt, date != document.reportedReload {
            document.reportedReload = date
            result["notice"] = "This file was reloaded; block ids may have changed. Call describe_document again."
        }
    }

    private static func mark(_ ids: Set<String>, in document: ReadOnlyDocument) {
        guard !ids.isEmpty, document.markdownPreview != nil || document is OfficeDocument else { return }
        document.readBlocks.formUnion(ids)
    }
}
