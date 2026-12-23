import Foundation
import SkyPDF
import Synchronization

/// 把标注草稿存到本机：在后台一份一份地写，连着改很多次时只写最新的那份。
/// 图片原样存在草稿里，一份可能有几 MB，放在主线程上写会让拖动卡住。
/// 改名、换成新的原文件也排在同一条队里，先后顺序不会乱。
final class PDFDraftWriter: Sendable {
    private struct State {
        var file: URL
        /// nil：原文件变了、用户还没确认位置，草稿里仍记旧的那份，下次打开还会提示。
        var source: Data?
        var pending: [PDFMarkup]?
        var change = 0
        var failure: (any Error)?
    }

    private let store: PDFDraftStore
    private let queue = DispatchQueue(label: "ai.skylu.skyfolio.pdf-draft", qos: .userInitiated)
    private let state: Mutex<State>

    init(store: PDFDraftStore, file: URL, source: Data?) {
        self.store = store
        state = Mutex(State(file: file, source: source))
    }

    func submit(_ markups: [PDFMarkup], completion: @escaping @MainActor @Sendable ((any Error)?) -> Void) {
        state.withLock {
            $0.pending = markups
            $0.change += 1
        }
        queue.async { [self] in
            let failure = write()
            Task { @MainActor in completion(failure) }
        }
    }

    /// 关标签、退出之前等最后一份写完。上次没写成的再试一次。
    func flush() -> (any Error)? { queue.sync { write() } }

    /// 原 PDF 改了名或挪了地方：草稿跟着走，之后的改动写到新名字下。
    func relocate(to file: URL, markups: [PDFMarkup], completion: @escaping @MainActor @Sendable ((any Error)?) -> Void) {
        queue.async { [self] in
            _ = write()
            let old = state.withLock { state in
                defer { state.file = file }
                return state.file
            }
            // 挪不动就按新名字重新写一份，不能让标注留在旧名字下面找不到。
            if (try? store.move(from: old, to: file)) == nil, !markups.isEmpty {
                state.withLock { if $0.pending == nil { $0.pending = markups } }
            }
            let failure = write()
            Task { @MainActor in completion(failure) }
        }
    }

    /// 之后存草稿时记哪份原文件。排在已经交来的改动后面，那些仍按原来的记。
    func replaceSource(_ source: Data?) {
        queue.async { [self] in state.withLock { $0.source = source } }
    }

    private func write() -> (any Error)? {
        let (file, source, pending, change, failure) = state.withLock { ($0.file, $0.source, $0.pending, $0.change, $0.failure) }
        guard let pending else { return failure }
        let result = Result { try store.save(pending, for: file, source: source ?? Data()) }
        return state.withLock { state in
            switch result {
            case .success:
                state.failure = nil
                // 写的时候又有新改动，留着给队里的下一个。
                if state.change == change { state.pending = nil }
            case .failure(let error): state.failure = error
            }
            return state.failure
        }
    }
}
