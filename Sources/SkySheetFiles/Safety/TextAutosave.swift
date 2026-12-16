import Foundation
import SkyDocs
import SkyText

/// 跟工作簿一样，一次已提交的编辑就是一个历史版本。磁盘冲突时继续记历史，等用户处理写回。
public final class TextAutosave: @unchecked Sendable {
    public struct Conflict: LocalizedError {
        fileprivate let currentBytes: Data?
        fileprivate var movedLink = false
        public var mayOverwrite: Bool { !movedLink }
        public var errorDescription: String? {
            movedLink
                ? String(localized: "This link now points to another file. Reopen it or save a separate copy.")
                : String(localized: "Another app changed this file. Your edits are in Version History.")
        }
    }

    public struct Change: Sendable {
        public let id = UUID()
        public let title: String
        public let source: OriginalText
        public let aiRound: UUID?

        public init(_ title: String, source: OriginalText, aiRound: UUID? = nil) {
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
    private var saved: OriginalText
    private var opened: OriginalText?
    private var needsBackup = true
    private var pending: [Change] = []
    private var unwritten: Change?
    private var lastReceipt: Receipt?

    public init(url: URL, source: OriginalText, history: WorkbookHistory, backups: BackupStore = BackupStore(),
                presenter: (any NSFilePresenter)? = nil) {
        self.url = url
        originalTarget = url.standardizedFileURL.resolvingSymlinksInPath()
        saved = source
        opened = source
        self.history = history
        self.backups = backups
        self.presenter = presenter
    }

    public var lastSaved: OriginalText { queue.sync { saved } }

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
            if let change = unwritten, let conflict, conflict.mayOverwrite {
                write(change, expected: conflict.currentBytes, backUp: true)
            } else if let change = unwritten, !(lastReceipt?.error is Conflict) {
                write(change, expected: saved.bytes, backUp: needsBackup)
            }
            return lastReceipt
        }
    }

    private func processPending() -> Receipt? {
        while let change = pending.first {
            do {
                try history.recordText(id: change.id, title: change.title, aiRound: change.aiRound,
                                       source: change.source, opened: opened, fileName: url.lastPathComponent)
                opened = nil
                pending.removeFirst()
            } catch {
                lastReceipt = Receipt(id: pending.last!.id, error: error)
                break
            }
            unwritten = change
            if !(lastReceipt?.error is Conflict) {
                write(change, expected: saved.bytes, backUp: needsBackup)
            } else {
                lastReceipt = Receipt(id: change.id, error: lastReceipt?.error)
            }
        }
        return lastReceipt
    }

    private func write(_ change: Change, expected: Data?, backUp: Bool) {
        do {
            let replaced = try Self.write(change.source, to: url, expecting: expected, presenter: presenter,
                                          backup: backUp ? backups : nil, originalTarget: originalTarget)
            saved = change.source
            if replaced { needsBackup = false }
            unwritten = nil
            lastReceipt = Receipt(id: change.id, error: nil)
        } catch {
            lastReceipt = Receipt(id: change.id, error: error)
        }
    }

    public static func saveNew(_ source: OriginalText, to url: URL, history: WorkbookHistory? = nil) throws {
        if let history {
            try history.recordText(id: UUID(), title: String(localized: "Saved As"), aiRound: nil,
                                   source: source, opened: nil, fileName: url.lastPathComponent)
        }
        _ = try write(source, to: url, expecting: nil, presenter: nil, backup: nil)
    }

    private static func write(_ source: OriginalText, to url: URL, expecting expected: Data?,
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
            do { return try DocumentBytes.read(file, limit: 8 * 1024 * 1024) }
            catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return nil }
        }
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        var coordination: NSError?
        var result: Result<Bool, Error> = .failure(CocoaError(.fileWriteUnknown))
        coordinator.coordinate(writingItemAt: target, options: .forReplacing, error: &coordination) { destination in
            result = Result {
                let current = try read(destination)
                guard current == expected else { throw Conflict(currentBytes: current) }
                guard current != source.bytes else { return false }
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
                try source.bytes.write(to: temp)
                try source.verify(Data(contentsOf: temp))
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
