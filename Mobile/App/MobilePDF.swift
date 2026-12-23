import CryptoKit
import Foundation
import Observation
import PDFKit
import SkyDocs
import SkyPDF
import SkyPDFEditor
import SkySheetFiles
import UIKit

/// 一份打开的 PDF。原文件只读；标注每次改动都存进本机草稿，导出另存成新文件。
@MainActor @Observable
final class MobilePDF {
    let access: DocumentFileAccess
    private(set) var session: PDFEditSession
    /// 草稿没存上的原因。标注还在内存里，可以重试。
    private(set) var draftProblem: String?
    /// 标注是照旧版 PDF 摆的，提示用户核对位置。
    private(set) var sourceChanged: Bool
    private(set) var saving = false
    private(set) var exported: ExportedPDF?
    var problem: String?

    /// 内存里的原文件。导出、草稿都以这一份为准，导出途中原文件被换掉也不会混进别的内容。
    private var source: Data
    private var revision = 0
    private var savedRevision = 0
    private var reloadGeneration = 0
    /// 正在打字时原文件变了，等打完再换，不打断输入。
    @ObservationIgnored private var changedWhileTyping = false
    @ObservationIgnored private var writing: Task<Void, Never>?
    /// 保存面板开着时，刚导出那份的摘要。只有这段时间里原文件变成它，才是面板盖掉的；
    /// 用户后来自己在别处拿导出的文件替换原文件，那是他要的，当成普通的外部修改。
    @ObservationIgnored private var savingDigest: SHA256.Digest?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let presenter: DocumentFilePresenter

    var hasUnsavedMarkups: Bool { savedRevision != revision }

    nonisolated private static let drafts = PDFDraftStore(
        root: SafetyFolders.applicationSupport.appendingPathComponent("PDF Drafts", isDirectory: true))

    /// iPad 可以把同一份 PDF 开在两个窗口。草稿只有一份，各改各的会互相盖掉，所以两个窗口共用一个实例。
    private struct Live { weak var pdf: MobilePDF? }
    private static var live: [String: Live] = [:]

    private init(access: DocumentFileAccess, loaded: Loaded) {
        self.access = access
        source = loaded.bytes
        sourceChanged = loaded.draft?.sourceChanged ?? false
        problem = loaded.problem
        session = PDFEditSession(document: loaded.document, markups: loaded.draft?.markups ?? [], undoManager: UndoManager())
        presenter = DocumentFilePresenter(url: access.url)
        observe(session)
        presenter.onChange = { [weak self] in await self?.diskChanged() }
        presenter.resume()
    }

    deinit { presenter.pause() }

    // MARK: - 打开

    /// 后台解析好的 PDFDocument 只交给主线程一次，交出去以后后台不再碰它。
    private struct Loaded: @unchecked Sendable {
        let bytes: Data
        let document: PDFDocument
        var draft: PDFDraftStore.Draft?
        var problem: String?
    }

    nonisolated private static func read(_ access: DocumentFileAccess) throws -> Data {
        try access.read { try DocumentBytes.read($0, limit: PDFSource.byteLimit) }
    }

    /// previousURL 是这份文件改名或挪走以前的位置，草稿跟着搬过来。
    static func open(_ access: DocumentFileAccess, previousURL: URL? = nil) async throws -> MobilePDF {
        let key = WorkspaceStore.canonicalPath(of: access.url)
        if let open = live[key]?.pdf {
            await open.diskChanged()
            return open
        }
        let loaded = try await Task.detached(priority: .userInitiated) {
            let bytes = try read(access)
            var loaded = Loaded(bytes: bytes, document: try PDFEditSession.prepare(bytes))
            do {
                if let previousURL { try drafts.move(from: previousURL, to: access.url) }
            } catch {
                loaded.problem = String(localized: "SkyFolio couldn’t bring over the markups saved under this file’s old name. \(error.localizedDescription)")
            }
            do { loaded.draft = try drafts.load(for: access.url, source: bytes) }
            catch {
                // 下次存草稿时 PDFDraftStore 会把读不懂的那份挪到一边，不盖掉、也不删。
                loaded.problem = String(localized: "SkyFolio couldn’t read the markups you added to this PDF earlier, so they aren’t shown. New markups will be saved as usual.")
            }
            return loaded
        }.value
        // 读文件的时候另一个窗口可能已经打开了它。
        if let open = live[key]?.pdf { return open }
        let pdf = MobilePDF(access: access, loaded: loaded)
        live = live.filter { $0.value.pdf != nil }
        live[key] = Live(pdf: pdf)
        return pdf
    }

