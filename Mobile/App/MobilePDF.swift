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
    var problem: String?

    /// 内存里的原文件。导出、草稿都以这一份为准，导出途中原文件被换掉也不会混进别的内容。
    private(set) var source: Data
    private var revision = 0
    private var savedRevision = 0
    private var reloadGeneration = 0
    /// 标注是照哪一版原文件摆的。只在原文件变过、用户还没确认时记着：又换回那一版，就不用再提示了。
    /// 打开时草稿就对不上的，手上没有那一版，是 nil。
    @ObservationIgnored private var placedOn: SHA256Digest?
    /// 正在打字时原文件变了，等打完再换，不打断输入。
    @ObservationIgnored private var changedWhileTyping = false
    @ObservationIgnored private var writing: Task<Void, Never>?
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
        session = PDFEditSession(document: loaded.document, markups: loaded.draft?.markups ?? [], undoManager: Self.makeUndoManager())
        presenter = DocumentFilePresenter(url: access.url)
        observe(session)
        presenter.onChange = { [weak self] in await self?.diskChanged() }
        presenter.resume()
    }

    deinit { presenter.pause() }

    /// 每一步撤销都留着当时的全部标注，删掉的图片也在里面。和 Mac 一样最多 100 步，不然一直占着内存。
    private static func makeUndoManager() -> UndoManager {
        let undo = UndoManager()
        undo.levelsOfUndo = 100
        return undo
    }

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
                // 原文件变了、用户还没核对位置：草稿照旧记着原来那一版（传 nil），再打开还会提示。
                let markups = session.draftMarkups, confirmed = sourceChanged ? nil : source, url = access.url
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try Self.drafts.save(markups, for: url, source: confirmed)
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
        session.confirmPositions()
        sourceChanged = false
        placedOn = nil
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
        let access = access, current = source, placed = placedOn, unknown = sourceChanged && placedOn == nil
        do {
            let (next, before, isBack) = try await Task.detached(priority: .userInitiated) { () -> (Loaded?, SHA256Digest?, Bool) in
                let bytes = try Self.read(access)
                guard bytes != current else { return (nil, nil, false) }
                let before = unknown ? nil : placed ?? SHA256.hash(data: current)
                return (Loaded(bytes: bytes, document: try PDFEditSession.prepare(bytes)), before, before == SHA256.hash(data: bytes))
            }.value
            guard generation == reloadGeneration else { return }
            changedWhileTyping = next != nil && session.isEditingText
            guard let next, !changedWhileTyping else { return }
            // 撤销记录是照旧版 PDF 记的，换了原文件就从头记。标注带着原来的页码和位置过去，用户核对以前不丢。
            let replacement = PDFEditSession(document: next.document, markups: session.draftMarkups, undoManager: Self.makeUndoManager())
            replacement.page = min(session.page, replacement.pageSizes.count - 1)
            session.didChange = nil
            session.editingChanged = nil
            observe(replacement)
            source = next.bytes
            session = replacement
            sourceChanged = !isBack && !replacement.markups.isEmpty
            placedOn = sourceChanged ? before : nil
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

    /// 结果交给发起导出的那个窗口，不放在这里：同一份 PDF 可以开在两个窗口，各导各的。
    func export(_ request: PDFExportRequest, pages: [Int]?) async throws -> ExportedPDF {
        let name = exportName
        return try await Task.detached(priority: .userInitiated) {
            try ExportedPDF(request.export(pages: pages), name: name)
        }.value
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
