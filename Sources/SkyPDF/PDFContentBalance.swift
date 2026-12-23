import CoreGraphics

/// 一页的内容流画完以后，有哪些没收好的：存了没还的图形状态、没结束的文字、标记和路径。后面要接着画的话，得先替它收好，
/// 不然它改过的坐标、裁剪、颜色都会带到标注上。
struct PDFContentBalance {
    private var states = 0
    private var marks = 0
    private var isInText = false
    private var hasPath = false
    private var returnedTooMany = false

    /// 接在原内容后面的收尾，原内容前面配的是一个 q。返回 nil 是收不了：还的比存的多，前面加的 q 会被它提前还掉，
    /// 原来的画面反而变了；或者内容流读不通。
    static func closing(_ page: CGPDFPage) -> String? {
        var balance = PDFContentBalance()
        guard let table = CGPDFOperatorTableCreate() else { return nil }
        defer { CGPDFOperatorTableRelease(table) }
        for (name, callback) in callbacks { CGPDFOperatorTableSetCallback(table, name, callback) }
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        let isRead = withUnsafeMutablePointer(to: &balance) { pointer in
            let scanner = CGPDFScannerCreate(stream, table, pointer)
            defer { CGPDFScannerRelease(scanner) }
            return CGPDFScannerScan(scanner)
        }
        guard isRead, !balance.returnedTooMany else { return nil }
        return (balance.hasPath ? "n " : "") + (balance.isInText ? "ET " : "") + String(repeating: "EMC ", count: balance.marks)
            + String(repeating: "Q ", count: balance.states + 1)
    }

    private static let callbacks: [(String, CGPDFOperatorCallback)] = {
        var all: [(String, CGPDFOperatorCallback)] = [
            ("q", { _, info in change(info) { $0.states += 1 } }),
            ("Q", { _, info in change(info) { if $0.states > 0 { $0.states -= 1 } else { $0.returnedTooMany = true } } }),
            ("BT", { _, info in change(info) { $0.isInText = true } }), ("ET", { _, info in change(info) { $0.isInText = false } }),
            ("BMC", { _, info in change(info) { $0.marks += 1 } }), ("BDC", { _, info in change(info) { $0.marks += 1 } }),
            ("EMC", { _, info in change(info) { $0.marks = max(0, $0.marks - 1) } })
        ]
        for name in ["m", "re"] { all.append((name, { _, info in change(info) { $0.hasPath = true } })) }
        for name in ["S", "s", "f", "F", "f*", "B", "B*", "b", "b*", "n"] { all.append((name, { _, info in change(info) { $0.hasPath = false } })) }
        return all
    }()

    private static func change(_ info: UnsafeMutableRawPointer?, _ body: (inout PDFContentBalance) -> Void) {
        guard let info else { return }
        body(&info.assumingMemoryBound(to: PDFContentBalance.self).pointee)
    }
}
