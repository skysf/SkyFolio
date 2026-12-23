import Darwin
import Foundation

/// 两个地址是不是同一个文件。草稿认文件、导出时挡住原 PDF 都用它。
enum PDFFileIdentity {
    /// 软链接都换成真的位置。文件可能已经不在（改名以后），`resolvingSymlinksInPath` 对不在的文件给的写法不一样
    /// （/private/var 和 /var，2026-12-23 实测），同一个地址就对不上了；所以从还在的那一级上层目录开始认。
    static func realPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL, missing: [String] = []
        while existing.path != "/" {
            if let real = realpath(existing.path, nil) {
                defer { free(real) }
                return ([String(cString: real)] + missing).joined(separator: "/")
            }
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return "/" + missing.joined(separator: "/")
    }

    /// 两边都在就比磁盘上的那个文件：软链接、硬链接、大小写不同的写法都认得出来。有一边不在或者没有权限看，
    /// 只能比路径；不分大小写，因为 Mac 和 iPhone 的磁盘默认就不分，宁可多拦一次。
    static func isSame(_ first: URL, _ second: URL) -> Bool {
        var one = stat(), other = stat()
        if stat(first.path, &one) == 0, stat(second.path, &other) == 0 {
            return one.st_dev == other.st_dev && one.st_ino == other.st_ino
        }
        return realPath(first).caseInsensitiveCompare(realPath(second)) == .orderedSame
    }

    /// 这个地址上的文件内容是不是就是 bytes。先比大小，多半不用读。
    static func holds(_ bytes: Data, at url: URL) -> Bool {
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) == bytes.count else { return false }
        return (try? Data(contentsOf: url, options: .mappedIfSafe)) == bytes
    }
}
