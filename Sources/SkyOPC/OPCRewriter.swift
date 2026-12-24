import Foundation
import SkyZip

/// 改了几个部件以后重新打包：别的条目连压缩好的字节一起照抄，顺序也不变。
extension OPCPackage {
    public struct NewPart: Sendable {
        public let name: String
        public let data: Data

        public init(name: String, data: Data) {
            self.name = name
            self.data = data
        }
    }

    public func rewritten(replacing: [String: Data], adding: [NewPart] = [], removing: Set<String> = []) throws(PackageError) -> Data {
        let changes = try byEntryName(replacing), gone = entryNames(removing)
        var writer = ZipWriter()
        do {
            for entry in zip.entries where !gone.contains(entry.name) {
                if let data = changes[entry.name] {
                    try writer.addFile(entry.name, contents: data, modified: entry.modified)
                } else {
                    try writer.addCopy(of: entry, compressed: zip.compressedData(of: entry))
                }
            }
            for part in adding { try writer.addFile(part.name, contents: part.data) }
        } catch {
            throw .zip(error)
        }
        return writer.finished()
    }

    /// 核对重新打好的包：没动的条目解压出来一个字节不差，换掉的、新加的正是要写的，不多不少。
    public func verify(_ rewritten: Data, replacing: [String: Data], adding: [NewPart] = [], removing: Set<String> = []) throws(PackageError) {
        let changes = try byEntryName(replacing), gone = entryNames(removing)
        let saved = try OPCPackage(data: rewritten).zip
        guard saved.entries.map(\.name) == zip.entries.map(\.name).filter({ !gone.contains($0) }) + adding.map(\.name) else { throw .rewriteMismatch("") }
        for entry in zip.entries where !entry.isDirectory && !gone.contains(entry.name) {
            let expected: Data
            if let new = changes[entry.name] { expected = new } else { expected = try contents(of: entry, in: zip) }
            guard let after = saved.entry(named: entry.name), try contents(of: after, in: saved) == expected else { throw .rewriteMismatch(entry.name) }
        }
        for part in adding {
            guard let after = saved.entry(named: part.name), try contents(of: after, in: saved) == part.data else { throw .rewriteMismatch(part.name) }
        }
    }

    private func contents(of entry: ZipEntry, in zip: ZipArchive) throws(PackageError) -> Data {
        do { return try zip.contents(of: entry) } catch { throw .zip(error) }
    }

    private func entryNames(_ parts: Set<String>) -> Set<String> { Set(parts.compactMap { entry($0)?.name }) }

    /// 部件名不分大小写，zip 里的条目名是哪种写法就按哪种写。
    private func byEntryName(_ parts: [String: Data]) throws(PackageError) -> [String: Data] {
        var result: [String: Data] = [:]
        for (part, data) in parts {
            guard let entry = entry(part) else { throw .missingPart(part) }
            result[entry.name] = data
        }
        return result
    }
}
