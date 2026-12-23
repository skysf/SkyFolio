import CoreGraphics
import PDFKit

/// 只导出几页时，留下的页会不会把没选的页也带出去一部分。左右两页扫在一张图里、两页各裁一半的文件就会：PDFKit 重写时
/// 整张图都写进去，裁掉的只是不显示，拿到文件的人把图取出来就看得见（2026-12-24 实测）。去不掉，只能告诉用户。
///
/// 看的是两页共用的图和内容：没选的页上露出来的那一块，在导出的页上有没有被裁掉。两页露出的一样（每页都有的徽标、底图）就不要紧。
/// 只按页面的裁剪框算，内容里自己写的裁剪路径不算。
enum PDFSharedContent {
    /// 露出了哪些东西的哪几块（用那件东西自己的坐标）。几块要分开记：一页可以把同一张图画两遍，只露出两头，中间没露。
    private typealias Shown = [CGPDFStreamRef: [CGRect]]

    static func isCutOff(in map: PDFPageMap) throws -> Bool {
        guard map.kept.count < map.originals.count else { return false }
        var listed: [CGPDFDictionaryRef: Set<CGPDFStreamRef>] = [:]
        /// 一页的内容，和资源里列着的图、表单。很多文件几千页用同一份资源，那一份只看一遍。
        func parts(_ numbers: [Int]) throws -> [Int: (contents: [CGPDFStreamRef], resources: CGPDFDictionaryRef?)] {
            try numbers.reduce(into: [:]) { result, number in
                if number % 64 == 0 { try Task.checkCancellation() }
                guard let page = map.originals[number].pageRef, let dictionary = page.dictionary else { return }
                var resources: CGPDFDictionaryRef?
                if inherited("Resources", from: dictionary, &resources), let resources, listed[resources] == nil { listed[resources] = objects(in: resources) }
                result[number] = (contents(page), resources)
            }
        }
        func all(_ parts: [Int: (contents: [CGPDFStreamRef], resources: CGPDFDictionaryRef?)]) -> Set<CGPDFStreamRef> {
            let resources = Set(parts.values.compactMap(\.resources))
            return resources.reduce(into: Set(parts.values.flatMap(\.contents))) { $0.formUnion(listed[$1] ?? []) }
        }
        let kept = try parts(map.kept), left = try parts(map.originals.indices.filter { map.newNumbers[$0] == nil })
        let shared = all(kept).intersection(all(left))
        // 大多数文件到这里就完了，不用去读内容。
        guard !shared.isEmpty else { return false }
        let usesShared = listed.mapValues { !$0.isDisjoint(with: shared) }
        func shown(_ parts: [Int: (contents: [CGPDFStreamRef], resources: CGPDFDictionaryRef?)]) throws -> Shown {
            var all: Shown = [:]
            for (number, part) in parts {
                try Task.checkCancellation()
                guard part.resources.map({ usesShared[$0] == true }) == true || part.contents.contains(where: shared.contains),
                      let page = map.originals[number].pageRef else { continue }
                for (stream, areas) in PDFContentReach.shown(on: page) where shared.contains(stream) {
                    // 每页都一样的徽标、底图只记一次。
                    for area in areas where all[stream]?.contains(area) != true { all[stream, default: []].append(area) }
                }
            }
            return all
        }
        let visible = try shown(kept)
        return try shown(left).contains { stream, areas in
            guard let seen = visible[stream] else { return false }
            return try areas.contains { area in
                try Task.checkCancellation()
                return isPartlyHidden(area, behind: seen)
            }
        }
    }

    /// 这一块里有没有哪里，露出来的那几块都没盖到。差百分之一以内的不算。
    private static func isPartlyHidden(_ area: CGRect, behind seen: [CGRect]) -> Bool {
        let slack = max(area.width, area.height) * 0.01
        var rest = [area]
        for piece in seen {
            let cut = piece.insetBy(dx: -slack, dy: -slack)
            rest = rest.flatMap { remaining(of: $0, without: cut) }
            // 碎成几百块的，当作没盖全：宁可多说一句。
            guard rest.count <= 256 else { return true }
        }
        return !rest.isEmpty
    }

