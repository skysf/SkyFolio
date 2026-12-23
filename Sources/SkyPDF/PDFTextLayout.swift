import CoreGraphics
import CoreText
import Foundation

/// 文字框怎么换行只有这一份算法：屏幕显示、草稿里的高度和导出都用它，看到的换行就是导出的换行。
/// 一行一行自己排，不用 CTFramesetter：它建议的高度偶尔差零点几个点，照那个高度画会少最后一行。
public enum PDFTextLayout {
    /// 单位是点，按 100% 缩放。空字符串也占一行，文字框才看得见、点得中。
    public static func height(of text: PDFMarkupText, width: CGFloat) -> CGFloat {
        ceil(lines(of: text, width: width).reduce(0) { $0 + $1.ascent + $1.descent })
    }

    /// 在左上角原点、y 向下的坐标里画。调用前由调用方设好缩放。
    /// 只用 frame 的左上角和宽度：存着的高度可能是旧的，按它裁会丢字。
    public static func draw(_ text: PDFMarkupText, in frame: CGRect, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        // 坐标系是倒过来的，字形要单独翻正。
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        var top = frame.minY
        for line in lines(of: text, width: frame.width) {
            if let content = line.content {
                context.textPosition = CGPoint(x: frame.minX, y: top + line.ascent)
                CTLineDraw(content, context)
            }
            top += line.ascent + line.descent
        }
    }

    private struct Line {
        var content: CTLine?
        var ascent, descent: CGFloat
    }

    private static func lines(of text: PDFMarkupText, width: CGFloat) -> [Line] {
        let font = CTFontCreateUIFontForLanguage(.system, text.fontSize, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, text.fontSize, nil)
        // 行高取系统字体自己的，和系统文本框里打字时一样。空行没有字可量，也用它；
        // 更高的文字（泰文、藏文等）按它自己的来，不然会和上一行叠在一起。
        let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font)
        let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: text.color.cgColor] as CFDictionary
        var lines: [Line] = []
        // 按段落分开排。CRLF 在 Swift 里是一个 Character，不会多出一行。
        for paragraph in text.string.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let string = String(paragraph) as NSString
            guard string.length > 0, let styled = CFAttributedStringCreate(nil, string, attributes) else {
                lines.append(Line(content: nil, ascent: ascent, descent: descent))
                continue
            }
            let typesetter = CTTypesetterCreateWithAttributedString(styled)
            var start = 0
            while start < string.length {
                // 一个词比整行还宽时，系统会在字之间断开。框比一个字还窄时至少放一个完整的字，不然会没完没了。
                let count = max(CTTypesetterSuggestLineBreak(typesetter, start, Double(max(width, 1))),
                                string.rangeOfComposedCharacterSequence(at: start).upperBound - start)
                let content = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
                var up: CGFloat = 0, down: CGFloat = 0
                _ = CTLineGetTypographicBounds(content, &up, &down, nil)
                lines.append(Line(content: content, ascent: max(ascent, up), descent: max(descent, down)))
                start += count
            }
        }
        return lines
    }
}
