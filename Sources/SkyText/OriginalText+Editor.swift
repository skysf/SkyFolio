import Foundation

extension OriginalText {
    public static func editorDifference(from old: String, to new: String) -> (old: NSRange, new: NSRange)? {
        // 按标量齐头齐尾。Swift String 的相等把规范等价当成相同，原文里的标量替换必须留下。
        let left = old.unicodeScalars
        let right = new.unicodeScalars
        var a = left.startIndex
        var b = right.startIndex
        var start = 0
        while a < left.endIndex, b < right.endIndex, left[a] == right[b] {
            start += left[a].value > 0xFFFF ? 2 : 1
            left.formIndex(after: &a)
            right.formIndex(after: &b)
        }
        if a == left.endIndex, b == right.endIndex { return nil }
        var endA = left.endIndex
        var endB = right.endIndex
        var suffix = 0
        while a < endA, b < endB {
            let beforeA = left.index(before: endA)
            let beforeB = right.index(before: endB)
            guard left[beforeA] == right[beforeB] else { break }
            suffix += left[beforeA].value > 0xFFFF ? 2 : 1
            endA = beforeA
            endB = beforeB
        }
        return (NSRange(location: start, length: old.utf16.count - start - suffix),
                NSRange(location: start, length: new.utf16.count - start - suffix))
    }
}
