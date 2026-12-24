import Foundation
import SkyDocs
import SkySheetMCPKit

/// 分发时要带的第三方许可（设计第 7 条）：App 里显示的那份和 `ThirdParty/` 里的原文件一字不差，一个项目都不漏。
@MainActor
func thirdPartyNoticeChecks() {
    group("third-party notices match ThirdParty/") {
        let folder = repositoryRoot.appendingPathComponent("ThirdParty")
        let projects = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
            .map(\.lastPathComponent).sorted()
        checkEqual(ThirdPartyNotice.all.map(\.name).sorted(), projects, "every project in ThirdParty is listed")
        for notice in ThirdPartyNotice.all {
            let original = try String(contentsOf: folder.appendingPathComponent("\(notice.name)/LICENSE"), encoding: .utf8)
            check(notice.license == original.trimmingCharacters(in: .whitespacesAndNewlines),
                  "\(notice.name): the license shown in the app is the original text")
            check(!notice.use.isEmpty, "\(notice.name): says what it is for")
        }
    }
}

/// 小程序读 stdin 的那一层：单行有上限，超长的丢掉、后面的照读。
@MainActor
func boundedLineReaderChecks() {
    func lines(_ text: String, limit: Int) throws -> [BoundedLineReader.Line] {
        let file = try makeTemporaryDirectory().appendingPathComponent("input")
        try Data(text.utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var reader = BoundedLineReader(descriptor: handle.fileDescriptor, limit: limit)
        var result: [BoundedLineReader.Line] = []
        while let line = reader.next() { result.append(line) }
        return result
    }
    func line(_ text: String) -> BoundedLineReader.Line { .line(Data(text.utf8)) }

    group("bounded lines") {
        checkEqual(try lines("a\nbc\n\nd", limit: 8), [line("a"), line("bc"), line(""), line("d")], "the last line needs no newline")
        checkEqual(try lines("", limit: 8), [], "nothing")
        checkEqual(try lines("12345678\n123456789\nok\n", limit: 8), [line("12345678"), .tooLong, line("ok")], "at and over the limit")
        checkEqual(try lines("123456789", limit: 8), [.tooLong], "an endless line without a newline")
        // 跨过读取块（64 KB）的长行：上限以内一个字节不少，超过的只占一个读取块，不会越攒越多。
        let long = String(repeating: "x", count: 200_000)
        checkEqual(try lines(long + "\nnext\n", limit: 200_000), [line(long), line("next")], "a long line across chunks")
        checkEqual(try lines(long + "\nnext\n", limit: 100_000), [.tooLong, line("next")], "skipped across chunks")
    }
}