    /// 一个方块挖掉另一个，剩下最多四块。
    private static func remaining(of whole: CGRect, without cut: CGRect) -> [CGRect] {
        let hole = whole.intersection(cut)
        guard !hole.isNull, !hole.isEmpty else { return [whole] }
        return [
            CGRect(x: whole.minX, y: whole.minY, width: whole.width, height: hole.minY - whole.minY),
            CGRect(x: whole.minX, y: hole.maxY, width: whole.width, height: whole.maxY - hole.maxY),
            CGRect(x: whole.minX, y: hole.minY, width: hole.minX - whole.minX, height: hole.height),
            CGRect(x: hole.maxX, y: hole.minY, width: whole.maxX - hole.maxX, height: hole.height)
        ].filter { $0.width > 0 && $0.height > 0 }
    }

    /// 资源里列着的图和表单，表单里套着的也算。
    private static func objects(in resources: CGPDFDictionaryRef) -> Set<CGPDFStreamRef> {
        var found: Set<CGPDFStreamRef> = [], pending = [resources]
        while let next = pending.popLast() {
            var objects: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(next, "XObject", &objects), let objects else { continue }
            CGPDFDictionaryApplyBlock(objects, { _, value, _ in
                var stream: CGPDFStreamRef?, inner: CGPDFDictionaryRef?
                guard CGPDFObjectGetValue(value, .stream, &stream), let stream, found.insert(stream).inserted,
                      let dictionary = CGPDFStreamGetDictionary(stream) else { return true }
                if CGPDFDictionaryGetDictionary(dictionary, "Resources", &inner), let inner { pending.append(inner) }
                return true
            }, nil)
        }
        return found
    }

    /// 页面自己没写的，到上级去找。
    private static func inherited(_ key: String, from page: CGPDFDictionaryRef, _ found: inout CGPDFDictionaryRef?) -> Bool {
        var node: CGPDFDictionaryRef? = page
        for _ in 0..<64 {
            guard let current = node else { return false }
            if CGPDFDictionaryGetDictionary(current, key, &found) { return true }
            node = nil
            CGPDFDictionaryGetDictionary(current, "Parent", &node)
        }
        return false
    }

    static func contents(_ page: CGPDFPage) -> [CGPDFStreamRef] {
        var stream: CGPDFStreamRef?, array: CGPDFArrayRef?
        guard let dictionary = page.dictionary else { return [] }
        if CGPDFDictionaryGetStream(dictionary, "Contents", &stream), let stream { return [stream] }
        guard CGPDFDictionaryGetArray(dictionary, "Contents", &array), let array else { return [] }
        return (0..<CGPDFArrayGetCount(array)).compactMap { index in
            var item: CGPDFStreamRef?
            return CGPDFArrayGetStream(array, index, &item) ? item : nil
        }
    }
}

/// 顺着一页的内容走一遍，记下每张图、每个表单露出来的是哪一块。
final class PDFContentReach {
    private var shown: [CGPDFStreamRef: [CGRect]] = [:]
    /// 表单可以套着表单反复画，套几层就能画出几十亿次：画够多了就不再往里走。
    private var remaining = 100_000
    private var matrix = CGAffineTransform.identity
    private var saved: [CGAffineTransform] = []
    private let visible: CGRect
    private let table: CGPDFOperatorTableRef
    private var stream: CGPDFContentStreamRef
    private var depth = 0

    static func shown(on page: CGPDFPage) -> [CGPDFStreamRef: [CGRect]] {
        let visible = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
        guard !visible.isEmpty, let table = CGPDFOperatorTableCreate() else { return [:] }
        defer { CGPDFOperatorTableRelease(table) }
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        let reach = PDFContentReach(visible, table, stream)
        // 内容本身也能共用：它用的就是页面坐标，露出来的是整个裁剪框。
        for content in PDFSharedContent.contents(page) { reach.shown[content] = [visible] }
        reach.scan()
        return reach.shown
    }

