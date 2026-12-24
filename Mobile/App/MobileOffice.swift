import Foundation
import Observation
import SkyDocs
import SkyOfficeEditor
import SkyRichText
import SkySheetFiles
import UIKit

/// 打开着的 Word 或 PPT：编辑在三端共用的 OfficeEditor 里，这里管文件：自动保存、别的设备改了、恢复副本、切到后台。
/// 规矩和 MobileMarkdown 一样。
@MainActor @Observable
final class MobileOffice<File: OfficeFile> {
    let access: DocumentFileAccess
    let editor: OfficeEditor<File>
    let saver: DocumentSaver<File>
    /// 刚新建的空文档，直接能写。
    let startsEditing: Bool
    private(set) var problem: String?
    private(set) var recovery: RecoveryStore.Entry?
    /// 存过几次：系统预览要重新读文件。
    private(set) var savedCount = 0
    var copyURL: URL?

    private var recoveryID = UUID()
    private var reloadGeneration = 0
    private let presenter: DocumentFilePresenter
    private let recoveries = RecoveryStore()
    @ObservationIgnored private var hasExternalNotification = false
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    var session: EditSession<File> { editor.session }
    var saveProblem: String? { problem ?? saver.problem }

    private init(access: DocumentFileAccess, file: File, bytes: Data) {
        self.access = access
        presenter = DocumentFilePresenter(url: access.url)
        editor = OfficeEditor(file, openLink: { Self.open($0) })
        saver = DocumentSaver(url: access.url, content: file, bytes: bytes, presenter: presenter)
        startsEditing = file.lockMessage == nil && file.isBlank
        let path = Self.recoveryPath(access.url)
        recovery = recoveries.entries().first { $0.package.map(File.kind.extensions.contains) == true && ($0.originalPath == path || $0.originalPath == access.url.standardizedFileURL.path) }
        editor.session.onChange = { [weak self] title, isTyping in
            guard let self else { return }
            saver.submit(session.file, title: title, isTyping: isTyping)
        }
        saver.onChange = { [weak self] in self?.saveChanged() }
        presenter.onChange = { [weak self] in await self?.diskChanged() }
        presenter.resume()
    }

    deinit { presenter.pause() }

    private static func open(_ link: String) {
        guard let url = URL(string: link), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
        UIApplication.shared.open(url)
    }

    static func open(_ access: DocumentFileAccess) async throws -> MobileOffice {
        let (file, bytes) = try await read(access)
        return MobileOffice(access: access, file: file, bytes: bytes)
    }

    private static func read(_ access: DocumentFileAccess) async throws -> (File, Data) {
        try await Task.detached(priority: .userInitiated) {
            let bytes = try access.read { try DocumentBytes.read($0, limit: File.byteLimit) }
            return (try File.opened(bytes).file, bytes)
        }.value
    }

    // MARK: - 保存

    private func saveChanged() {
        if saver.hasPendingEdits {
            if saver.problem != nil { recoverIfNeeded() }
            return
        }
        savedCount += 1
        recoveries.remove(recoveryID)
        if hasExternalNotification { Task { await diskChanged() } }
    }

    /// 关掉、切到别的文件之前：最后敲的几个字也要存好。
    func finish() async -> Bool {
        guard await takeInput() else { return false }
        return await saver.finish()
    }

    /// 等网页把敲过的字都交过来。没等到就还不能关：恢复副本里也没有那几个字。
    func takeInput() async -> Bool { await editor.page.flush() }

    func saveInBackground() {
        guard saver.hasPendingEdits, backgroundTask == .invalid else { return }
        recoverIfNeeded()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Document autosave") { [weak self] in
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

    func saveLocalCopy() async throws { copyURL = try await Self.saveCopy(session.file, name: access.url.lastPathComponent) }

    private static func saveCopy(_ file: File, name: String) async throws -> URL {
        let stem = (name as NSString).deletingPathExtension, pathExtension = (name as NSString).pathExtension
        return try await Task.detached {
            for number in 1...10_000 {
                let title = number == 1 ? String(localized: "\(stem) (Copy)") : String(localized: "\(stem) (Copy \(number))")
                let url = URL.documentsDirectory.appendingPathComponent(title + "." + pathExtension)
                guard !FileManager.default.fileExists(atPath: url.path) else { continue }
                do {
                    try DocumentAutosave.saveNew(file, to: url, history: WorkbookHistory(file: url))
                    return url
                } catch is AutosaveConflict { continue }
            }
            throw CocoaError(.fileWriteFileExists)
        }.value
    }

    // MARK: - 版本历史

    func versions() -> [WorkbookHistory.Version] { (try? saver.history.versions()) ?? [] }

    func restore(_ version: WorkbookHistory.Version) {
        do { try session.replace(with: File(saver.history.loadPackage(version)), title: String(localized: "Restore \(version.title)"), keepsUndo: true) }
        catch { problem = error.localizedDescription }
    }

    // MARK: - 恢复副本

    private static func recoveryPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path + "/"
        return path.hasPrefix(home) ? "~/" + String(path.dropFirst(home.count)) : path
    }

    func writeRecovery() throws {
        guard saver.hasPendingEdits else { return }
        let kind = access.url.pathExtension.lowercased()
        let entry = RecoveryStore.Entry(id: recoveryID, originalPath: Self.recoveryPath(access.url), displayName: access.url.lastPathComponent,
                                        savedAt: Date(), package: File.kind.extensions.contains(kind) ? kind : File.kind.extensions[0])
        try recoveries.save(session.file.encoded(), entry: entry)
    }

    func recoverIfNeeded() {
        do { try writeRecovery() } catch { problem = error.localizedDescription }
    }

    static func restoreRecovery(_ entry: RecoveryStore.Entry) async throws -> URL {
        let store = RecoveryStore()
        let file = try File(Data(contentsOf: store.dataURL(entry)))
        // 只恢复成新文件，道理同 MobileMarkdown.restoreRecovery。
        let url = try await saveCopy(file, name: entry.displayName)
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

    // MARK: - 外面的改动

    func pauseMonitoring() { presenter.pause() }

    func resumeMonitoring() async {
        presenter.resume()
        await diskChanged()
    }

    func diskChanged() async {
        guard !saver.hasPendingEdits, !session.isComposing else { hasExternalNotification = true; return }
        await reload(discarding: false)
    }

    func reload(discarding: Bool) async {
        reloadGeneration += 1
        let generation = reloadGeneration, revision = session.revision
        let saved = saver.savedBytes
        do {
            let (file, bytes) = try await Self.read(access)
            guard reloadGeneration == generation else { return }
            guard session.revision == revision, discarding || (!saver.hasPendingEdits && !session.isComposing) else {
                hasExternalNotification = true
                return
            }
            hasExternalNotification = false
            guard saved != bytes || discarding else { return }
            if saved != bytes { try BackupStore().backUp(saved, of: access.url) }
            saver.rebase(file, bytes: bytes)
            session.replace(with: file, title: "", keepsUndo: false)
            problem = nil
            savedCount += 1
            recoveries.remove(recoveryID)
        } catch { if reloadGeneration == generation { problem = error.localizedDescription } }
    }
}
