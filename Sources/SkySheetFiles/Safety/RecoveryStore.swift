import Foundation
import SkyDocs
import SkyText

/// 第五道保险（设计第十节）：没保存的改动隔一会儿存一份恢复副本（xlsx，不碰原文件）。文档正常关掉（存了，或者
/// 用户选了不存）时删掉它；App 异常退出，下次启动时还在的就是要恢复的。
///
/// 没用 NSDocument 自带的「另处自动保存」：它恢复时要靠系统的窗口恢复，什么时候恢复、恢复成什么样不好控制，
/// 也没法在自检里测。自己写，规则简单、看得见（2026-10-08 M3 定的，设计第十节第 5 条）。
public struct RecoveryStore: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let id: UUID
        /// 原文件（新建的、从 csv 来还没存成 xlsx 的也记原来那个 csv）。
        public let originalPath: String?
        public let displayName: String
        public let savedAt: Date
        public let textFormat: OriginalText.Format?
        /// Word 这类整包存的文档是哪种扩展名；表格和 Markdown 不写。
        public let package: String?
        fileprivate var textRevision: UUID?

        public init(id: UUID, originalPath: String?, displayName: String, savedAt: Date,
                    textFormat: OriginalText.Format? = nil, package: String? = nil) {
            self.id = id
            self.originalPath = originalPath
            self.displayName = displayName
            self.savedAt = savedAt
            self.textFormat = textFormat
            self.package = package
        }
    }

    public let root: URL

    public init(root: URL = SafetyFolders.recovery) {
        self.root = root
    }

    /// 存（或者更新）一份。先写数据再写说明，两个都是原子写：说明在，数据一定是完整的。
    public func save(_ data: Data, entry: Entry) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var manifest = entry
        let previous = entry.textFormat != nil ? loadEntry(at: infoURL(entry.id)) : nil
        if entry.textFormat != nil { manifest.textRevision = UUID() }
        let payload = dataURL(manifest)
        try data.write(to: payload, options: .atomic)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(manifest).write(to: infoURL(entry.id), options: .atomic)
        } catch {
            if manifest.textRevision != nil { try? FileManager.default.removeItem(at: payload) }
            throw error
        }
        // 先公布能解读新版字节的说明，再收旧版。编码切换时中断不会让旧说明指向新版字节。
        if let previous, previous.textFormat != nil, dataURL(previous) != payload {
            try? FileManager.default.removeItem(at: dataURL(previous))
        }
    }

    public func remove(_ id: UUID) {
        if let entry = loadEntry(at: infoURL(id)), entry.textFormat != nil || entry.package != nil {
            try? FileManager.default.removeItem(at: dataURL(entry))
        }
        try? FileManager.default.removeItem(at: infoURL(id))
        try? FileManager.default.removeItem(at: dataURL(id))
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id.uuidString + ".md"))
    }

    /// 还在的恢复副本，新的在前。说明坏了或者数据丢了的跳过。
    public func entries() -> [Entry] {
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == "json" }
            .compactMap { loadEntry(at: $0) }
            .filter { FileManager.default.fileExists(atPath: dataURL($0).path) }
            .sorted { $0.savedAt > $1.savedAt }
    }

    public func dataURL(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString + ".xlsx")
    }

    public func dataURL(_ entry: Entry) -> URL {
        // 扩展名来自我们自己写的说明，还是只认这几种：文件夹里的东西可能被别人动过。
        if let package = entry.package, (DocumentKind.word.extensions + DocumentKind.slides.extensions).contains(package) { return root.appendingPathComponent(entry.id.uuidString + "." + package) }
        guard entry.textFormat != nil else { return dataURL(entry.id) }
        let revision = entry.textRevision.map { "-" + $0.uuidString } ?? ""
        return root.appendingPathComponent(entry.id.uuidString + revision + ".md")
    }

    private func loadEntry(at url: URL) -> Entry? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: url)).flatMap { try? decoder.decode(Entry.self, from: $0) }
    }

    private func infoURL(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString + ".json")
    }
}
