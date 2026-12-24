import Darwin
import Foundation
import SkyDocs
import SkySheetCore
import SkySlides
import SkyWord

/// 创建空白工作簿（`.xlsx`）、Word 文档（`.docx`）或 Markdown 文档（`.md`）。
/// 始终采用独占不覆盖落盘（`NewFile.write` 或基于已核验目录描述符的 `openat(..., O_CREAT | O_EXCL | O_NOFOLLOW)`），绝不覆盖已有文件。
public enum BlankFileCreator {
    /// 规范化用户输入的文件名并补上对应扩展名；非法文件名抛出 `WorkspaceError.invalidName`。
    public static func normalizedFileName(_ raw: String, kind: CreatableFileKind) throws -> String {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = base.isEmpty ? kind.defaultBaseName : base
        let clean = try WorkspaceStore.validateSingleComponent(candidate)
        let ext = "." + kind.fileExtension
        if clean.lowercased().hasSuffix(ext) { return clean }
        if kind == .markdown, clean.lowercased().hasSuffix(".markdown") { return clean }
        return clean + ext
    }

    /// 在指定目录新建空白文件；目标已存在时拒绝写入。
    /// `aiAuthor` 非空时（AI 通过 MCP 新建工作簿），首张表标为 AI 可编辑表，方便 AI 紧接着写入分析内容。
    @discardableResult
    public static func create(kind: CreatableFileKind, named rawName: String, in directory: URL,
                              initialMarkdown: String? = nil, aiAuthor: AIAuthorship? = nil,
                              now: Date = Date()) throws -> URL {
        let fileName = try normalizedFileName(rawName, kind: kind)
        let payload = try buildPayload(kind: kind, fileName: fileName, initialMarkdown: initialMarkdown,
                                       aiAuthor: aiAuthor, now: now)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(fileName)
        try writeNonOverwriting(payload, to: target)
        return target
    }

    public struct CreatedFile: Sendable {
        public let url: URL
        public let identity: FileSystemIdentity

        public init(url: URL, identity: FileSystemIdentity) {
            self.url = url
            self.identity = identity
        }
    }

    /// 在已核验且打开的目录文件描述符内原子创建新文件，并返回实际新建文件的真实 `(device, inode)` 身份。
    @discardableResult
    public static func createVerified(kind: CreatableFileKind, named rawName: String,
                                      inDirectoryFD dirFD: Int32, directoryURL: URL,
                                      initialMarkdown: String? = nil, aiAuthor: AIAuthorship? = nil,
                                      now: Date = Date()) throws -> CreatedFile {
        let fileName = try normalizedFileName(rawName, kind: kind)
        let payload = try buildPayload(kind: kind, fileName: fileName, initialMarkdown: initialMarkdown,
                                       aiAuthor: aiAuthor, now: now)
        let target = directoryURL.appendingPathComponent(fileName)
        let identity = try writeNonOverwriting(payload, named: fileName, inDirectoryFD: dirFD, targetURL: target)
        return CreatedFile(url: target, identity: identity)
    }

    /// 在已核验且打开的目录文件描述符内原子创建新文件，避免校验后目录被替换或插入符号链接。
    @discardableResult
    public static func create(kind: CreatableFileKind, named rawName: String,
                              inDirectoryFD dirFD: Int32, directoryURL: URL,
                              initialMarkdown: String? = nil, aiAuthor: AIAuthorship? = nil,
                              now: Date = Date()) throws -> URL {
        try createVerified(kind: kind, named: rawName, inDirectoryFD: dirFD, directoryURL: directoryURL,
                           initialMarkdown: initialMarkdown, aiAuthor: aiAuthor, now: now).url
    }

