import Foundation
import Observation
import SkySheetFiles

/// 打开着的一份文档怎么存：每次改动交到后台写回，打字攒一小会儿再交（一个字存一版，历史里就全是半个词）。
/// 三端共用；弹框、关窗由各端的宿主管。
@MainActor
@Observable
public final class DocumentSaver<Content: AutosaveContent> {
    public private(set) var isSaving = false
    public private(set) var problem: String?
    /// 文件被别的程序改过，等用户决定。
    public private(set) var conflict: AutosaveConflict?
    public var hasPendingEdits: Bool { latest != nil || typed != nil }
    /// 存好了、存不了、又有新的没存。
    @ObservationIgnored public var onChange: (() -> Void)?

    private var latest: UUID?
    private var typed: (title: String, content: Content, since: ContinuousClock.Instant)?
    @ObservationIgnored private var writer: DocumentAutosave<Content>
    @ObservationIgnored private weak var presenter: (any NSFilePresenter)?
    @ObservationIgnored private var timer: Task<Void, Never>?

    public init(url: URL, content: Content, bytes: Data, presenter: (any NSFilePresenter)?) {
        self.presenter = presenter
        writer = DocumentAutosave(url: url, source: content, bytes: bytes, history: WorkbookHistory(file: url), presenter: presenter)
    }

    public var url: URL { writer.url }
    public var history: WorkbookHistory { writer.history }
    /// 磁盘上应该是的样子。
    public var savedBytes: Data { writer.lastSavedBytes }

    public func submit(_ content: Content, title: String, isTyping: Bool = false, aiRound: UUID? = nil) {
        timer?.cancel()
        guard isTyping else {
            typed = nil   // 新的这份里已经有刚打的字
            return send(content, title: title, aiRound: aiRound)
        }
        let now = ContinuousClock.now
        let since = typed?.since ?? now
        typed = (title, content, since)
        // 停下来一秒半就存；一直不停地打，最多攒十秒。
        let left: Duration = Duration.seconds(10) - (now - since)
        let wait: Duration = max(Duration.zero, min(Duration.milliseconds(1_500), left))
        timer = Task { [weak self] in
            try? await Task.sleep(for: wait)
            if !Task.isCancelled { self?.sendTyped() }
        }
        onChange?()
    }

    private func sendTyped() {
        timer?.cancel()
        guard let typed else { return }
        self.typed = nil
        send(typed.content, title: typed.title, aiRound: nil)
    }

    private func send(_ content: Content, title: String, aiRound: UUID?) {
        let change = DocumentAutosave<Content>.Change(title, source: content, aiRound: aiRound)
        latest = change.id
        isSaving = true
        writer.submit(change) { [weak self] in self?.accept($0) }
        onChange?()
    }

    private func accept(_ receipt: DocumentAutosave<Content>.Receipt) {
        guard receipt.id == latest else { return }
        isSaving = false
        conflict = receipt.error as? AutosaveConflict
        problem = receipt.error?.localizedDescription
        if receipt.error == nil { latest = nil }
        onChange?()
    }

    /// 关窗、另存之前：等后台写完。会卡住主线程到写完为止。
    public func flush() {
        sendTyped()
        if latest != nil, let receipt = writer.flush() { accept(receipt) }
    }

    public func finish() async -> Bool {
        sendTyped()
        let writer = writer
        if latest != nil, let receipt = await Task.detached(operation: { writer.flush() }).value { accept(receipt) }
        return !hasPendingEdits
    }

    /// 用户看过冲突，要求盖掉别人改的那版（先备份）。
    public func overwrite() async {
        guard let conflict, conflict.mayOverwrite else { return }
        let writer = writer
        if let receipt = await Task.detached(operation: { writer.flush(overwriting: conflict) }).value { accept(receipt) }
    }

    /// 文件被挪走、改名了，接着往新地方存。
    public func move(to url: URL) {
        flush()
        let saved = writer.lastSaved, bytes = writer.lastSavedBytes
        writer = DocumentAutosave(url: url, source: saved, bytes: bytes, history: WorkbookHistory(file: url), presenter: presenter)
    }

    /// 换成磁盘上新的那份（外面改过、重新载入），没存的不要了。
    public func rebase(_ content: Content, bytes: Data) {
        timer?.cancel()
        typed = nil
        latest = nil
        isSaving = false
        conflict = nil
        problem = nil
        writer = DocumentAutosave(url: writer.url, source: content, bytes: bytes, history: writer.history, presenter: presenter)
        onChange?()
    }
}
