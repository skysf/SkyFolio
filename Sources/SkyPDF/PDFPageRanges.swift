import Foundation

public enum PDFPageRanges {
    /// 解析「1-3, 5, 8」，返回从 0 开始、升序、不重复的页码。空的或者有任何一段不合法就返回 nil。
    /// 中文输入法打出的逗号、顿号、分号和长横也认。
    public static func parse(_ text: String, pageCount: Int) -> [Int]? {
        var normalized = text
        for separator in ["，", "、", "；", ";"] { normalized = normalized.replacingOccurrences(of: separator, with: ",") }
        for dash in ["—", "–", "－", "~", "～"] { normalized = normalized.replacingOccurrences(of: dash, with: "-") }
        var pages = Set<Int>()
        for part in normalized.split(separator: ",", omittingEmptySubsequences: false) {
            let ends = part.split(separator: "-", omittingEmptySubsequences: false)
                .map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard (1...2).contains(ends.count), let lower = ends[0], let upper = ends[ends.count - 1],
                  lower >= 1, upper >= lower, upper <= pageCount else { return nil }
            pages.formUnion(lower...upper)
        }
        return pages.isEmpty ? nil : pages.map { $0 - 1 }.sorted()
    }
}