    /// 交互界面点击「新建」时，若同名文件已存在自动顺延 ` 2`、` 3`，减少用户手动改名步骤。
    @discardableResult
    public static func createUnique(kind: CreatableFileKind, baseName: String, in directory: URL,
                                    initialMarkdown: String? = nil, now: Date = Date()) throws -> URL {
        let first = try normalizedFileName(baseName, kind: kind)
        let stem = (first as NSString).deletingPathExtension
        let ext = (first as NSString).pathExtension
        var attempt = first
        var index = 2
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(attempt).path) {
            attempt = "\(stem) \(index).\(ext)"
            index += 1
        }
        return try create(kind: kind, named: attempt, in: directory, initialMarkdown: initialMarkdown, now: now)
    }

    private static func buildPayload(kind: CreatableFileKind, fileName: String,
                                     initialMarkdown: String?, aiAuthor: AIAuthorship?, now: Date) throws -> Data {
        switch kind {
        case .xlsx:
            let role: SheetRole = aiAuthor.map { .ai($0) } ?? .original
            var sheet = Sheet(id: 1, name: "Sheet1", role: role)
            if aiAuthor != nil { sheet.tabColor = AIAuthorship.defaultTabColor }
            let workbook = Workbook(sheets: [sheet])
            let result = try XLSXWriter.write(workbook, source: nil, baseline: nil, now: now)
            return result.data
        case .word:
            return try BlankWordDocument.data(markdown: initialMarkdown)
        case .slides:
            return try BlankPresentation.data(markdown: initialMarkdown ?? "")
        case .markdown:
            let title = (fileName as NSString).deletingPathExtension
            let text = initialMarkdown ?? "# \(title)\n\n"
            return Data(text.utf8)
        }
    }

    private static func writeNonOverwriting(_ data: Data, to url: URL) throws {
        do {
            try NewFile.write(data, to: url)
        } catch is NewFile.AlreadyExists {
            throw WorkspaceError.alreadyExists(url.path)
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                offset += written
            }
        }
    }

    private static func identityOfFD(_ fd: Int32) throws -> FileSystemIdentity {
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return FileSystemIdentity(
            device: UInt64(bitPattern: Int64(st.st_dev)),
            inode: UInt64(st.st_ino)
        )
    }

    /// 在已核验目录 fd 内先写独立临时文件，再通过 `linkat` 不覆盖发布到目标名并清理临时文件；
    /// 即使写入中途失败，也绝不会误删由其他进程创建或替换的同名文件。
    private static func writeNonOverwriting(_ data: Data, named fileName: String,
                                            inDirectoryFD dirFD: Int32, targetURL: URL) throws -> FileSystemIdentity {
        // 先快速预检目标是否已存在，避免无谓写临时文件。
        var existing = stat()
        if fstatat(dirFD, fileName, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            throw WorkspaceError.alreadyExists(targetURL.path)
        }

        let tempName = ".skyfolio-new-\(UUID().uuidString).tmp"
        let fd = openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { _ = unlinkat(dirFD, tempName, 0) }

        let identity: FileSystemIdentity
        do {
            defer { close(fd) }
            try writeAll(data, to: fd)
            identity = try identityOfFD(fd)
        }

        // linkat 原子发布且绝不覆盖已有目录项或软链；已存在时返回 EEXIST。
        if linkat(dirFD, tempName, dirFD, fileName, 0) == 0 {
            return identity
        }
        let err = errno
        if err == EEXIST { throw WorkspaceError.alreadyExists(targetURL.path) }
        if err == ELOOP { throw WorkspaceError.outsideProject }
        // FAT32 / exFAT 等不支持硬链接的卷，回退到 O_EXCL 直接建文件并在失败时仅清理同 inode 文件。
        if err == ENOTSUP || err == EOPNOTSUPP {
            let directFD = openat(dirFD, fileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard directFD >= 0 else {
                let directErr = errno
                if directErr == EEXIST { throw WorkspaceError.alreadyExists(targetURL.path) }
                if directErr == ELOOP { throw WorkspaceError.outsideProject }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(directErr))
            }
            var directIdentity: FileSystemIdentity?
            do {
                defer { close(directFD) }
                let createdID = try identityOfFD(directFD)
                directIdentity = createdID
                try writeAll(data, to: directFD)
                return createdID
            } catch {
                var current = stat()
                if let createdID = directIdentity,
                   fstatat(dirFD, fileName, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   UInt64(bitPattern: Int64(current.st_dev)) == createdID.device,
                   UInt64(current.st_ino) == createdID.inode {
                    _ = unlinkat(dirFD, fileName, 0)
                }
                throw error
            }
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
    }
}
