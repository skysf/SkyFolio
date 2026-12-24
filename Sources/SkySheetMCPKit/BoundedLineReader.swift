import Darwin
import Foundation

/// 从一个描述符里一行一行读，单行有上限。标准库的 `readLine` 没有上限：对面一直不换行，内存就一直涨。
/// 超长的那一行整行丢掉、报一次 `tooLong`，后面的行照常读。
public struct BoundedLineReader {
    public enum Line: Equatable, Sendable {
        case line(Data)
        case tooLong
    }

    private let descriptor: Int32
    private let limit: Int
    /// 读进来还没交出去的字节，`start` 之前的已经交过。
    private var buffer = Data()
    private var start = 0
    /// 正在丢一行超长的：丢到换行为止。
    private var skipping = false
    private var ended = false

    /// 上限和小程序到 App 的那条通道一样（`MCPUnixSocket.readLine`）：过得了这里的，那边也收得下。
    public init(descriptor: Int32, limit: Int = 64 << 20) {
        self.descriptor = descriptor
        self.limit = limit
    }

    /// 下一行（不含换行符）；读完了返回 nil。最后一行没有换行也算一行。
    public mutating func next() -> Line? {
        var searched = start
        while true {
            if let newline = buffer[searched...].firstIndex(of: 0x0A) {
                let line = buffer[start..<newline]
                start = newline + 1
                if skipping {
                    skipping = false
                    return .tooLong
                }
                return line.count > limit ? .tooLong : .line(Data(line))
            }
            if ended {
                let rest = buffer[start...]
                buffer = Data()
                start = 0
                if skipping {
                    skipping = false
                    return .tooLong
                }
                return rest.isEmpty ? nil : .line(Data(rest))
            }
            if skipping || buffer.count - start > limit {
                skipping = true
                buffer = Data()
                start = 0
            } else if start > 0 {
                buffer = Data(buffer[start...])
                start = 0
            }
            searched = buffer.count
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            if count <= 0 { ended = true } else { buffer.append(contentsOf: chunk[0..<count]) }
        }
    }
}
