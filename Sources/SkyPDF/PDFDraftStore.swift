import CryptoKit
import Darwin
import Foundation

public enum PDFDraftError: Error, LocalizedError, Equatable {
    /// 草稿在，但读不懂：说明坏了、图片缺了或变了，或者是更新的版本写的。
    case unreadable

    public var errorDescription: String? {
        String(localized: "SkyFolio couldn’t read the markup it saved for this PDF. The PDF itself is unchanged.")
    }
}

/// 没导出的标注自动存在本机，关掉再开还在。不写进原 PDF，也不跨设备同步。
///
/// 一份 PDF 一个文件夹：`draft.json` 记标注，图片各存一个文件，用内容的 SHA-256 起名。拖一下文字就要存一次，
/// 图片没变就不重写；JSON 里也不用塞 base64。
public struct PDFDraftStore: Sendable {
    public struct Draft: Sendable {
        public let markups: [PDFMarkup]
        /// 存草稿以后原 PDF 又变了。标注照旧给，由界面提示用户核对位置。
        public let sourceChanged: Bool

        public init(markups: [PDFMarkup], sourceChanged: Bool) {
            self.markups = markups
            self.sourceChanged = sourceChanged
        }
    }

    public let root: URL
    private let home: URL

    public init(root: URL) { self.init(root: root, home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) }

    /// 自检用：假装主目录换了地方。
    package init(root: URL, home: URL) {
        self.root = root
        self.home = home
    }

    /// 没有草稿返回 nil；草稿在但读不懂就抛错，不能当成没有，不然下次保存会盖掉它。
    public func load(for file: URL, source: Data) throws -> Draft? {
        try Self.lock.withLock {
            let folder = folder(for: file)
            guard let manifest = try manifest(in: folder) else { return nil }
            let markups = try manifest.items.map { item in
                let content: PDFMarkup.Content
                switch item.content {
                case .text(let text): content = .text(text)
                case .image(let digest):
                    guard let data = try? Data(contentsOf: folder.appendingPathComponent(digest)), Self.digest(data) == digest else {
                        throw PDFDraftError.unreadable
                    }
                    content = .image(data)
                }
                return PDFMarkup(id: item.id, page: item.page, frame: item.frame, content: content)
            }
            return Draft(markups: markups, sourceChanged: manifest.source != Self.digest(source))
        }
    }

    /// 空数组等于删掉草稿。读不懂的旧草稿挪到一边，不盖掉、也不删。
    /// 要算原 PDF 和图片的哈希（每 100 MB 大约 0.1 秒），大文件请放在后台调。
    public func save(_ markups: [PDFMarkup], for file: URL, source: Data) throws {
        try Self.lock.withLock {
            let fm = FileManager.default
            let folder = folder(for: file)
            let previous: Manifest?
            do { previous = try manifest(in: folder) } catch PDFDraftError.unreadable {
                try fm.moveItem(at: folder, to: folder.appendingPathExtension("unreadable-\(UUID().uuidString)"))
                previous = nil
            }
            guard !markups.isEmpty else {
                if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
                return
            }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var images: Set<String> = []
            let items = try markups.map { markup in
                let content: Item.Content
                switch markup.content {
                case .text(let text): content = .text(text)
                case .image(let data):
                    let digest = Self.digest(data)
                    if images.insert(digest).inserted, !(previous?.images.contains(digest) ?? false && holds(digest, in: folder, count: data.count)) {
                        try write(data, to: folder.appendingPathComponent(digest))
                    }
                    content = .image(digest)
                }
                return Item(id: markup.id, page: markup.page, frame: markup.frame, content: content)
            }
            // 先有图片，再换说明：说明在，它提到的图片就一定都在。旧图片最后才收。
            try write(JSONEncoder().encode(Manifest(version: Manifest.current, source: Self.digest(source), items: items)),
                      to: folder.appendingPathComponent(Self.manifestName))
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name != Self.manifestName && !images.contains(name) {
                try? fm.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }

    /// 文件改名或挪走以后，草稿跟着走。新位置原来的草稿属于被换掉的那份文件，挪到一边不删。
    public func move(from old: URL, to new: URL) throws {
        try Self.lock.withLock {
            let fm = FileManager.default
            let from = folder(for: old), to = folder(for: new)
            guard from != to, fm.fileExists(atPath: from.path) else { return }
            if fm.fileExists(atPath: to.path) {
                try fm.moveItem(at: to, to: to.appendingPathExtension("replaced-\(UUID().uuidString)"))
            }
            try fm.moveItem(at: from, to: to)
        }
    }

    // MARK: - 存成什么样

    private struct Manifest: Codable {
        static let current = 1
        let version: Int
        /// 存草稿时原 PDF 的 SHA-256。
        let source: String
        let items: [Item]

        var images: Set<String> {
            Set(items.compactMap { if case .image(let digest) = $0.content { digest } else { nil } })
        }
    }

    private struct Item: Codable {
        enum Content: Codable {
            case text(PDFMarkupText)
            case image(String)
        }

        let id: UUID
        let page: Int
        let frame: CGRect
        let content: Content
    }

    private static let manifestName = "draft.json"
    /// 几个窗口或后台任务可能同时存，先后排队，免得一个在收旧图片、另一个刚要用它。
    private static let lock = NSLock()

    /// iOS 更新 App 以后沙盒的绝对路径会变，主目录下的文件按相对路径认，和 WorkbookHistory 同一个办法。
    private func folder(for file: URL) -> URL {
        let path = PDFFileIdentity.realPath(file), home = PDFFileIdentity.realPath(home) + "/"
        let key = path.hasPrefix(home) ? "~/" + String(path.dropFirst(home.count)) : path
        return root.appendingPathComponent(Self.digest(Data(key.utf8)), isDirectory: true)
    }

    private func manifest(in folder: URL) throws -> Manifest? {
        let url = folder.appendingPathComponent(Self.manifestName)
        // 第一次存到一半就断电，只有图片、还没有说明：等于没有草稿。
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url)),
              manifest.version == Manifest.current else { throw PDFDraftError.unreadable }
        return manifest
    }

    private func holds(_ name: String, in folder: URL, count: Int) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
        return attributes?[.size] as? Int == count
    }

    /// 写进临时文件、落盘，再换上去。系统的 .atomic 只保证程序看不到写了一半的文件；
    /// 断电时可能名字已经换过去、内容还没落盘，所以换名之前先让内容落盘。
    private func write(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        do {
            try data.write(to: temporary)
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            if fcntl(handle.fileDescriptor, F_BARRIERFSYNC) != 0 { try handle.synchronize() }
            guard rename(temporary.path, url.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
