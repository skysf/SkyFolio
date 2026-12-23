import Foundation
import PDFKit
import SkyPDF

/// 坏文件能让读的人花多少时间和内存，和点了取消以后多久停下。几 KB 的文件，每一处都没超过那一处的上限，加起来也可能没完没了。
@MainActor
func pdfLimitChecks() {
    for name in ["pdfDeepStreams", "pdfRepeatedSections", "pdfRepeatedPages", "pdfRepeatedSpace", "pdfLoopingActions"] { boundedCheck(name) }

    group("pdf limits: long lists are refused before they fill the memory") {
        // 六十 MB 的页树，把同一页列一千万次；和一千万个各不相同、都不存在的页。逐项读成一个列表就要一个多 GB。
        for (name, kids) in [("the same page ten million times", Data(repeating: "5 0 R ", count: 10_000_000)), ("a long list of empty lists", Data(repeating: "[ ] ", count: 10_000_000))] {
            var pdf = RawPDF()
            let node = pdf.reservePages(1)[0]
            pdf.set(node, Data("<< /Type /Pages /Count 1 /Kids [".utf8) + kids + Data("] >>".utf8))
            let data = pdf.finish(), before = memory(), start = Date()
            let (isRead, most) = watchingMemory { PDFObjectReader(data)?.pages() != nil }, seconds = Date().timeIntervalSince(start)
            check(!isRead, "\(name): refused")
            check(most - before < 250_000_000, "\(name): took \((most - before) / 1_000_000) MB")
            check(seconds < 25, "\(name): took \(seconds) s")
        }
        // 字典也一样：几百万个键。
        var pdf = RawPDF()
        let page = pdf.reservePages(1)[0]
        var keys = Data("<< /Type /Page /MediaBox [0 0 9 9] ".utf8)
        for index in 0..<3_000_000 { keys += Data("/k\(index) 0 ".utf8) }
        pdf.set(page, keys + Data(">>".utf8))
        let data = pdf.finish(), before = memory(), (isRead, most) = watchingMemory { PDFObjectReader(data)?.pages() != nil }
        check(!isRead && most - before < 500_000_000, "three million keys: took \((most - before) / 1_000_000) MB")
    }

    group("pdf limits: one stream shared by hundreds of marked pages is only paid for once") {
        var pdf = RawPDF()
        let pages = pdf.reservePages(600), shared = pdf.stream(Data(repeating: UInt8(ascii: " "), count: 1 << 20))
        for page in pages { pdf.set(page, "<< /Type /Page /Parent \(pdf.pageTree) 0 R /MediaBox [0 0 99 99] /Contents \(shared) 0 R >>") }
        guard let reader = PDFObjectReader(pdf.finish()), let found = reader.pages() else { return fail("test setup") }
        checkEqual(found.count { PDFSyntax.Reference($0.dictionary["Contents"]).map(reader.isStream) == true }, 600, "every page's content is accepted")
        check(!reader.isStream(found[0].reference), "a page is not a stream")
        check(reader.dictionary(of: found[599].reference) != nil, "and there is budget left for the rest")
    }

    group("pdf limits: thousands of large xref sections are given up on") {
        // 每一段登记一百万个空号，压缩后只有 1 KB 多；两百段加起来是两亿条。
        var file = RawPDF.FileWriter()
        _ = file.object(1, Data("<< /Type /Catalog /Pages 2 0 R >>".utf8))
        let rows = zlib(Data(count: 3_000_000))
        var previous = ""
        for index in 0..<200 {
            let own = file.output.count
            _ = file.object(10 + index, Data("<< /Type /XRef /Root 1 0 R /Size 1000000 /W [1 1 1] /Filter /FlateDecode /Length \(rows.count) \(previous) >>\nstream\n".utf8)
                + rows + Data("\nendstream".utf8))
            previous = "/Prev \(own)"
            if index == 199 { file.end(at: own) }
        }
        check(file.output.count < 1_000_000, "test setup: \(file.output.count) bytes")
        let start = Date()
        check(PDFObjectReader(file.output) == nil, "refused")
        check(Date().timeIntervalSince(start) < 30, "took \(Date().timeIntervalSince(start)) s")
    }

    group("pdf limits: cancelling stops the reader in the middle of its work") {
        // 解开是 60 MB、要一行一行还原的数据流；和一份有三百万条的 xref。调试版都要读好几秒。
        var pdf = RawPDF()
        let page = pdf.reservePages(1), rows = pdf.stream(zlib(Data(count: 60 * 1024 * 1024)), "/Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 7 >>")
        pdf.page(page[0], "/MediaBox [0 0 9 9]", content: "")
        let stream = pdf.finish()
        var file = RawPDF.FileWriter()
        _ = file.object(1, Data("<< /Type /Catalog /Pages 2 0 R >>".utf8))
        let table = file.output.count
        file.append("xref\n0 3000000\n")
        file.append(String(repeating: "0000000000 65535 f \n", count: 3_000_000))
        file.append("trailer\n<< /Size 3000000 /Root 1 0 R >>\n")
        file.end(at: table)
        let entries = file.output
        let jobs: [(String, @Sendable () -> Void)] = [
            ("unpacking", { _ = PDFObjectReader(stream)?.decoded(PDFSyntax.Reference(number: rows)) }), ("xref", { _ = PDFObjectReader(entries) })
        ]
        for (name, job) in jobs {
            let seconds = cancelled(after: 0.2) { job(); try Task.checkCancellation() }.seconds
            check(seconds < 3, "\(name): stopped \(seconds) s later")
        }
    }
}

