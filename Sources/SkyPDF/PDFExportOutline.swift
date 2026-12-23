import CoreGraphics
import PDFKit

/// 导出以后目录该是什么样。先按原目录全部算好，再动手改。
///
/// 指向没导出的页的目录项去掉；下面还有留下来的子项就保留这一层，改指子树里第一个留下来的目标。
/// 只起分组作用的标题，子项全没了就一起去掉。
struct PDFExportOutline {
    struct Entry {
        let item: PDFOutline
        let label: String
        /// 原页码和导出以后的点；nil 是没有页面目标（网址，或者只是分组）。
        let target: (destination: PDFDestination, page: Int, point: CGPoint)?
        /// 原来的目标不能要了，又找不到替代的。
        let losesTarget: Bool
        let children: [Entry]
    }

    /// 正常的目录不过几层。坏文件能套几万层，或者子项指回自己，照着递归会耗尽线程栈；超过的部分去掉。
    static let maximumDepth = 64
    private static let maximumItems = 100_000

    let entries: [Entry]
    private let root: PDFOutline?

    init(_ document: PDFDocument, map: PDFPageMap) {
        root = document.outlineRoot
        var budget = Self.maximumItems
        func plan(_ item: PDFOutline, depth: Int) -> [Entry] {
            guard depth < Self.maximumDepth else { return [] }
            return (0..<item.numberOfChildren).compactMap { index -> Entry? in
                budget -= 1
                guard budget > 0, let child = item.child(at: index) else { return nil }
                let children = plan(child, depth: depth + 1), label = child.label ?? ""
                func entry(_ target: (PDFDestination, Int, CGPoint)?, losesTarget: Bool = false) -> Entry {
                    Entry(item: child, label: label, target: target, losesTarget: losesTarget, children: children)
                }
                guard let destination = child.destination else {
                    return child.numberOfChildren > 0 && children.isEmpty && child.action == nil ? nil : entry(nil)
                }
                switch map.place(destination) {
                case .outside: return entry(nil)
                case .kept(let page, let point): return entry((destination, page, point))
                case .dropped:
                    if children.isEmpty { return nil }
                    let first = Self.firstTarget(in: children)
                    return entry(first, losesTarget: first == nil)
                }
            }
        }
        entries = root.map { plan($0, depth: 0) } ?? []
    }

    private static func firstTarget(in entries: [Entry]) -> (PDFDestination, Int, CGPoint)? {
        for entry in entries {
            if let target = entry.target ?? firstTarget(in: entry.children) { return target }
        }
        return nil
    }

    /// 照算好的样子改 PDFKit 的目录。place 给出换过页以后的目标。
    func apply(_ place: (PDFDestination, Int, CGPoint) -> PDFDestination) {
        func apply(_ entries: [Entry], under parent: PDFOutline) {
            let kept = Set(entries.map { ObjectIdentifier($0.item) })
            for child in (0..<parent.numberOfChildren).compactMap(parent.child(at:)) where !kept.contains(ObjectIdentifier(child)) {
                child.removeFromParent()
            }
            for entry in entries {
                if let target = entry.target {
                    let destination = place(target.destination, target.page, target.point)
                    if destination !== entry.item.destination { entry.item.destination = destination }
                } else if entry.losesTarget {
                    entry.item.action = nil
                    entry.item.destination = nil
                }
                apply(entry.children, under: entry.item)
            }
        }
        if let root { apply(entries, under: root) }
    }
}
