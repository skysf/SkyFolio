import Foundation
import SkyDocs

/// 每一段、每张表在 AI 那边叫什么（b12、t1）。打开时按顺序编，之后同一段话一直是这个编号，新加的往后编：
/// AI 读完再改，中间用户插了一段，它手里的编号也不会错位。
public final class BlockNames: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [Int: String] = [:]
    private var elements: [String: Int] = [:]
    private var counts: [String: Int] = [:]

    public init() {}

    public func name(of element: Int, kind: DocumentBlock.Kind) -> String { name(of: element, prefix: kind.prefix) }

    /// 形状另有一套编号（x3）：表格、图片本身就是一块，已经有名字的照用。
    public func shapeName(of element: Int) -> String { name(of: element, prefix: "x") }

    private func name(of element: Int, prefix: String) -> String {
        lock.withLock {
            if let known = names[element] { return known }
            counts[prefix, default: 0] += 1
            let name = prefix + String(counts[prefix, default: 0])
            names[element] = name
            elements[name] = element
            return name
        }
    }

    public func element(named name: String) -> Int? { lock.withLock { elements[name.lowercased()] } }
    public func name(of element: Int) -> String? { lock.withLock { names[element] } }
}