    private func observe(_ session: PDFEditSession) {
        session.didChange = { [weak self] _ in
            self?.revision += 1
            self?.save()
        }
        session.editingChanged = { [weak self] editing in
            guard let self, !editing, changedWhileTyping else { return }
            Task { await self.diskChanged() }
        }
    }

    // MARK: - 草稿

    /// 一次只写一份，写的时候又改了就接着写最新的，旧草稿不会后到、盖掉新的。
    private func save() {
        guard writing == nil else { return }
        saving = true
        writing = Task {
            defer { writing = nil; saving = false }
            while hasUnsavedMarkups {
                let version = revision
                let markups = session.markups, bytes = source, url = access.url
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try Self.drafts.save(markups, for: url, source: bytes)
                    }.value
                    savedRevision = version
                    draftProblem = nil
                } catch {
                    draftProblem = error.localizedDescription
                    if version == revision { break }
                }
            }
        }
    }

    /// 离开这份文档之前调用。返回 false 表示最后的标注没存上。
    func finish() async -> Bool {
        session.finishEditing()
        await writing?.value
        if hasUnsavedMarkups {
            save()
            await writing?.value
        }
        return !hasUnsavedMarkups
    }

    /// 用户核对过位置：草稿改记现在这版原文件，下次打开不再提示。
    func acceptChangedSource() {
        sourceChanged = false
        revision += 1
        save()
    }

    func saveInBackground() {
        session.finishEditing()
        guard hasUnsavedMarkups, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "PDF markup autosave") { [weak self] in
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

    // MARK: - 原文件变了

    func pauseMonitoring() { presenter.pause() }

    func resumeMonitoring() async {
        presenter.resume()
        await diskChanged()
    }

    func diskChanged() async {
        reloadGeneration += 1
        let generation = reloadGeneration
        let access = access, current = source, exported = savingDigest
        do {
            let (next, isExport) = try await Task.detached(priority: .userInitiated) { () -> (Loaded?, Bool) in
                let bytes = try Self.read(access)
                guard bytes != current else { return (nil, false) }
                if let exported, SHA256.hash(data: bytes) == exported { return (nil, true) }
                return (Loaded(bytes: bytes, document: try PDFEditSession.prepare(bytes)), false)
            }.value
            guard generation == reloadGeneration else { return }
            // 等面板交回结果再放回去（saveFinished），现在写会和它抢。
            if isExport { return }
            changedWhileTyping = next != nil && session.isEditingText
            guard let next, !changedWhileTyping else { return }
            // 撤销记录是照旧版 PDF 记的，换了原文件就从头记。
            let replacement = PDFEditSession(document: next.document, markups: session.markups, undoManager: UndoManager())
            replacement.page = min(session.page, replacement.pageSizes.count - 1)
            session.didChange = nil
            session.editingChanged = nil
            observe(replacement)
            source = next.bytes
            session = replacement
            sourceChanged = !replacement.markups.isEmpty
        } catch {
            guard generation == reloadGeneration else { return }
            problem = String(localized: "SkyFolio can’t read the original PDF any more. Your markups are still here. \(error.localizedDescription)")
        }
    }

    // MARK: - 导出

    var exportName: String {
        let stem = access.url.deletingPathExtension().lastPathComponent
        return String(localized: "\(stem) (Annotated).pdf")
    }

    func exportLosses() async throws -> [PDFExportLoss] {
        session.finishEditing()
        let bytes = source, markups = session.markups
        return try await Task.detached(priority: .userInitiated) {
            try PDFExporter.losses(exporting: bytes, markups: markups)
        }.value
    }

    func export(pages: [Int]?) async throws {
        let bytes = source, markups = session.markups, name = exportName
        let (file, digest) = try await Task.detached(priority: .userInitiated) {
            let data = try PDFExporter.export(bytes, markups: markups, pages: pages)
            return (try ExportedPDF(data, name: name), SHA256.hash(data: data))
        }.value
        exported = file
        savingDigest = digest
    }

    /// 保存面板关掉以后调用，不管存没存。返回 false 表示存的位置正是原文件，已经放回原样，等于没导出。
    @discardableResult func saveFinished() async -> Bool {
        guard let digest = savingDigest else { return true }
        let access = access, current = source
        let replaced = await Task.detached(priority: .userInitiated) {
            guard let bytes = try? Self.read(access), bytes != current else { return false }
            return SHA256.hash(data: bytes) == digest
        }.value
        if replaced { await putBackOriginal() }
        savingDigest = nil
        await diskChanged()
        return !replaced
    }

    /// 系统的保存面板允许用户改成原文件的名字再点「替换」，事前拦不住。发现原文件成了刚导出的那份，就放回原样；
    /// 放不回去也不能让原文件就此没了，在 SkyFolio 自己的文件夹里另存一份。
    private func putBackOriginal() async {
        let url = access.url, bytes = source, presenter = presenter
        let result = await Task.detached(priority: .userInitiated) { () -> Result<String?, Error> in
            Result {
                do {
                    try Self.replace(url, with: bytes, presenter: presenter)
                    return nil
                } catch {
                    let stem = url.deletingPathExtension().lastPathComponent
                    for number in 1...10_000 {
                        let name = number == 1 ? String(localized: "\(stem) (Original).pdf") : String(localized: "\(stem) (Original \(number)).pdf")
                        do {
                            try NewFile.write(bytes, to: URL.documentsDirectory.appendingPathComponent(name))
                            return name
                        } catch is NewFile.AlreadyExists { continue }
                    }
                    throw error
                }
            }
        }.value
        switch result {
        case .success(nil): problem = PDFExportError.wouldReplaceSource.localizedDescription
        case .success(let copy?):
            problem = String(localized: "The export replaced the original PDF. SkyFolio saved the original as “\(copy)” in its own folder.")
        case .failure(let error):
            problem = String(localized: "The export replaced the original PDF and SkyFolio couldn’t put it back. \(error.localizedDescription)")
        }
    }

    nonisolated private static func replace(_ url: URL, with bytes: Data, presenter: any NSFilePresenter) throws {
        var coordination: NSError?
        var result: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator(filePresenter: presenter).coordinate(writingItemAt: url, options: .forReplacing, error: &coordination) { target in
            result = Result {
                // Files 可能只授权了这一份文稿，临时文件要放在系统给的同卷目录里才能原子替换。
                let fm = FileManager.default
                let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
                defer { try? fm.removeItem(at: staging) }
                let temp = staging.appendingPathComponent(target.lastPathComponent)
                try bytes.write(to: temp)
                _ = try fm.replaceItemAt(target, withItemAt: temp)
            }
        }
        if let coordination { throw coordination }
        try result.get()
    }
}

extension WorkspaceStore {
    /// 文件改名或挪走以后内容标识不变。旧位置已经没有文件，才算是搬过来的，返回旧位置。
    func previousURL(of url: URL) -> URL? {
        guard let identity = Self.lstatIdentity(atPath: url.path)?.id else { return nil }
        let path = url.standardizedFileURL.path
        return snapshot.recents.first {
            $0.identity == identity && $0.path != path && !FileManager.default.fileExists(atPath: $0.path)
        }?.url
    }
}

/// 导出好的副本，放在临时目录给保存面板和分享面板用；没人用了就删。
final class ExportedPDF: Sendable {
    let url: URL

    init(_ data: Data, name: String) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PDF Export \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent(name)
        try data.write(to: url, options: .withoutOverwriting)
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}