    private init(_ visible: CGRect, _ table: CGPDFOperatorTableRef, _ stream: CGPDFContentStreamRef) {
        self.visible = visible
        self.table = table
        self.stream = stream
        CGPDFOperatorTableSetCallback(table, "q") { _, info in PDFContentReach.of(info) { $0.saved.append($0.matrix) } }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in PDFContentReach.of(info) { $0.matrix = $0.saved.popLast() ?? $0.matrix } }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            var values = [CGPDFReal](repeating: 0, count: 6)
            for index in (0..<6).reversed() { guard CGPDFScannerPopNumber(scanner, &values[index]) else { return } }
            let change = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
            PDFContentReach.of(info) { $0.matrix = change.concatenating($0.matrix) }
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            var name: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &name), let name else { return }
            PDFContentReach.of(info) { $0.paint(name) }
        }
    }

    private static func of(_ info: UnsafeMutableRawPointer?, _ body: (PDFContentReach) -> Void) {
        guard let info else { return }
        body(Unmanaged<PDFContentReach>.fromOpaque(info).takeUnretainedValue())
    }

    private func scan() {
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
    }

    private func paint(_ name: UnsafePointer<CChar>) {
        remaining -= 1
        guard remaining > 0, remaining % 1_024 != 0 || !Task.isCancelled else { remaining = 0; return }
        var object: CGPDFStreamRef?, kind: UnsafePointer<CChar>?
        guard let found = CGPDFContentStreamGetResource(stream, "XObject", name), CGPDFObjectGetValue(found, .stream, &object), let object,
              let dictionary = CGPDFStreamGetDictionary(object), CGPDFDictionaryGetName(dictionary, "Subtype", &kind), let kind else { return }
        // 图占的总是一个单位方格。
        guard strcmp(kind, "Form") == 0 else { return record(object, matrix, CGRect(x: 0, y: 0, width: 1, height: 1)) }
        var values = [CGPDFReal](), array: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dictionary, "Matrix", &array), let array { values = Self.numbers(array) }
        let own = values.count == 6 ? CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5]) : .identity
        guard CGPDFDictionaryGetArray(dictionary, "BBox", &array), let array else { return }
        let box = Self.numbers(array)
        guard box.count == 4, depth < 8 else { return }
        let placed = own.concatenating(matrix), bounds = CGRect(x: min(box[0], box[2]), y: min(box[1], box[3]), width: abs(box[2] - box[0]), height: abs(box[3] - box[1]))
        record(object, placed, bounds)
        // 表单里面还能再画图。
        var resources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources else { return }
        let outer = (stream, matrix, saved)
        stream = CGPDFContentStreamCreateWithStream(object, resources, outer.0)
        (matrix, saved) = (placed, [])
        depth += 1
        scan()
        depth -= 1
        CGPDFContentStreamRelease(stream)
        (stream, matrix, saved) = outer
    }

    /// bounds 是它自己坐标里的范围，placed 把它放到页面上。
    private func record(_ object: CGPDFStreamRef, _ placed: CGAffineTransform, _ bounds: CGRect) {
        let determinant: CGFloat = placed.a * placed.d - placed.b * placed.c
        guard determinant.isFinite, abs(determinant) > 1e-9 else { return }
        let part = visible.applying(placed.inverted()).intersection(bounds)
        guard !part.isNull, !part.isEmpty else { return }
        // 一张小图可以在一页上画几万次，记这么多块就够看出露了哪些。
        let known = shown[object] ?? []
        if known.count < 512, !known.contains(part) { shown[object] = known + [part] }
    }

    private static func numbers(_ array: CGPDFArrayRef) -> [CGPDFReal] {
        (0..<CGPDFArrayGetCount(array)).compactMap { index in
            var value: CGPDFReal = 0
            return CGPDFArrayGetNumber(array, index, &value) ? value : nil
        }
    }
}
