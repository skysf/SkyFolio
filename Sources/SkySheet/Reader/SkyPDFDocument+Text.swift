import AppKit
import SkyDocs
import SkyPDF

// 给 AI 的文字：几百页的 PDF 要读好几秒，所以打开时不读，AI 第一次用到才在后台开始，读完留着。

extension SkyPDFDocument {
    /// 已经读好的文字。没读完是 nil，get_status 用它，不等。
    var text: DocumentModel? { if case .ready(let model) = textState { model } else { nil } }

    func startReadingText() {
        guard case .idle = textState, let bytes = snapshot?.bytes else { return }
        let task = Task.detached(priority: .userInitiated) { try PDFTextReader.read(bytes) }
        textState = .reading(task)
        Task { @MainActor [weak self] in
            let result = await task.result
            // 读的这段时间里文件又换了：这份是旧文字，不要。
            guard let self, case .reading(let current) = textState, current == task else { return }
            switch result {
            case .success(let model): textState = .ready(model)
            case .failure(let error): textState = .failed(error)
            }
        }
    }

    /// 文件换了、关了：没读完的不用再读。
    func stopReadingText() {
        if case .reading(let task) = textState { task.cancel() }
        textState = .idle
    }

    /// MCP 要用文字时等它读完。等太久先回一句，MCP 小程序那边两分钟就断了；读的活接着做，再问就有。
    func readText(waiting limit: Duration = .seconds(80)) async throws -> DocumentModel {
        if case .failed = textState { textState = .idle }
        let deadline = ContinuousClock.now + limit
        while true {
            switch textState {
            case .ready(let model): return model
            case .failed(let error): throw error
            case .idle: startReadingText()
            case .reading: break
            }
            guard ContinuousClock.now < deadline else { throw PDFTextStillReading() }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    /// 块编号在第几页（从 0 开始）。每页是一个二级标题，标题里写着页码。
    static func page(of block: String, in model: DocumentModel) -> Int? {
        // 批注的编号不在正文里，看它挂在哪一块上。
        let anchor = model.annotations.first { $0.id == block.lowercased() }?.anchors.first
        guard let index = model.index(of: anchor ?? block) else { return nil }
        return model.blocks[...index].last { $0.level != nil }.flatMap(pageNumber)
    }

    /// 某一页的标题块编号。
    static func heading(ofPage page: Int, in model: DocumentModel) -> String? {
        model.blocks.first { $0.level != nil && pageNumber($0) == page }?.id
    }

    private static func pageNumber(_ heading: DocumentBlock) -> Int? {
        Int(heading.text.drop { !$0.isNumber }.prefix { $0.isNumber }).map { $0 - 1 }
    }
}

struct PDFTextStillReading: Error {}

enum PDFTextState {
    case idle
    case reading(Task<DocumentModel, any Error>)
    case ready(DocumentModel)
    case failed(any Error)
}