/// 在后台跑一件事，过一会儿取消。返回取消以后多久停下，和它抛了什么。
@MainActor
func cancelled(after delay: Double, _ job: @escaping @Sendable () throws -> Void) -> (seconds: Double, error: Error?) {
    let done = DispatchSemaphore(value: 0), outcome = Outcome()
    let task = Task.detached {
        do { try job() } catch { outcome.error = error }
        outcome.end = Date()
        done.signal()
    }
    Thread.sleep(forTimeInterval: delay)
    let start = Date()
    task.cancel()
    guard done.wait(timeout: .now() + 60) == .success else { return (.infinity, nil) }
    return (max(0, outcome.end.timeIntervalSince(start)), outcome.error)
}

/// 只在后台写，等信号量以后才读。
private final class Outcome: @unchecked Sendable {
    var error: Error?
    var end = Date()
}

// MARK: - 会崩、会没完没了的，放在子进程里

/// 五千个对象流，每一个的长度都写在下一个里面。后台线程的栈只有 512 KB。
@MainActor
func pdfDeepStreamsChecks() {
    let data = chainedStreams(5_000)
    checkEqual(cancelledNever { PDFObjectReader(data)?.pages()?.count }, nil, "a chain of 5,000 object streams")
    // 长度写在另一个对象流里不合规范，但不是坏心：短的照样读。
    checkEqual(cancelledNever { PDFObjectReader(chainedStreams(3))?.pages()?.count }, 1, "a chain of three")
}

/// 四千段增量更新，个个指着同一段登记了十万条的 xref 流。
@MainActor
func pdfRepeatedSectionsChecks() {
    var pdf = RawPDF()
    let page = pdf.reservePages(1)
    pdf.page(page[0], "/MediaBox [0 0 9 9]", content: "")
    var file = RawPDF.FileWriter()
    let (root, _) = pdf.close()
    let places = pdf.objects.enumerated().map { (number: $0.offset + 1, place: file.object($0.offset + 1, $0.element)) }
    let rows = zlib(Data(count: 297_000)), extra = file.output.count
    _ = file.object(90_000, Data("<< /Type /XRef /Size 100000 /Index [1000 99000] /W [1 1 1] /Filter /FlateDecode /Length \(rows.count) >>\nstream\n".utf8) + rows + Data("\nendstream".utf8))
    var previous = file.table(places, size: 100_000, "/Root \(root) 0 R")
    for _ in 0..<4_000 { previous = file.table([], size: 100_000, "/Root \(root) 0 R /XRefStm \(extra) /Prev \(previous)") }
    checkEqual(PDFObjectReader(file.output)?.pages()?.count, 1, "read once, and the file is still readable")
}

/// 页树把同一页列了两万次，这一页的字典里直接写着 200 KB 的资源：每次都重新读一遍就是 4 GB。
@MainActor
func pdfRepeatedPagesChecks() {
    var pdf = RawPDF()
    let node = pdf.reservePages(1), leaf = pdf.add()
    pdf.set(node[0], "<< /Type /Pages /Parent \(pdf.pageTree) 0 R /Count 20000 /Kids [\(String(repeating: "\(leaf) 0 R ", count: 20_000))] >>")
    pdf.set(leaf, "<< /Type /Page /Parent \(node[0]) 0 R /MediaBox [0 0 9 9] /Resources << /Filler (\(String(repeating: "harbor ", count: 28_000))) >> >>")
    let reader = PDFObjectReader(pdf.finish())
    check(reader != nil, "test setup: the file itself is readable")
    check(reader?.pages() == nil, "the same page twice is refused")
}

