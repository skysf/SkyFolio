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
        device = info.st_dev
        number = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    }

    func isSameFile(as other: PDFFileStamp?) -> Bool { other.map { $0.device == device && $0.number == number } ?? false }
}

enum PDFExportTargetError: Error, LocalizedError {
    case appeared(String), changed(String), failed(any Error)

    var errorDescription: String? {
        switch self {
        case .appeared(let name):
            String(localized: "A file named “\(name)” appeared in that folder during the export, so SkyFolio left it alone. Export again and choose another name.")
        case .changed(let name):
            String(localized: "“\(name)” changed after you chose to replace it, so SkyFolio left it alone. Export again to replace the new version.")
        case .failed(let error): String(localized: "SkyFolio couldn’t save the exported PDF. \(error.localizedDescription)")
        }
    }
}

/// 用户在保存面板里确认的位置，连同确认那一刻那里有没有文件、是哪个文件。
/// 导出一份大 PDF 要好一会儿，这期间那里可能冒出别的文件，原 PDF 也可能正好改成这个名字；
/// 用户只同意过当时看到的情形，别的都不能盖。
struct PDFExportTarget: Sendable {
    let url: URL
    private let replacing: PDFFileStamp?

    init(_ url: URL) {
        self.url = url
        replacing = PDFFileStamp(url)
    }

    /// `source` 是原 PDF 现在的地址；`bytes` 是打开时读进来的内容，`stamp` 是当时磁盘上的哪个文件：
    /// 刚改名、通知还没到时地址对不上，只有后两样认得出来。判断和写入是文件系统的同一步，中间插不进别的程序。
    func write(_ data: Data, source: URL, bytes: Data?, stamp: PDFFileStamp?) throws {
        var coordination: NSError?
        var result: Result<Void, any Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordination) { target in
            result = Result { try place(data, at: target, source: source, bytes: bytes, stamp: stamp) }
        }
        if let coordination { throw PDFExportTargetError.failed(coordination) }
        do { try result.get() } catch let error as PDFExportTargetError { throw error } catch let error as PDFExportError { throw error } catch {
            throw PDFExportTargetError.failed(error)
        }
    }

    private func place(_ data: Data, at target: URL, source: URL, bytes: Data?, stamp: PDFFileStamp?) throws {
        func isSource(_ url: URL) -> Bool {
            PDFExporter.isSource(url, source: source, bytes: bytes) || (PDFFileStamp(url)?.isSameFile(as: stamp) ?? false)
        }
        guard !isSource(target) else { throw PDFExportError.wouldReplaceSource }
        // 临时文件放在同一个文件夹里，才能一步换上去。
        let folder = target.deletingLastPathComponent().appendingPathComponent(".skyfolio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let fresh = folder.appendingPathComponent(target.lastPathComponent)
        try data.write(to: fresh)

        if let replacing {
            // 对换：旧文件换到临时文件夹里，看清楚确实是用户同意替换的那个，才跟着临时文件夹一起删掉；不是就换回去。
            switch Self.rename(fresh, target, UInt32(RENAME_SWAP)) {
            case 0:
                if isSource(fresh) || PDFFileStamp(fresh) != replacing {
                    let original = isSource(fresh)
                    guard Self.rename(fresh, target, UInt32(RENAME_SWAP)) == 0 else { throw posix(errno) }
                    throw original ? PDFExportError.wouldReplaceSource : PDFExportTargetError.changed(target.lastPathComponent)
                }
            case ENOENT: try add(fresh, target, isSource)
            case ENOTSUP, EINVAL:
                // 有的网络盘、U 盘不支持对换，只能尽量晚地再看一眼。
                guard PDFFileStamp(target) == replacing else { throw PDFExportTargetError.changed(target.lastPathComponent) }
                guard Darwin.rename(fresh.path, target.path) == 0 else { throw posix(errno) }
            case let code: throw posix(code)
            }
        } else {
            try add(fresh, target, isSource)
        }
    }

    /// 那里确认时没有文件：只新建，已经有了就不写。
    private func add(_ fresh: URL, _ target: URL, _ isSource: (URL) -> Bool) throws {
        var code = Self.rename(fresh, target, UInt32(RENAME_EXCL))
        if code == ENOTSUP || code == EINVAL {
            code = PDFFileStamp(target) != nil ? EEXIST : Darwin.rename(fresh.path, target.path) == 0 ? 0 : errno
        }
        if code == EEXIST { throw isSource(target) ? PDFExportError.wouldReplaceSource : PDFExportTargetError.appeared(target.lastPathComponent) }
        if code != 0 { throw posix(code) }
    }

    private static func rename(_ from: URL, _ to: URL, _ flags: UInt32) -> Int32 {
        renamex_np(from.path, to.path, flags) == 0 ? 0 : errno
    }

    private func posix(_ code: Int32) -> any Error { NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
}
