import Darwin
import Foundation
import SkyPDF

/// 磁盘上的一个文件此刻是哪一个、什么样。改名、挪动都认得出来，内容被换过也看得出来。
struct PDFFileStamp: Equatable, Sendable {
    let device: Int32, number: UInt64
    let size, modified: Int64

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        self.init(info)
    }

    /// 打开着的那个文件，不管它现在叫什么、还在不在原处。
    init?(open file: Int32) {
        var info = stat()
        guard fstat(file, &info) == 0 else { return nil }
        self.init(info)
    }

    private init(_ info: stat) {
        device = info.st_dev
        number = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    }

    func isSameFile(as other: PDFFileStamp?) -> Bool { other.map { $0.device == device && $0.number == number } ?? false }
}

enum PDFExportTargetError: Error, LocalizedError {
    case appeared(String), changed(String), failed(any Error)
    /// 从目标位置换下来的文件放不回去，留在了这些地方。
    case kept(String, [URL])

    var errorDescription: String? {
        switch self {
        case .appeared(let name):
            String(localized: "A file named “\(name)” appeared in that folder during the export, so SkyFolio left it alone. Export again and choose another name.")
        case .changed(let name):
            String(localized: "“\(name)” changed after you chose to replace it, so SkyFolio left it alone. Export again to replace the new version.")
        case .kept(let name, let places):
            String(localized: "SkyFolio couldn’t finish saving “\(name)”. What was there is safe in \(Self.list(places)).")
        case .failed(let error): String(localized: "SkyFolio couldn’t save the exported PDF. \(error.localizedDescription)")
        }
    }

    private static func list(_ places: [URL]) -> String {
        places.map { "“\(($0.path as NSString).abbreviatingWithTildeInPath)”" }.formatted(.list(type: .and))
    }
}

/// 用户在保存面板里确认的位置，连同确认那一刻那里有没有文件、是哪个文件。
/// 导出一份大 PDF 要好一会儿，这期间那里可能冒出别的文件，原 PDF 也可能正好改成这个名字；
/// 用户只同意过当时看到的情形，别的都不能盖。
struct PDFExportTarget: Sendable {
    let url: URL
    private let replacing: PDFFileStamp?
    private let disk: PDFExportDisk

    init(_ url: URL, disk: PDFExportDisk = PDFExportDisk()) {
        self.url = url
        self.disk = disk
        replacing = PDFFileStamp(url)
    }