/// 二十万条 xref 都指到同一大片空白的开头：每一条都把空白走一遍的话，就是 6 千亿步。
@MainActor
func pdfRepeatedSpaceChecks() {
    var file = RawPDF.FileWriter()
    _ = file.object(1, Data("<< /Type /Catalog /Pages 2 0 R >>".utf8))
    let space = file.output.count
    file.append(String(repeating: " ", count: 3_000_000))
    let table = file.output.count
    file.append("xref\n0 200000\n0000000000 65535 f \n" + String(repeating: String(format: "%010d 00000 n \n", space), count: 199_999))
    file.append("trailer\n<< /Size 200000 /Root 1 0 R >>\n")
    file.end(at: table)
    check(PDFObjectReader(file.output) == nil, "refused")
}

/// 链接的动作后面接着一个没写种类、又指回自己的动作；还有两个互相指着的。都要很快停下，照样导得出来。
/// 接成一列（/Next [ ]）又绕回来的不在这里：PDFKit 一读那一页的注释就会崩，打开时就轮不到导出了（2026-12-24 实测）。
@MainActor
func pdfLoopingActionsChecks() {
    for (name, first, second) in [("pointing at itself", "/A << /S /URI /URI (https://example.com) /Next SELF >>", "<< /Next SELF >>"), ("two in a ring", "/A OTHER", "<< /Next SELF >>"),
                                  ("one that does something, pointing back", "/A SELF", "<< /S /Named /N /NextPage /Next SELF >>")] {
        var pdf = RawPDF()
        let pages = pdf.reservePages(2), own = pdf.add(), other = pdf.add("<< /Next \(own) 0 R >>")
        func filled(_ text: String) -> String { text.replacingOccurrences(of: "SELF", with: "\(own) 0 R").replacingOccurrences(of: "OTHER", with: "\(other) 0 R") }
        pdf.set(own, name == "two in a ring" ? "<< /Next \(other) 0 R >>" : filled(second))
        let link = pdf.add("<< /Type /Annot /Subtype /Link /Rect [10 10 60 30] /Border [0 0 0] \(filled(first)) >>")
        pdf.page(pages[0], "/MediaBox [0 0 300 300]", content: "", annotations: [link])
        pdf.page(pages[1], "/MediaBox [0 0 300 300]", content: "")
        let source = pdf.finish()
        for marks in [[], [textMarkup(0, "Ink", x: 20, y: 20, width: 60)]] {
            do { checkEqual(try PDFSource.open(PDFExporter.export(source, markups: marks, pages: [0])).pageCount, 1, "\(name), \(marks.count) marked") } catch { fail("\(name): \(error)") }
        }
    }
}

/// 在后台线程上跑完，返回结果。
@MainActor
private func cancelledNever<T: Sendable>(_ job: @escaping @Sendable () -> T) -> T {
    let done = DispatchSemaphore(value: 0), result = Box<T>()
    Task.detached { result.value = job(); done.signal() }
    done.wait()
    return result.value!
}

private final class Box<T>: @unchecked Sendable { var value: T? }

/// 页面在第一个对象流里；每个对象流的长度都在下一个里，最后一个直接写。
private func chainedStreams(_ count: Int) -> Data {
    var file = RawPDF.FileWriter(), places: [(number: Int, place: RawPDF.Place)] = []
    for (number, body) in [(1, "<< /Type /Catalog /Pages 2 0 R >>"), (2, "<< /Type /Pages /Count 1 /Kids [3 0 R] >>")] { places.append((number, file.object(number, Data(body.utf8)))) }
    let bodies = (0..<count).map { index -> Data in
        // 第一个装着页面，后面的各装前一个的长度。长度先按同样宽度占位。
        let number = index == 0 ? 3 : 10_000 + index - 1, body = index == 0 ? "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 9 9] >>" : "LENGTH"
        return Data("\(number) 0 \(body)".utf8)
    }
    // 每个对象流里的内容一样长，长度就都一样，只有第一个不同。
    let first = bodies[0].count, other = Data("10000 0 0000".utf8).count
    for index in 0..<count {
        let number = 20_000 + index, isLast = index == count - 1
        let content = index == 0 ? bodies[0] : Data("\(10_000 + index - 1) 0 \(String(format: "%04d", index == 1 ? first : other))".utf8)
        let head = index == 0 ? 4 : 8
        let length = isLast ? "\(content.count)" : "\(10_000 + index) 0 R"
        places.append((number, file.object(number, Data("<< /Type /ObjStm /N 1 /First \(head) /Length \(length) >>\nstream\n".utf8) + content + Data("\nendstream".utf8))))
        places.append((index == 0 ? 3 : 10_000 + index - 1, .packed(number, 0)))
    }
    file.stream(places, number: 40_000, "/Root 1 0 R")
    return file.output
}

private extension Data {
    /// 同一段字节重复很多遍。先攒一大块再接，快得多。
    init(repeating text: String, count: Int) {
        let block = Data(String(repeating: text, count: 1_000).utf8)
        self.init(capacity: text.utf8.count * count)
        for _ in 0..<(count / 1_000) { self += block }
    }
}
