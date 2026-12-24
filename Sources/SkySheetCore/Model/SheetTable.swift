import Foundation

/// Excel 的「表格」（插入 → 表格，xlsx 里的 `xl/tables/table*.xml`）。公式按名字引用它：`Table1[Amount]`。
/// 只取公式用得到的几样；部件本身保存时照抄，改了表头才换里面的列名（TableParts）。
public struct SheetTable: Hashable, Sendable {
    /// 文件里的 `id`，整本不重复：保存时按它找回自己的部件。
    public var id: Int
    /// 公式里写的名字（`displayName`），整本不重名，不分大小写。
    public var name: String
    /// 整张表格占的区域，含表头和合计行。
    public var range: CellRange
    public var headerRows: Int
    public var totalsRows: Int
    /// 列名，从左到右。
    public var columns: [String]

    public init(id: Int, name: String, range: CellRange, headerRows: Int = 1, totalsRows: Int = 0, columns: [String]) {
        self.id = id
        self.name = name
        self.range = range
        self.headerRows = headerRows
        self.totalsRows = totalsRows
        self.columns = columns
    }

    /// 数据行；表格坏了、一行数据都没有时是 nil。
    public var dataRows: ClosedRange<Int>? {
        let first = range.start.row + headerRows
        let last = range.end.row - totalsRows
        return first <= last ? first...last : nil
    }

    /// 列名在表上第几列。Excel 不分大小写。
    func column(named name: String) -> Int? {
        guard let index = columns.firstIndex(where: { $0.caseInsensitiveCompare(name) == .orderedSame }),
              range.start.column + index <= range.end.column else { return nil }
        return range.start.column + index
    }
}

extension Workbook {
    public func table(named name: String) -> (sheet: Int, table: SheetTable)? {
        for (index, sheet) in sheets.enumerated() {
            if let table = sheet.tables.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                return (index, table)
            }
        }
        return nil
    }
}
