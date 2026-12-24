import Foundation

/// 系统自带的解析器读一遍，和我们自己写出去的树逐个元素比。
///
/// 存盘核对用：写的一边和读的一边是两套互不相干的代码，一起错成一样的机会小。
public enum SystemMarkup {
    /// 字节读出来和 `root` 一不一样：元素名、命名空间、属性、文字、先后都要一样。注释和处理指令不比。
    public static func matches(_ data: Data, _ root: MarkupElement) -> Bool {
        let comparison = Comparison(root)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = comparison
        return parser.parse() && comparison.isFinished
    }

    /// 边读边比，不另建一棵树：几十 MB 的部件也不占地方。
    private final class Comparison: NSObject, XMLParserDelegate {
        private struct Frame {
            let element: MarkupElement
            var next = 0
            var text = ""
        }

        private let root: MarkupElement
        private var stack: [Frame] = []
        private var isDone = false
        private var differs = false
        var isFinished: Bool { isDone && !differs }

        init(_ root: MarkupElement) { self.root = root }

        private func stop(_ parser: XMLParser) {
            differs = true
            parser.abortParsing()
        }

        /// 下一个该出现的元素，顺便攒下它前面的文字。
        private func advance() -> MarkupElement? {
            guard !stack.isEmpty else { return isDone ? nil : root }
            while stack[stack.count - 1].next < stack[stack.count - 1].element.children.count {
                let node = stack[stack.count - 1].element.children[stack[stack.count - 1].next]
                stack[stack.count - 1].next += 1
                switch node {
                case .element(let element): return element
                case .text(let text): expected += text.value
                case .verbatim: continue
                }
            }
            return nil
        }

        /// 上一个标签以来我们这边该有的字、系统读到的字。
        private var expected = ""
        private var actual = ""

        private func textMatches() -> Bool {
            defer { (expected, actual) = ("", "") }
            return expected.unicodeScalars.elementsEqual(actual.unicodeScalars)
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            guard let element = advance(), textMatches(), element.name == (qualifiedName ?? name), element.namespace == OfficeNamespace(namespaceURI ?? "") else { return stop(parser) }
            // 声明命名空间的那些系统另外报，不算属性。
            let own = element.attributes.filter { $0.name != "xmlns" && !$0.name.hasPrefix("xmlns:") }
            let others = attributes.filter { $0.key != "xmlns" && !$0.key.hasPrefix("xmlns:") }
            guard own.count == others.count, own.allSatisfy({ mine in others[mine.name].map { $0.unicodeScalars.elementsEqual(mine.value.unicodeScalars) } ?? false }) else { return stop(parser) }
            stack.append(Frame(element: element))
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard advance() == nil, textMatches(), stack.popLast() != nil else { return stop(parser) }
            if stack.isEmpty { isDone = true }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { if !stack.isEmpty { actual += string } }
        func parser(_ parser: XMLParser, foundCDATA block: Data) { if !stack.isEmpty { actual += String(decoding: block, as: UTF8.self) } }
    }
}
