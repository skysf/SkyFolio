import Darwin
import Foundation

/// 导出时碰磁盘的每一步。单独放，是因为磁盘的脾气不一样（2026-12-24 用磁盘映像逐个试过）：
/// 对换只有 APFS 支持，独占改名多一个 HFS+，exFAT 两样都报「不支持」。FAT 最险：要它对换，它照普通改名做，
/// 把目标盖掉，还回答成功。所以先问这个卷支不支持，不靠错误码猜。
struct PDFExportDisk: Sendable {
    enum Step: Sendable { case rename, create, write, remove, makeFolder }

    /// 自检假装成别的磁盘用。nil 就问系统。
    var swaps: Bool?, excludes: Bool?
    /// 自检用，每一步之前调：可以插进别的程序正好在这时做的事；返回错误码，这一步就当失败。
    var before: @Sendable (Step) -> Int32 = { _ in 0 }

    static func isUnsupported(_ code: Int32) -> Bool { [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL].contains(code) }

    // 下面几个都返回 0 或错误码。

    /// 两个文件一步对换。问不出支不支持就当不支持，另一条路哪种磁盘都走得通。
    func swap(_ one: URL, _ other: URL) -> Int32 {
        let supported = swaps ?? (try? other.deletingLastPathComponent().resourceValues(forKeys: [.volumeSupportsSwapRenamingKey]).volumeSupportsSwapRenaming)
        return supported == true ? rename(one, other, RENAME_SWAP) : ENOTSUP
    }

    func canMoveIfFree(in folder: URL) -> Bool {
        excludes ?? (try? folder.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey]).volumeSupportsExclusiveRenaming) ?? false
    }

    /// 改名到一个空位置，那里有东西就是 EEXIST，什么都不动。
    func moveIfFree(_ from: URL, to: URL) -> Int32 {
        canMoveIfFree(in: to.deletingLastPathComponent()) ? rename(from, to, RENAME_EXCL) : ENOTSUP
    }

    /// 普通改名会盖掉那里的东西，只许往自己刚建的文件夹里挪。
    func move(_ from: URL, intoOwnFolder to: URL) -> Int32 { rename(from, to, 0) }

    private func rename(_ from: URL, _ to: URL, _ flags: Int32) -> Int32 {
        let code = before(.rename)
        guard code == 0 else { return code }
        return renamex_np(from.path, to.path, UInt32(flags)) == 0 ? 0 : errno
    }

    /// 新建一个文件写进去，那里有东西就是 EEXIST。`unfinished` 是写了一半、还留在那里的那份，由调用的人收走。
    /// 别的程序可能在中途换掉它，或者直接往里写：大小和自己写进去的对不上，就是人家的了，不接着写，也不算自己的。
    func write(_ data: Data, toNew url: URL) -> (code: Int32, unfinished: PDFFileStamp?) {
        var code = before(.create)
        guard code == 0 else { return (code, nil) }
        let file = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard file >= 0 else { return (errno, nil) }
        code = before(.write)
        guard PDFFileStamp(open: file)?.size == 0 else { close(file); return (EEXIST, nil) }
        var written = 0
        if code == 0 { (code, written) = Self.fill(file, with: data) }
        // 网络盘、U 盘常常到这一步才说写不进去。有的磁盘没有这一步，那不算错。
        if code == 0, fsync(file) != 0, !Self.isUnsupported(errno) { code = errno }
        let made = PDFFileStamp(open: file)
        if close(file) != 0, code == 0 { code = errno }
        guard let there = PDFFileStamp(url) else { return (code, nil) }
        guard there.isSameFile(as: made), there.size == Int64(written) else { return (code == 0 ? EEXIST : code, nil) }
        return (code, code == 0 ? nil : there)
    }

    private static func fill(_ file: Int32, with data: Data) -> (code: Int32, written: Int) {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let count = Darwin.write(file, bytes.baseAddress! + done, min(bytes.count - done, 1 << 26))
                if count > 0 { done += count } else if count == 0 { return (EIO, done) } else if errno != EINTR { return (errno, done) }
            }
            return (0, done)
        }
    }

    func remove(_ url: URL) -> Int32 {
        let code = before(.remove)
        guard code == 0 else { return code }
        return unlink(url.path) == 0 ? 0 : errno
    }

    /// 建一个新文件夹。哪种磁盘上都是独占的，已经有了就是 EEXIST。
    func makeFolder(_ url: URL) -> Int32 {
        let code = before(.makeFolder)
        guard code == 0 else { return code }
        return mkdir(url.path, 0o755) == 0 ? 0 : errno
    }
}
