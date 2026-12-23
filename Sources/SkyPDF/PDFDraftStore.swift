import CryptoKit
import Darwin
import Foundation
import Synchronization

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
    /// SkyFolio 没开着的时候文件改了名、挪了地方，草稿还在旧名字下面，也在这里接过来。
    public func load(for file: URL, source: Data) throws -> Draft? {
        try Self.known.withLock { known in
            let folder = folder(for: file)
            do {
                try claim(folder, for: file, &known)
                guard let manifest = try manifest(in: folder) else { return nil }
                // 同一张图可以盖在每一页上：只读一次，各页共用内存里的那一份。
                var photos: [String: Data] = [:]
                let markups = try manifest.items.map { item in
                    let content: PDFMarkup.Content
                    switch item.content {
                    case .text(let text): content = .text(text)
                    case .image(let digest):
                        guard let data = photos[digest] ?? photo(digest, in: folder, &known) else { throw PDFDraftError.unreadable }
                        photos[digest] = data
                        content = .image(data)
                    }
                    return PDFMarkup(id: item.id, page: item.page, frame: item.frame, content: content)
                }
                known[folder.path]?.failed = false
                return Draft(markups: markups, sourceChanged: manifest.source != Self.digest(source))
            } catch {
                known[folder.path, default: Known()].failed = true
                throw error
            }
        }
    }

    /// 空数组等于删掉草稿。读不全的旧草稿整份挪到一边，不盖掉、也不删；这份从头写全，图片用内存里的好数据。
    /// 同一份文件的几次保存，由调用方按改动的先后一个一个调（Mac 和移动端都是这样）；这里只保证不会两个同时写。
    /// 要算原 PDF 和图片的哈希（每 100 MB 大约 0.1 秒），大文件请放在后台调。
    ///
    /// source 是用户认可过位置的那一版原文件。原文件被别的程序换掉、用户还没确认时传 nil：照旧记着草稿里原来那一版，
    /// 没有就当作对不上任何文件，再打开仍然提示。宿主关掉再开以后手上没有旧文件，只有草稿里有它的哈希。
    public func save(_ markups: [PDFMarkup], for file: URL, source: Data?) throws {
        try Self.known.withLock { known in
            let fm = FileManager.default
            let folder = folder(for: file)
            var previous = try? manifest(in: folder)
            // 图片坏了的旧草稿下面要挪开，它记的是哪一版原文件照样有用。
            let recorded = previous
            // 说明读不懂（nil）、上次打开没读出来、图片缺了或变了，都算读不全：用户没看到里面有什么，盖掉就找不回来了。
            if previous == nil || known[folder.path]?.failed == true || !hasPhotos(of: previous, in: folder, &known) {
                if fm.fileExists(atPath: folder.appendingPathComponent(Self.manifestName).path) { try setAside(folder, "unreadable", &known) }
                known[folder.path] = nil
                previous = nil
            }
            guard !markups.isEmpty else {
                if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
                known[folder.path] = nil
                return
            }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var digests: [Data: String] = [:], images: Set<String> = []
            let items = try markups.map { markup in
                let content: Item.Content
                switch markup.content {
                case .text(let text): content = .text(text)
                case .image(let data):
                    // 盖在很多页上的同一张图只算一次哈希：Data 比较先看是不是同一块内存，比算哈希快得多。
                    let digest = digests[data] ?? Self.digest(data)
                    digests[data] = digest
                    if images.insert(digest).inserted, previous?.images.contains(digest) != true {
                        let url = folder.appendingPathComponent(digest)
                        try write(data, to: url)
                        known[folder.path, default: Known()].photos[digest] = FileStamp(url)
                    }
                    content = .image(digest)
                }
                return Item(id: markup.id, page: markup.page, frame: markup.frame, content: content)
            }
            // 先有图片，再换说明：说明在，它提到的图片就一定都在。旧图片最后才收。
            let next = Manifest(version: Manifest.current, source: source.map(Self.digest) ?? recorded?.source ?? "",
                                file: source == nil ? recorded?.file : SourceFile(file) ?? recorded?.file,
                                path: key(PDFFileIdentity.realPath(file)), items: items)
            try write(JSONEncoder().encode(next), to: folder.appendingPathComponent(Self.manifestName))
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name != Self.manifestName && !images.contains(name) {
                try? fm.removeItem(at: folder.appendingPathComponent(name))
                known[folder.path]?.photos[name] = nil
            }
        }
    }

    /// 文件改名或挪走以后，草稿跟着走。新位置原来的草稿属于被换掉的那份文件，挪到一边不删；
    /// 挪过来的文件自己没有草稿时也一样，不然打开就是别人的标注。
    public func move(from old: URL, to new: URL) throws {
        try Self.known.withLock { known in
            let fm = FileManager.default
            let from = folder(for: old), to = folder(for: new)
            // 只改了大小写时，旧地址按磁盘现在的样子认出来就是新名字，要照原来的写法再找一次。
            let written = folder(at: PDFFileIdentity.realPath(old.deletingLastPathComponent()) + "/" + old.lastPathComponent)
            guard from != to || written != to else { return }
            let there = try? manifest(in: to)
            // 新位置的草稿也可能就是它自己的：同一次改名来问两遍，或者改名以后已经又存过。只改大小写的位置没变，一定是。
            let own = if let there { from == to || there.file != nil && there.file == SourceFile(new) } else { false }
            guard let left = [from, written].first(where: { $0 != to && fm.fileExists(atPath: $0.path) }) ?? leftBehind(by: new, except: to) else {
                if there != nil, !own { try setAside(to, "replaced", &known) }
                return
            }
            // 两份都是它的，留后存的那份。旧的也不能留在原处，不然用户清空标注以后它又冒出来。
            if own, saved(to) >= saved(left) { return try setAside(left, "replaced", &known) }
            if fm.fileExists(atPath: to.path) { try setAside(to, "replaced", &known) }
            try carry(left, to: to, for: new, &known)
        }
    }

    // MARK: - 存成什么样

    private struct Manifest: Codable {
        static let current = 1
        let version: Int
        /// 标注的位置是照哪一版原 PDF 摆的，SHA-256。空的对不上任何文件。
        let source: String
        /// 那一版是磁盘上的哪个文件。两份内容一样的合同只有它分得开。
        var file: SourceFile?
        /// 存草稿时原 PDF 在哪，写法和 key 一样。
        var path: String?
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

    /// 磁盘上的一个文件是哪一个。改名、挪动都不变；复制出来的是新文件，序号不一样。
    private struct SourceFile: Codable, Equatable {
        /// 哪个盘。U 盘常用的 exFAT 和 FAT 没有固定的序号，这里是 nil：只在按路径找到以后拿来核对，不凭它去找。
        let volume: String?
        let number: UInt64
        let created: Int64

        init?(_ url: URL) {
            let path = PDFFileIdentity.realPath(url)
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            // 新建一个 URL：URL 会记住以前查过的结果。
            let disk = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey, .volumeSupportsPersistentIDsKey])
            volume = disk?.volumeSupportsPersistentIDs == true ? disk?.volumeUUIDString : nil
            number = UInt64(info.st_ino)
            created = info.st_birthtimespec.nanoseconds
        }
    }

    private static let manifestName = "draft.json"

    // MARK: - 这次运行里见过的草稿

    private struct Known {
        /// 图片的文件名 → 核对过内容的那一刻，磁盘上那个文件的样子。
        var photos: [String: FileStamp] = [:]
        /// 上次打开没读出来。就算下次又读得出来了（当时磁盘正忙、没有权限），用户也没见过里面的标注。
        var failed = false
        /// 从磁盘上读过几次图片，只给自检看。
        var reads = 0
    }

    /// 一个文件此刻的样子。内容改了，就算大小没变、修改时间又被拨回去，changed 也会变：它只能由系统写。
    private struct FileStamp: Equatable {
        let number: UInt64
        let size, modified, changed: Int64

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            number = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modified = info.st_mtimespec.nanoseconds
            changed = info.st_ctimespec.nanoseconds
        }
    }

    /// 按草稿文件夹的路径记。它也是全部读写共用的锁：几个窗口或后台任务可能同时存，先后排队，
    /// 免得一个在收旧图片、另一个刚要用它。
    private static let known = Mutex<[String: Known]>([:])

    /// 自检用：拖动、反复保存时不该再涨。
    package static var photoReads: Int { known.withLock { $0.values.reduce(0) { $0 + $1.reads } } }

    /// 读一张图片并核对内容，缺了、变了返回 nil。
    private func photo(_ digest: String, in folder: URL, _ known: inout [String: Known]) -> Data? {
        let url = folder.appendingPathComponent(digest)
        known[folder.path, default: Known()].reads += 1
        // 先记样子再读：读的时候正好被改了，下次样子对不上，会重新核对。
        guard let stamp = FileStamp(url), let data = try? Data(contentsOf: url), Self.digest(data) == digest else { return nil }
        known[folder.path]?.photos[digest] = stamp
        return data
    }

    /// 说明里提到的图片都还是好的吗。拖动时一秒要存好几次，没变过的文件只看一眼样子，不重读几十 MB。
    private func hasPhotos(of manifest: Manifest?, in folder: URL, _ known: inout [String: Known]) -> Bool {
        (manifest?.images ?? []).allSatisfy { name in
            if let checked = known[folder.path]?.photos[name], checked == FileStamp(folder.appendingPathComponent(name)) { return true }
            return photo(name, in: folder, &known) != nil
        }
    }

    // MARK: - 草稿跟着文件走

    /// 按路径找不到草稿，或者找到的是存给另一个文件的，就去找这个文件留在旧位置的那份，接过来。
    ///
    /// 只认磁盘给文件的序号，不比内容：复制出来的副本内容一模一样，可是不能带上别人的标注。序号变了就认不出，当作没有草稿，
    /// 旧的那份留在原处不删。拷到别的盘一定会变；在别的设备上改了名、由 iCloud 重新下载的，可能会变；
    /// 改名以前被别的程序整份重写过、用户又没确认的，草稿认的还是旧版那个文件。
    /// 只要名字和位置没变，序号变了也照样按路径找得到。
    private func claim(_ folder: URL, for file: URL, _ known: inout [String: Known]) throws {
        let occupied = FileManager.default.fileExists(atPath: folder.appendingPathComponent(Self.manifestName).path)
        if occupied {
            guard let saved = try? manifest(in: folder), saved.file != SourceFile(file) else { return }
        }
        guard let left = leftBehind(by: file, except: folder) else { return }
        if FileManager.default.fileExists(atPath: folder.path) { try setAside(folder, "replaced", &known) }
        try carry(left, to: folder, for: file, &known)
    }

    /// 存给这个文件、而它已经不在那里了的草稿。
    private func leftBehind(by file: URL, except folder: URL) -> URL? {
        guard let identity = SourceFile(file), identity.volume != nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
        // 每打开一份没标注过的 PDF 都要看一遍所有草稿，所以先在原始字节里找序号，对得上的才解析。
        let number = Data(String(identity.number).utf8)
        // 挪到一边的，名字里有点。
        return names.filter { !$0.contains(".") && $0 != folder.lastPathComponent }
            .map { root.appendingPathComponent($0, isDirectory: true) }
            .filter { candidate in
                guard let data = try? Data(contentsOf: candidate.appendingPathComponent(Self.manifestName)), data.range(of: number) != nil,
                      let manifest = try? manifest(in: candidate), manifest.file == identity, let path = manifest.path else { return false }
                return isGone(path, now: file)
            }
            .max { saved($0) < saved($1) }
    }

    /// 旧位置上已经没有文件了吗。还有的话就不动那份草稿：可能是硬链接，也可能是别的程序把原文件改名当备份、在原处写了新的。
    /// 没有权限看也按还在算（iPhone 上放在别的 App 里的文件），那里靠宿主记得旧地址，来调 move。
    private func isGone(_ key: String, now file: URL) -> Bool {
        let path = key.hasPrefix("~/") ? PDFFileIdentity.realPath(home) + key.dropFirst() : key
        var info = stat()
        guard stat(path, &info) != 0 else {
            // 只改了大小写：旧的写法照样打得开，打开的就是它。
            return PDFFileIdentity.realPath(URL(fileURLWithPath: path)) == PDFFileIdentity.realPath(file)
        }
        return errno == ENOENT || errno == ENOTDIR
    }

    /// 把草稿换到新名字下。先改说明里的位置再挪：中间断电的话，下次打开按文件序号还接得回来。
    private func carry(_ from: URL, to folder: URL, for file: URL, _ known: inout [String: Known]) throws {
        // 说明读不懂的原样跟着走，打开时再照实说。
        if var next = try? manifest(in: from) {
            // 存的时候正好看不到文件，现在补上。记着的不改，对不上任何文件的也不补：原文件换过、用户还没确认时就是这两种。
            if next.file == nil, !next.source.isEmpty { next.file = SourceFile(file) }
            next.path = key(PDFFileIdentity.realPath(file))
            try write(JSONEncoder().encode(next), to: from.appendingPathComponent(Self.manifestName))
        }
        try FileManager.default.moveItem(at: from, to: folder)
        known[folder.path] = known.removeValue(forKey: from.path)
    }

    private func setAside(_ folder: URL, _ reason: String, _ known: inout [String: Known]) throws {
        try FileManager.default.moveItem(at: folder, to: folder.appendingPathExtension("\(reason)-\(UUID().uuidString)"))
        known[folder.path] = nil
    }

    /// 什么时候存的。
    private func saved(_ folder: URL) -> Int64 { FileStamp(folder.appendingPathComponent(Self.manifestName))?.modified ?? 0 }

    /// iOS 更新 App 以后沙盒的绝对路径会变，主目录下的文件按相对路径认，和 WorkbookHistory 同一个办法。
    private func key(_ path: String) -> String {
        let home = PDFFileIdentity.realPath(home) + "/"
        return path.hasPrefix(home) ? "~/" + String(path.dropFirst(home.count)) : path
    }

    private func folder(at path: String) -> URL { root.appendingPathComponent(Self.digest(Data(key(path).utf8)), isDirectory: true) }
    private func folder(for file: URL) -> URL { folder(at: PDFFileIdentity.realPath(file)) }

    private func manifest(in folder: URL) throws -> Manifest? {
        let url = folder.appendingPathComponent(Self.manifestName)
        // 第一次存到一半就断电，只有图片、还没有说明：等于没有草稿。
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url)),
              manifest.version == Manifest.current else { throw PDFDraftError.unreadable }
        return manifest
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

private extension timespec {
    var nanoseconds: Int64 { Int64(tv_sec) * 1_000_000_000 + Int64(tv_nsec) }
}
