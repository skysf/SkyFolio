import Foundation

/// Markdown 的行只认 CR、LF 和 CRLF。预览分块、编辑器滚动和 MCP 编辑用同一套 UTF-16 坐标。
public struct MarkdownLineIndex: Sendable {
    private let starts: [Int]
    private let bodyEnds: [Int]
    public let length: Int

    public init(_ text: String) {
        var starts = [0]
        var ends: [Int] = []
        var count = 0
        var lastWasCR = false
        for unit in text.utf16 {
            if unit == 10, lastWasCR {
                starts[starts.count - 1] = count + 1
            } else if unit == 10 || unit == 13 {
                starts.append(count + 1)
                ends.append(count)
            }
            count += 1
            lastWasCR = unit == 13
        }
        self.starts = starts
        bodyEnds = ends + [count]
        length = count
    }

    public func range(of lines: ClosedRange<Int>, includingEnding: Bool = false) -> NSRange? {
        guard lines.lowerBound > 0, lines.upperBound <= starts.count else { return nil }
        let start = starts[lines.lowerBound - 1]
        let end = includingEnding && lines.upperBound < starts.count ? starts[lines.upperBound] : bodyEnds[lines.upperBound - 1]
        return NSRange(location: start, length: end - start)
    }

    public func line(at offset: Int) -> Int {
        var low = 0
        var high = starts.count
        while low + 1 < high {
            let mid = (low + high) / 2
            if starts[mid] <= offset { low = mid } else { high = mid }
        }
        return low + 1
    }
}
