import AppKit

/// 沿用 CotEditor 的 TextKit 1 做法。临时颜色只在排版器里，正文、剪贴板和撤销记录都看不到。
@MainActor
enum MarkdownSyntax {
    private static let fenceState = NSAttributedString.Key("SkyFolio.MarkdownFence")
    private static let rules: [(NSRegularExpression, NSColor)] = [
        (#"^\s{0,3}(#{1,6}(?=\s|$)|(?:[-*_][ \t]*){3,}$|[=-]{2,}$)"#, .systemPurple),
        (#"^\s*(?:>+[ \t]*|(?:[-+*]|\d{1,9}[.)])[ \t]+(?:\[[ xX]\][ \t]+)?)"#, .systemOrange),
        (#"!?(?:\[[^\]\r\n]*\])(?:\([^()\r\n]*\)|\[[^\]\r\n]*\])|<https?://[^ >]+>"#, .systemBlue),
        (#"(?<!\\)(?:\*{1,3}[^*\r\n]+\*{1,3}|_{1,3}[^_\r\n]+_{1,3}|~~[^~\r\n]+~~)"#, .systemIndigo),
        (#"`+[^`\r\n]+`+|\\[[:punct:]]"#, .systemTeal),
    ].compactMap { expression, color in (try? NSRegularExpression(pattern: expression)).map { ($0, color) } }

    private static let fence = try! NSRegularExpression(pattern: #"^[ \t]*(?:>[ \t]*)*([`~])\1{2,}"#)

    static func highlight(_ view: NSTextView, changed: NSRange? = nil) {
        guard let layout = view.layoutManager, let storage = view.textStorage else { return }
        let text = storage.mutableString
        guard text.length > 0 else { return }
        let location = min(max(0, (changed?.location ?? 0) - 1), text.length - 1)
        var line = text.lineRange(for: NSRange(location: location, length: 0))
        let end = changed.map { NSMaxRange($0) } ?? text.length
        var state = line.location > 0
            ? layout.temporaryAttribute(fenceState, atCharacterIndex: line.location - 1, effectiveRange: nil) as? String
            : nil
        while line.length > 0 {
            let last = NSMaxRange(line) - 1
            let previous = layout.temporaryAttribute(fenceState, atCharacterIndex: last, effectiveRange: nil) as? String
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: line)
            layout.removeTemporaryAttribute(fenceState, forCharacterRange: line)
            let value = text.substring(with: line)
            let local = NSRange(location: 0, length: line.length)
            if let boundary = fence.firstMatch(in: value, range: local) {
                let marker = (value as NSString).substring(with: boundary.range(at: 1))
                let count = (value as NSString).substring(with: boundary.range).reversed().prefix { String($0) == marker }.count
                let run = String(repeating: marker, count: count)
                if state == nil { state = run }
                else if let opened = state, opened.first == run.first, run.count >= opened.count,
                        (value as NSString).substring(from: NSMaxRange(boundary.range)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    state = nil
                }
                layout.addTemporaryAttribute(.foregroundColor, value: NSColor.systemTeal, forCharacterRange: line)
            } else if state != nil {
                layout.addTemporaryAttribute(.foregroundColor, value: NSColor.systemTeal, forCharacterRange: line)
            } else {
                for (rule, color) in rules {
                    rule.enumerateMatches(in: value, range: local) { match, _, _ in
                        guard let match else { return }
                        layout.addTemporaryAttribute(.foregroundColor, value: color,
                                                     forCharacterRange: NSRange(location: line.location + match.range.location,
                                                                                length: match.range.length))
                    }
                }
            }
            if let state { layout.addTemporaryAttribute(fenceState, value: state, forCharacterRange: NSRange(location: last, length: 1)) }
            let next = NSMaxRange(line)
            // 围栏有跨行状态。只在入口状态变化时继续往下追，到第一处状态一致的行停止。
            guard next < text.length, next <= end || previous != state else { break }
            line = text.lineRange(for: NSRange(location: next, length: 0))
        }
    }
}
