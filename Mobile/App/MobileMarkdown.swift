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
    private var recoveryID = UUID()
    private var undoSteps: [OriginalText] = []
    private var redoSteps: [OriginalText] = []
    private let presenter: MarkdownFilePresenter
    private let recoveries = RecoveryStore()
    @ObservationIgnored private var parseTask: Task<Void, Never>?
    @ObservationIgnored private var inputInProgress = false
    @ObservationIgnored private var hasExternalNotification = false
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private init(access: DocumentFileAccess, source: OriginalText, preview: MarkdownDocumentContent?) {
        self.access = access
        self.source = source
        self.preview = preview
        presenter = MarkdownFilePresenter(url: access.url)
        writer = TextAutosave(url: access.url, source: source, history: WorkbookHistory(file: access.url), presenter: presenter)
        let path = access.url.standardizedFileURL.path
        recovery = recoveries.entries().first { $0.textFormat != nil && $0.originalPath == path }
        presenter.onChange = { [weak self] in await self?.diskChanged() }
        NSFileCoordinator.addFilePresenter(presenter)
    }

    deinit { NSFileCoordinator.removeFilePresenter(presenter) }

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
        guard let last = undoSteps.popLast() else { return }
        redoSteps.append(source)
        apply(last, title: String(localized: "Undo Edit"))
    }

    func redo() {
        guard let last = redoSteps.popLast() else { return }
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
            writeRecovery()
        }
    }

    func finish() async -> Bool {
        let writer = writer
        if let receipt = await Task.detached(operation: { writer.flush() }).value { accept(receipt) }
        return !hasPendingEdits
    }

    func saveInBackground() {
        guard hasPendingEdits, backgroundTask == .invalid else { return }
        writeRecovery()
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

    func saveLocalCopy() async throws {
        let source = source
        let stem = access.url.deletingPathExtension().lastPathComponent
        let target = try await Task.detached {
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
        copyURL = target
    }

    func versions() -> [WorkbookHistory.Version] { (try? writer.history.versions()) ?? [] }

    func restore(_ version: WorkbookHistory.Version) {
        do { try register(writer.history.loadText(version), title: String(localized: "Restore \(version.title)")) }
        catch { problem = error.localizedDescription }
    }

    func writeRecovery() {
        guard hasPendingEdits else { return }
        let entry = RecoveryStore.Entry(id: recoveryID, originalPath: access.url.standardizedFileURL.path,
                                        displayName: access.url.lastPathComponent, savedAt: Date(), textFormat: source.format)
        // 先保存副本，后台挂起或强退之后仍可恢复未进原文件的编辑。
        try? recoveries.save(source.bytes, entry: entry)
    }

    func restoreRecovery() {
        guard let entry = recovery, let format = entry.textFormat else { return }
        do {
            let restored = try OriginalText(Data(contentsOf: recoveries.dataURL(entry)), format: format)
            recoveryID = entry.id
            recovery = nil
            // 恢复先留在内存，用户决定是保存它、另存，还是重新载入磁盘版本。
            let change = TextAutosave.Change(String(localized: "Restore Unsaved Changes"), source: restored)
            undoSteps.append(source)
            source = restored
            revision += 1
            latest = change.id
            problem = String(localized: "Unsaved changes restored.")
            schedulePreview()
        } catch { problem = error.localizedDescription }
    }

    func saveRestored() {
        guard hasPendingEdits else { return }
        apply(source, title: String(localized: "Save Restored Changes"))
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
        let version = revision
        let original = writer.lastSaved
        do {
            let (next, rendered) = try await Self.read(access)
            guard version == revision, discarding || (!hasPendingEdits && !inputInProgress) else { return }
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
        } catch { problem = error.localizedDescription }
    }
}

private final class MarkdownFilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    var onChange: (@Sendable () async -> Void)?

    init(url: URL) {
        presentedItemURL = url
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
    }

    func presentedItemDidChange() {
        let callback = onChange
        Task { await callback?() }
    }
}
