import Foundation
import Observation
import SkyDocs
import SkyMarkdown
import SkySheetFiles
import SkyText
import UIKit

@MainActor @Observable
final class MobileMarkdown {
    let access: DocumentFileAccess
    private(set) var source: OriginalText
    private(set) var preview: MarkdownDocumentContent?
    private(set) var previewRevision = 0
    private(set) var saving = false
    var problem: String?
    private(set) var conflict: TextAutosave.Conflict?
    private(set) var recovery: RecoveryStore.Entry?
    var canUndo: Bool { !undoSteps.isEmpty }
    var canRedo: Bool { !redoSteps.isEmpty }
    var hasPendingEdits: Bool { latest != nil }
    var copyURL: URL?

    private var writer: TextAutosave
    private var latest: UUID?
    private var revision = 0
    private var reloadGeneration = 0
    private var recoveryID = UUID()
    private var undoSteps: [OriginalText] = []
    private var redoSteps: [OriginalText] = []
    private let presenter: DocumentFilePresenter
    private let recoveries = RecoveryStore()
    @ObservationIgnored private var parseTask: Task<Void, Never>?
    private(set) var inputInProgress = false
    @ObservationIgnored private var hasExternalNotification = false
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private init(access: DocumentFileAccess, source: OriginalText, preview: MarkdownDocumentContent?) {
        self.access = access
        self.source = source
        self.preview = preview
        presenter = DocumentFilePresenter(url: access.url)
        writer = TextAutosave(url: access.url, source: source, history: WorkbookHistory(file: access.url), presenter: presenter)
        let path = Self.recoveryPath(access.url)
        recovery = recoveries.entries().first {
            $0.textFormat != nil && ($0.originalPath == path || $0.originalPath == access.url.standardizedFileURL.path)
        }
        presenter.onChange = { [weak self] in await self?.diskChanged() }
        presenter.resume()
    }

    deinit { presenter.pause() }

