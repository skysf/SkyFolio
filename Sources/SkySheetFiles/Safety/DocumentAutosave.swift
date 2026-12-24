import Foundation
import SkyDocs
import SkySlides
import SkyText
import SkyWord

/// 能自动保存的一份文档内容。Markdown 是带着编码的原文，Word 是改过的那份包。
public protocol AutosaveContent: Sendable {
    /// 写进文件的字节。在后台队列上调，慢一点没关系；自己先核对过（设计第十节第 3 条），不对就抛错，原文件不动。
    func encoded() throws -> Data
    /// 临时文件读回来的字节对不对。
    func verify(_ readBack: Data, encoded: Data) throws
    /// 外面的文件最大读多少：和打开时一样。
    static var byteLimit: Int { get }
    func record(in history: WorkbookHistory, id: UUID, title: String, aiRound: UUID?, encoded: Data, opened: Self?, fileName: String) throws
}

extension OriginalText: AutosaveContent {
    public static var byteLimit: Int { 8 * 1024 * 1024 }
    public func encoded() -> Data { bytes }
    public func verify(_ readBack: Data, encoded: Data) throws { try verify(readBack) }
    public func record(in history: WorkbookHistory, id: UUID, title: String, aiRound: UUID?, encoded: Data, opened: OriginalText?, fileName: String) throws {
        try history.recordText(id: id, title: title, aiRound: aiRound, source: self, opened: opened, fileName: fileName)
    }
}

/// Word、PPT 都是一个包：写之前自己核对过（`encoded`），历史里存整个包。
extension AutosaveContent where Self: EditableFile {
    public func verify(_ readBack: Data, encoded: Data) throws {
        guard readBack == encoded else { throw EditError.verificationFailed }
    }
    public func record(in history: WorkbookHistory, id: UUID, title: String, aiRound: UUID?, encoded: Data, opened: Self?, fileName: String) throws {
        try history.recordPackage(id: id, title: title, aiRound: aiRound, bytes: encoded, opened: opened?.encoded(), fileName: fileName)
    }
}
extension WordFile: AutosaveContent {}
extension SlideFile: AutosaveContent {}

public typealias TextAutosave = DocumentAutosave<OriginalText>

/// 文件被别的程序改过、或者链接指到了别处，没有写回。用户决定之后可以拿着它要求覆盖。
public struct AutosaveConflict: LocalizedError {
    fileprivate let currentBytes: Data?
    fileprivate var movedLink = false
    public var mayOverwrite: Bool { !movedLink }
    public var errorDescription: String? {
        movedLink
            ? String(localized: "This link now points to another file. Reopen it or save a separate copy.")
            : String(localized: "Another app changed this file. Your edits are in Version History.")
    }
}

/// 跟工作簿一样，一次已提交的编辑就是一个历史版本。磁盘冲突时继续记历史，等用户处理写回。
public final class DocumentAutosave<Content: AutosaveContent>: @unchecked Sendable {
    public typealias Conflict = AutosaveConflict

    public struct Change: Sendable {
        public let id = UUID()
        public let title: String
        public let source: Content
        public let aiRound: UUID?

        public init(_ title: String, source: Content, aiRound: UUID? = nil) {
            self.title = title
            self.source = source
            self.aiRound = aiRound
        }
    }

    public struct Receipt: Sendable {
        public let id: UUID
        public let error: (any Error)?
    }

    public let url: URL
    public let history: WorkbookHistory
    private let originalTarget: URL
    private let backups: BackupStore
    private weak var presenter: (any NSFilePresenter)?
    private let queue = DispatchQueue(label: "ai.skylu.skyfolio.text-autosave", qos: .userInitiated)
    private var saved: Content
    private var savedBytes: Data
    private var opened: Content?
    private var needsBackup = true
    private var pending: [Change] = []
    private var unwritten: (change: Change, bytes: Data)?
    private var lastReceipt: Receipt?

    /// `bytes` 是磁盘上现在的字节，写之前拿它比有没有被别人改过。
    public init(url: URL, source: Content, bytes: Data, history: WorkbookHistory, backups: BackupStore = BackupStore(),
                presenter: (any NSFilePresenter)? = nil) {
        self.url = url
        originalTarget = url.standardizedFileURL.resolvingSymlinksInPath()
        saved = source
        savedBytes = bytes
        opened = source
        self.history = history
        self.backups = backups
        self.presenter = presenter
    }

    public var lastSaved: Content { queue.sync { saved } }
    public var lastSavedBytes: Data { queue.sync { savedBytes } }

    public func submit(_ change: Change, completion: @escaping @MainActor @Sendable (Receipt) -> Void) {
        queue.async { [self] in
            pending.append(change)
            let receipt = processPending()!
            Task { @MainActor in completion(receipt) }
        }
    }

    /// 等后台写完再处理关闭和冲突。确认覆盖以后仍然要比对用户看到的那版，防止弹窗期间又改一次。
    @discardableResult
    public func flush(overwriting conflict: Conflict? = nil) -> Receipt? {
        queue.sync {
            _ = processPending()
            guard pending.isEmpty else { return lastReceipt }
            if let (change, bytes) = unwritten, let conflict, conflict.mayOverwrite {
                write(change, bytes, expected: conflict.currentBytes, backUp: true)
            } else if let (change, bytes) = unwritten, !(lastReceipt?.error is Conflict) {
                write(change, bytes, expected: savedBytes, backUp: needsBackup)
            }
            return lastReceipt
        }
    }

