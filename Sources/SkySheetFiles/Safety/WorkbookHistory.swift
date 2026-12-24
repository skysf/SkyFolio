import CryptoKit
import Foundation
import SkyDocs
import SkyText
import SkyZip

/// 每次提交一个条目。工作簿中没改过的 ZIP 部件共用磁盘内容，历史放在应用自己的目录里。
public struct WorkbookHistory: Sendable {
    public struct Version: Codable, Identifiable, Sendable {
        public let id: UUID
        public let date: Date
        public let title: String
        public let aiRound: UUID?
        fileprivate let fileName: String
        fileprivate let digest: String
        fileprivate let parts: [String]
        fileprivate let diskDigest: String?
        public let textFormat: OriginalText.Format?
    }

    private let folder: URL
    private var parts: URL { folder.appendingPathComponent("Parts", isDirectory: true) }

    public init(file: URL, root: URL = SafetyFolders.applicationSupport.appendingPathComponent("History")) {
        let path = file.standardizedFileURL.resolvingSymlinksInPath().path
        // iOS 更新应用时沙盒的绝对路径可能变，应用自己的文稿按相对路径认。
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path + "/"
        let key = path.hasPrefix(home) ? "~/" + String(path.dropFirst(home.count)) : path
        folder = root.appendingPathComponent(Self.digest(Data(key.utf8)), isDirectory: true)
    }

    public func versions() throws -> [Version] {
        try manifests().map { try JSONDecoder().decode(Version.self, from: Data(contentsOf: $0)) }
    }

    /// 列表按新到旧排列。给一串连续的 AI 操作之前的版本加标签，用户插入自己的编辑就另起一段。
    public static func restoreLabel(at index: Int, in versions: [Version]) -> String {
        let title = versions[index].title
        guard index > 0, let round = versions[index - 1].aiRound, versions[index].aiRound != round else { return title }
        return String(localized: "Before AI edits · \(title)")
    }

    /// CSV 本身保存第一张表的值。在同一台设备上，文件仍是当时那份时，还原历史里的公式、样式和其余工作表。
    func latestWorkbook(matching bytes: Data) throws -> LoadedWorkbook? {
        guard let url = try manifests().first else { return nil }
        let entry = try JSONDecoder().decode(Version.self, from: Data(contentsOf: url))
        guard entry.fileName == "Version.xlsx", entry.diskDigest == Self.digest(bytes) else { return nil }
        return try load(entry)
    }

    public func load(_ version: Version) throws -> LoadedWorkbook {
        try LoadedWorkbook(data: loadBytes(version), url: URL(fileURLWithPath: version.fileName))
    }

    /// 只有当前磁盘字节与历史相符才沿用编码。没有 BOM 的 GB18030 内容可能也能解成 UTF-8。
    public func latestText(matching bytes: Data) throws -> OriginalText? {
        let hash = Self.digest(bytes)
        for manifest in try manifests() {
            let entry = try JSONDecoder().decode(Version.self, from: Data(contentsOf: manifest))
            if let format = entry.textFormat, entry.diskDigest == hash {
                return try OriginalText(bytes, format: format)
            }
        }
        return nil
    }

    public func loadText(_ version: Version) throws -> OriginalText {
        let bytes = try loadBytes(version)
        if let format = version.textFormat { return try OriginalText(bytes, format: format) }
        return try OriginalText(bytes)
    }

    private func loadBytes(_ version: Version) throws -> Data {
        var data = Data()
        for hash in version.parts {
            let bytes = try Data(contentsOf: parts.appendingPathComponent(hash))
            guard Self.digest(bytes) == hash else { throw CocoaError(.fileReadCorruptFile) }
            data.append(bytes)
        }
        guard Self.digest(data) == version.digest else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    /// 第一次编辑时也记下打开时的版本。已打开的版本正好是上次落盘的那一步，就接着它写。
    /// 同一步重试沿用 UUID；多个窗口或进程写到同一份历史时，在目录级协调区里分配顺序。
    func record(id: UUID, title: String, aiRound: UUID?, xlsx: Data, diskBytes: Data?, opened: Data?, fileName: String) throws {
        try record(id: id, title: title, aiRound: aiRound, bytes: xlsx, diskBytes: diskBytes,
                   opened: opened, openedName: fileName, versionName: "Version.xlsx")
    }

    func recordText(id: UUID, title: String, aiRound: UUID?, source: OriginalText, opened: OriginalText?, fileName: String) throws {
        try record(id: id, title: title, aiRound: aiRound, bytes: source.bytes, diskBytes: source.bytes,
                   opened: opened?.bytes, openedName: fileName, versionName: "Version.md",
                   textFormat: source.format, openedFormat: opened?.format)
    }

    /// Word 这类包：没改过的部件和上一版共用磁盘内容，一份带图的文档改一百次也只存一份图。
    func recordPackage(id: UUID, title: String, aiRound: UUID?, bytes: Data, opened: Data?, fileName: String) throws {
        let name = "Version." + (fileName as NSString).pathExtension.lowercased()
        try record(id: id, title: title, aiRound: aiRound, bytes: bytes, diskBytes: bytes, opened: opened, openedName: fileName, versionName: name)
    }

    /// 某一版的原字节（Word 文档）。
    public func loadPackage(_ version: Version) throws -> Data { try loadBytes(version) }

    private func record(id: UUID, title: String, aiRound: UUID?, bytes: Data, diskBytes: Data?, opened: Data?,
                        openedName: String, versionName: String, textFormat: OriginalText.Format? = nil,
                        openedFormat: OriginalText.Format? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: parts, withIntermediateDirectories: true)
        var coordination: NSError?
        var result: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &coordination) { _ in
            result = Result {
                let existing = try manifests()
                if existing.contains(where: { $0.lastPathComponent.hasSuffix(id.uuidString + ".json") }) { return }
                var number = existing.first.flatMap { Int($0.lastPathComponent.prefix(16)) } ?? 0
                func append(_ id: UUID, _ title: String, _ round: UUID?, _ bytes: Data, _ name: String,
                            _ diskHash: String?, _ format: OriginalText.Format?) throws {
                    let isPackage = [DocumentKind.xlsx, .word, .slides].contains { $0.extensions.contains((name as NSString).pathExtension.lowercased()) }
                    let ranges = isPackage ? try ZipArchive(data: bytes).storageRanges : [0..<bytes.count]
                    let hashes = try ranges.map { range in
                        let part = bytes.subdata(in: range)
                        let hash = Self.digest(part)
                        let url = parts.appendingPathComponent(hash)
                        if !fm.fileExists(atPath: url.path) { try part.write(to: url, options: .atomic) }
                        return hash
                    }
                    let item = Version(id: id, date: Date(), title: title, aiRound: round, fileName: name,
                                       digest: Self.digest(bytes), parts: hashes, diskDigest: diskHash, textFormat: format)
                    number += 1
                    let name = String(format: "%016lld-", Int64(number)) + id.uuidString + ".json"
                    try JSONEncoder().encode(item).write(to: folder.appendingPathComponent(name), options: .atomic)
                }
                if let opened {
                    let hash = Self.digest(opened)
                    let previous = try existing.first.map { try JSONDecoder().decode(Version.self, from: Data(contentsOf: $0)) }
                    if previous?.diskDigest != hash || previous?.textFormat != openedFormat {
                        try append(UUID(), String(localized: "Opened Version"), nil, opened, openedName, hash, openedFormat)
                    }
                }
                try append(id, title, aiRound, bytes, versionName, diskBytes.map(Self.digest), textFormat)
            }
        }
        if let coordination { throw coordination }
        try result.get()
    }

    private func manifests() throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