    /// `source` 是原 PDF 现在的地址；`bytes` 是打开时读进来的内容，`stamp` 是当时磁盘上的哪个文件：
    /// 刚改名、通知还没到时地址对不上，只有后两样认得出来。
    func write(_ data: Data, source: URL, bytes: Data?, stamp: PDFFileStamp?) throws {
        var coordination: NSError?
        var result: Result<Void, any Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordination) { target in
            result = Result {
                var kept: [URL] = []
                let placed = Result { try place(data, at: target, source: source, bytes: bytes, stamp: stamp, kept: &kept) }
                // 有文件没能放回去，这件事比为什么没存成要紧。
                if !kept.isEmpty { throw PDFExportTargetError.kept(target.lastPathComponent, kept) }
                try placed.get()
            }
        }
        if let coordination { throw PDFExportTargetError.failed(coordination) }
        do { try result.get() } catch let error as PDFExportTargetError { throw error } catch let error as PDFExportError { throw error } catch {
            throw PDFExportTargetError.failed(error)
        }
    }

    /// 规矩只有一条：删掉的只能是自己写的那份，或者用户同意替换的那个文件。别的程序随时可能动那里的文件，
    /// 所以从不在那里删：先挪进自己的文件夹，看清楚是哪个再删。对不上就放回去，放不回去就留着，记进 `kept` 告诉用户。
    private func place(_ data: Data, at target: URL, source: URL, bytes: Data?, stamp: PDFFileStamp?, kept: inout [URL]) throws {
        func isSource(_ url: URL) -> Bool {
            PDFExporter.isSource(url, source: source, bytes: bytes) || (PDFFileStamp(url)?.isSameFile(as: stamp) ?? false)
        }
        func isAgreed(_ url: URL) -> Bool { PDFFileStamp(url) == replacing && !isSource(url) }
        func refusal(_ url: URL) -> any Error {
            isSource(url) ? PDFExportError.wouldReplaceSource : PDFExportTargetError.changed(target.lastPathComponent)
        }
        let now = PDFFileStamp(target)
        guard !isSource(target) else { throw PDFExportError.wouldReplaceSource }
        // 确认时有、现在没了，就当新文件。
        if replacing != nil, now != nil, now != replacing { throw PDFExportTargetError.changed(target.lastPathComponent) }

        let isNew = replacing == nil || now == nil
        let folder = target.deletingLastPathComponent().appendingPathComponent(".skyfolio-\(UUID().uuidString)", isDirectory: true)
        let fresh = folder.appendingPathComponent(target.lastPathComponent)
        func makeFolder() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // 空的才删得掉：里面要是还留着别人的文件，这一步什么都不做。
        defer { rmdir(folder.path) }
        var ours: PDFFileStamp?
        func discardOurs() { if ours != nil, PDFFileStamp(fresh) == ours { _ = disk.remove(fresh) } }
        func putBack(_ file: URL) { if disk.moveIfFree(file, to: target) != 0 { kept.append(keep(file, from: target)) } }

        /// 那里没有文件：只新建，已经有了就不写。
        func add() throws {
            var code = ours == nil ? ENOTSUP : disk.moveIfFree(fresh, to: target)
            if PDFExportDisk.isUnsupported(code) {
                // 直接在那里新建。临时的那份先删，免得同时占两份地方。
                discardOurs()
                let written = disk.write(data, toNew: target)
                code = written.code
                if let unfinished = written.unfinished, (try? makeFolder()) != nil {
                    let scrap = folder.appendingPathComponent("Unfinished \(target.lastPathComponent)")
                    if disk.move(target, intoOwnFolder: scrap) == 0 {
                        if PDFFileStamp(scrap) == unfinished { _ = disk.remove(scrap) } else { putBack(scrap) }
                    }
                }
            }
            if code == EEXIST { throw isSource(target) ? PDFExportError.wouldReplaceSource : PDFExportTargetError.appeared(target.lastPathComponent) }
            try expect(code)
        }
        // 不支持独占改名的磁盘上存新文件：直接写到位，不先写一份临时的，U 盘上慢。
        if isNew, !disk.canMoveIfFree(in: target.deletingLastPathComponent()) { return try add() }

        // 先在同一个文件夹里写好：放得下、写得进，才去动用户的文件。
        try makeFolder()
        let written = disk.write(data, toNew: fresh)
        if written.unfinished != nil { _ = disk.remove(fresh) }
        try expect(written.code)
        ours = PDFFileStamp(fresh)
        defer { discardOurs() }
        if isNew { return try add() }

        // 对换：那里的文件到了 fresh，看清楚是哪个再说。
        let code = disk.swap(fresh, target)
        if code == 0 {
            if isAgreed(fresh) { _ = disk.remove(fresh); return }
            let reason = refusal(fresh)
            if disk.swap(fresh, target) == 0 {
                // 换回来的该是自己写的那份。不是，就是刚才又有程序往那里存了一份。
                if PDFFileStamp(fresh) != ours { kept.append(keep(fresh, from: target)) }
            } else {
                // 自己写的那份被别的程序挪走了，那里空着：直接放回去。
                putBack(fresh)
            }
            throw reason
        }
        if code == ENOENT { return try add() }
        guard PDFExportDisk.isUnsupported(code) else { return try expect(code) }

        // 不能对换的磁盘：先把那里的文件挪开，核对过，新的放好了才删。
        let aside = folder.appendingPathComponent("Replaced \(target.lastPathComponent)")
        let moved = disk.move(target, intoOwnFolder: aside)
        if moved == ENOENT { return try add() }
        try expect(moved)
        guard isAgreed(aside) else {
            let reason = refusal(aside)
            putBack(aside)
            throw reason
        }
        do { try add() } catch {
            putBack(aside)
            throw error
        }
        if isAgreed(aside) { _ = disk.remove(aside) } else { kept.append(keep(aside, from: target)) }
    }

    /// 放不回去的文件挪到旁边一个看得见的新文件夹里，名字不变。连这也不行就留在原地。返回它最后在哪。
    private func keep(_ file: URL, from target: URL) -> URL {
        let parent = target.deletingLastPathComponent(), name = target.lastPathComponent
        let title = String(localized: "\(target.deletingPathExtension().lastPathComponent) (Kept)")
        for number in 1...99 {
            let folder = parent.appendingPathComponent(number == 1 ? title : "\(title) \(number)", isDirectory: true)
            let code = disk.makeFolder(folder)
            if code == EEXIST { continue }
            guard code == 0 else { break }
            let place = folder.appendingPathComponent(name)
            if disk.move(file, intoOwnFolder: place) == 0 { return place }
            rmdir(folder.path)
            break
        }
        return file
    }

    private func expect(_ code: Int32) throws {
        if code != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
    }
}