    private func processPending() -> Receipt? {
        while let change = pending.first {
            let bytes: Data
            do { bytes = try change.source.encoded() } catch {
                lastReceipt = Receipt(id: pending.last!.id, error: error)
                // 这一版写不出来（太大、核对不过），再试也一样。后面每一版都是完整的一份，用户撤回来就又能写了，别让它堵着；
                // 眼下只有它的话留着，报出去。磁盘、历史的毛病是暂时的，不走这里。
                guard pending.count > 1 else { break }
                pending.removeFirst()
                continue
            }
            do {
                try change.source.record(in: history, id: change.id, title: change.title, aiRound: change.aiRound,
                                         encoded: bytes, opened: opened, fileName: url.lastPathComponent)
                opened = nil
                pending.removeFirst()
            } catch {
                lastReceipt = Receipt(id: pending.last!.id, error: error)
                break
            }
            unwritten = (change, bytes)
            if !(lastReceipt?.error is Conflict) {
                write(change, bytes, expected: savedBytes, backUp: needsBackup)
            } else {
                lastReceipt = Receipt(id: change.id, error: lastReceipt?.error)
            }
        }
        return lastReceipt
    }

    private func write(_ change: Change, _ bytes: Data, expected: Data?, backUp: Bool) {
        do {
            let replaced = try Self.write(change.source, bytes, to: url, expecting: expected, presenter: presenter,
                                          backup: backUp ? backups : nil, originalTarget: originalTarget)
            saved = change.source
            savedBytes = bytes
            if replaced { needsBackup = false }
            unwritten = nil
            lastReceipt = Receipt(id: change.id, error: nil)
        } catch {
            lastReceipt = Receipt(id: change.id, error: error)
        }
    }

    @discardableResult
    public static func saveNew(_ source: Content, to url: URL, history: WorkbookHistory? = nil) throws -> Data {
        let bytes = try source.encoded()
        if let history {
            try source.record(in: history, id: UUID(), title: String(localized: "Saved As"), aiRound: nil,
                              encoded: bytes, opened: nil, fileName: url.lastPathComponent)
        }
        _ = try write(source, bytes, to: url, expecting: nil, presenter: nil, backup: nil)
        return bytes
    }

    private static func write(_ source: Content, _ bytes: Data, to url: URL, expecting expected: Data?,
                              presenter: (any NSFilePresenter)?, backup: BackupStore?, originalTarget: URL? = nil) throws -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let link = (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil
        let target = url.standardizedFileURL.resolvingSymlinksInPath()
        if let originalTarget {
            guard originalTarget == target else { throw Conflict(currentBytes: nil, movedLink: true) }
        } else if link {
            throw CocoaError(.fileWriteFileExists)
        }
        if link && target == url.standardizedFileURL { throw CocoaError(.fileWriteFileExists) }
        func read(_ file: URL) throws -> Data? {
            do { return try DocumentBytes.read(file, limit: Content.byteLimit) }
            catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return nil }
        }
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        var coordination: NSError?
        var result: Result<Bool, Error> = .failure(CocoaError(.fileWriteUnknown))
        coordinator.coordinate(writingItemAt: target, options: .forReplacing, error: &coordination) { destination in
            result = Result {
                let current = try read(destination)
                guard current == expected else { throw Conflict(currentBytes: current) }
                guard current != bytes else { return false }
                #if os(iOS)
                // Files 可能只授权了这一份文稿。系统在同一卷上提供可原子替换的临时目录。
                let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                         appropriateFor: destination, create: true)
                #else
                let staging = destination.deletingLastPathComponent().appendingPathComponent(".skyfolio-\(UUID())", isDirectory: true)
                try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                #endif
                defer { try? fm.removeItem(at: staging) }
                let temp = staging.appendingPathComponent(destination.lastPathComponent)
                try bytes.write(to: temp)
                try source.verify(Data(contentsOf: temp), encoded: bytes)
                if current != nil { try backup?.backUp(destination) }
                // 协调区之外的程序未必使用 NSFileCoordinator，替换前尽量晚地再比一次。
                if let originalTarget, url.standardizedFileURL.resolvingSymlinksInPath() != originalTarget {
                    throw Conflict(currentBytes: nil, movedLink: true)
                }
                let latest = try read(destination)
                guard latest == expected else { throw Conflict(currentBytes: latest) }
                if current == nil { try fm.moveItem(at: temp, to: destination) }
                else { _ = try fm.replaceItemAt(destination, withItemAt: temp) }
                return true
            }
        }
        if let coordination { throw coordination }
        return try result.get()
    }
}

extension DocumentAutosave where Content == OriginalText {
    public convenience init(url: URL, source: OriginalText, history: WorkbookHistory, backups: BackupStore = BackupStore(),
                            presenter: (any NSFilePresenter)? = nil) {
        self.init(url: url, source: source, bytes: source.bytes, history: history, backups: backups, presenter: presenter)
    }
}