    private static func recoveryPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path + "/"
        return path.hasPrefix(home) ? "~/" + String(path.dropFirst(home.count)) : path
    }

    static func open(_ access: DocumentFileAccess) async throws -> MobileMarkdown {
        let (source, preview) = try await read(access)
        return MobileMarkdown(access: access, source: source, preview: preview)
    }

    private static func read(_ access: DocumentFileAccess) async throws -> (OriginalText, MarkdownDocumentContent?) {
        try await Task.detached(priority: .userInitiated) {
            let bytes = try access.read { try DocumentBytes.read($0, limit: MarkdownReader.byteLimit) }
            let known = try? WorkbookHistory(file: access.url).latestText(matching: bytes)
            let text = try known ?? OriginalText(bytes)
            return (text, try? MarkdownReader.read(text))
        }.value
    }

    func edit(_ text: String, preferred: (NSRange, String)?) {
        guard let diff = OriginalText.editorDifference(from: source.text, to: text) else { return }
        do {
            var next = source
            if let (range, replacement) = preferred { try? next.replace(range, with: replacement) }
            if !next.text.utf8.elementsEqual(text.utf8) {
                next = source
                try next.replace(diff.old, with: (text as NSString).substring(with: diff.new))
            }
            guard next.bytes.count <= MarkdownReader.byteLimit else { throw DocumentReadError.tooLarge }
            register(next, title: String(localized: "Edit Markdown"))
        } catch { problem = error.localizedDescription }
    }

    func inputChanged(marked: Bool) {
        inputInProgress = marked
        if !marked, hasExternalNotification { Task { await diskChanged() } }
    }

    private func register(_ next: OriginalText, title: String) {
        guard next.bytes != source.bytes || next.format != source.format else { return }
        undoSteps.append(source)
        if undoSteps.count > 100 { undoSteps.removeFirst() }
        redoSteps = []
        apply(next, title: title)
    }

    func undo() {
        guard !inputInProgress, let last = undoSteps.popLast() else { return }
        redoSteps.append(source)
        apply(last, title: String(localized: "Undo Edit"))
    }

    func redo() {
        guard !inputInProgress, let last = redoSteps.popLast() else { return }
        undoSteps.append(source)
        apply(last, title: String(localized: "Redo Edit"))
    }

    private func apply(_ next: OriginalText, title: String) {
        source = next
        revision += 1
        let change = TextAutosave.Change(title, source: next)
        latest = change.id
        saving = true
        writer.submit(change) { [weak self] receipt in self?.accept(receipt) }
        schedulePreview()
    }

    private func schedulePreview() {
        parseTask?.cancel()
        let text = source
        let version = revision
        parseTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let parsed = await Task.detached(priority: .utility) { try? MarkdownReader.read(text) }.value
            guard let self, revision == version, !Task.isCancelled else { return }
            preview = parsed
            previewRevision += 1
        }
    }

    private func accept(_ receipt: TextAutosave.Receipt) {
        guard receipt.id == latest else { return }
        saving = false
        conflict = receipt.error as? TextAutosave.Conflict
        problem = receipt.error?.localizedDescription
        if receipt.error == nil {
            latest = nil
            recoveries.remove(recoveryID)
            if hasExternalNotification { Task { await diskChanged() } }
        } else {
            recoverIfNeeded()
        }
    }

    func finish() async -> Bool {
        guard !inputInProgress else { return false }
        let writer = writer
        if let receipt = await Task.detached(operation: { writer.flush() }).value { accept(receipt) }
        return !hasPendingEdits
    }

    func saveInBackground() {
        guard hasPendingEdits, backgroundTask == .invalid else { return }
        recoverIfNeeded()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Markdown autosave") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
        Task {
            _ = await finish()
            endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func overwrite() async {
        guard let conflict, conflict.mayOverwrite else { return }
        let writer = writer
        if let receipt = await Task.detached(operation: { writer.flush(overwriting: conflict) }).value { accept(receipt) }
    }

    func pauseMonitoring() { presenter.pause() }

    func resumeMonitoring() async {
        presenter.resume()
        await diskChanged()
    }

    func saveLocalCopy() async throws {
        copyURL = try await Self.saveCopy(source, name: access.url.lastPathComponent)
    }

    private static func saveCopy(_ source: OriginalText, name: String) async throws -> URL {
        let stem = (name as NSString).deletingPathExtension
        return try await Task.detached {
            for number in 1...10_000 {
                let name = number == 1 ? String(localized: "\(stem) (Copy).md") : String(localized: "\(stem) (Copy \(number)).md")
                let url = URL.documentsDirectory.appendingPathComponent(name)
                guard !FileManager.default.fileExists(atPath: url.path) else { continue }
                do {
                    try TextAutosave.saveNew(source, to: url, history: WorkbookHistory(file: url))
                    return url
                } catch is TextAutosave.Conflict { continue }
            }
            throw CocoaError(.fileWriteFileExists)
        }.value
    }

    func versions() -> [WorkbookHistory.Version] { (try? writer.history.versions()) ?? [] }

    func restore(_ version: WorkbookHistory.Version) {
        guard !inputInProgress else { return }
        do { try register(writer.history.loadText(version), title: String(localized: "Restore \(version.title)")) }
        catch { problem = error.localizedDescription }
    }

    func writeRecovery() throws {
        guard !inputInProgress else {
            throw CocoaError(.userCancelled)
        }
        guard hasPendingEdits else { return }
        let entry = RecoveryStore.Entry(id: recoveryID, originalPath: Self.recoveryPath(access.url),
                                        displayName: access.url.lastPathComponent, savedAt: Date(), textFormat: source.format)
        // 恢复副本写好以后才能承诺安全关闭。
        try recoveries.save(source.bytes, entry: entry)
    }

    func recoverIfNeeded() {
        do { try writeRecovery() }
        catch {
            if !inputInProgress { problem = error.localizedDescription }
        }
    }

    static func restoreRecovery(_ entry: RecoveryStore.Entry) async throws -> URL {
        let store = RecoveryStore()
        guard let format = entry.textFormat else { throw DocumentReadError.unreadableText }
        let restored = try OriginalText(Data(contentsOf: store.dataURL(entry)), format: format)
        // 上一次的云端版本可能在别的设备又改过。只恢复到新文件，不把它作为当前原件的自动保存基准。
        let url = try await saveCopy(restored, name: entry.displayName)
        store.remove(entry.id)
        return url
    }

    func openRecoveryCopy() async throws -> URL? {
        guard let recovery else { return nil }
        let url = try await Self.restoreRecovery(recovery)
        self.recovery = nil
        return url
    }

    func discardRecovery() {
        if let recovery { recoveries.remove(recovery.id) }
        recovery = nil
    }

    func deferRecovery() { recovery = nil }

    func diskChanged() async {
        guard !hasPendingEdits && !inputInProgress else { hasExternalNotification = true; return }
        await reload(discarding: false)
    }

    func reload(discarding: Bool) async {
        guard !inputInProgress else { return }
        reloadGeneration += 1
        let generation = reloadGeneration
        let version = revision
        let original = writer.lastSaved
        do {
            let (next, rendered) = try await Self.read(access)
            guard reloadGeneration == generation else { return }
            guard version == revision, discarding || (!hasPendingEdits && !inputInProgress) else {
                hasExternalNotification = true
                return
            }
            hasExternalNotification = false
            if original.bytes != next.bytes {
                try BackupStore().backUp(original.bytes, of: access.url)
            } else if !discarding { return }
            parseTask?.cancel()
            source = next
            preview = rendered
            revision += 1
            previewRevision += 1
            writer = TextAutosave(url: access.url, source: next, history: writer.history, presenter: presenter)
            latest = nil
            saving = false
            conflict = nil
            problem = nil
            undoSteps = []
            redoSteps = []
            recoveries.remove(recoveryID)
        } catch { if reloadGeneration == generation { problem = error.localizedDescription } }
    }
}

/// Markdown 和 PDF 共用：别的程序改了打开着的文件就通知一声。
final class DocumentFilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    var onChange: (@Sendable () async -> Void)?
    private let lock = NSLock()
    private var observing = false

    func resume() {
        lock.withLock {
            guard !observing else { return }
            NSFileCoordinator.addFilePresenter(self)
            observing = true
        }
    }

    func pause() {
        lock.withLock {
            guard observing else { return }
            NSFileCoordinator.removeFilePresenter(self)
            observing = false
        }
    }

    init(url: URL) {
        presentedItemURL = url
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
    }

    func presentedItemDidChange() {
        let callback = onChange
        Task { await callback?() }
    }
}
