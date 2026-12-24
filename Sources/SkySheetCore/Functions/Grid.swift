import Foundation

/// 一块二维的值，行优先存放：函数读进来的一张表、数组常量、数组公式的中间结果。
public struct Grid: Hashable, Sendable {
    public let rows: Int
    public let columns: Int
    public private(set) var values: [CellValue]

    /// 比整整一列还大的多半是写错了（比如 A:Z 整列又没有裁掉），不要把内存撑爆。
    static let limit = CellAddress.maxRows

    init(single value: CellValue) {
        self.init(rows: 1, columns: 1, values: [value])
    }

    init(rows: Int, columns: Int, values: [CellValue]) {
        self.rows = rows
        self.columns = columns
        self.values = values
    }

    /// 逐格算出来。`rows`、`columns` 至少是 1。
    init(rows: Int, columns: Int, _ value: (Int, Int) throws(CellError) -> CellValue) throws(CellError) {
        guard rows > 0, columns > 0, rows <= Self.limit, columns <= Self.limit, rows * columns <= Self.limit else { throw CellError.num }
        var values: [CellValue] = []
        values.reserveCapacity(rows * columns)
        for row in 0..<rows {
            for column in 0..<columns { values.append(try value(row, column)) }
        }
        self.init(rows: rows, columns: columns, values: values)
    }

    init(area: Area, rows: Int, columns: Int, context: any EvaluationContext) throws(CellError) {
        guard rows * columns <= Self.limit else { throw CellError.num }
        self.rows = rows
        self.columns = columns
        var values = [CellValue](repeating: .empty, count: rows * columns)
        for (address, value) in context.entries(in: area) {
            values[(address.row - area.range.start.row) * columns + (address.column - area.range.start.column)] = value
        }
        self.values = values
    }

    public subscript(row: Int, column: Int) -> CellValue {
        values[row * columns + column]
    }

    /// 一行或者一列。
    var isVector: Bool { rows == 1 || columns == 1 }
    var isSingle: Bool { rows == 1 && columns == 1 }

    /// 几个大小不同的数组一起逐个算时取哪一个：只有一行（一列）的铺满；别的越出去是 #N/A。Excel 也这样。
    func broadcast(_ row: Int, _ column: Int) -> CellValue {
        let row = rows == 1 ? 0 : row, column = columns == 1 ? 0 : column
        return row < rows && column < columns ? self[row, column] : .error(.na)
    }

    func row(_ index: Int) -> ArraySlice<CellValue> { values[(index * columns)..<((index + 1) * columns)] }

    var transposed: Grid {
        Grid(rows: columns, columns: rows, values: (0..<columns).flatMap { column in (0..<rows).map { self[$0, column] } })
    }

    /// 按给的先后挑几行。同一行可以挑很多次，所以挑出来的能比原来大得多：先看大小再占内存。
    func picking(rows picked: [Int]) throws(CellError) -> Grid {
        guard picked.count <= Self.limit / columns else { throw CellError.num }
        return Grid(rows: picked.count, columns: columns, values: picked.flatMap { Array(row($0)) })
    }

    /// 竖着的数据按行处理，横着的先转过来，算完再转回去：FILTER、SORT、UNIQUE 两个方向共用一份算法。
    func byRows(_ vertical: Bool, _ body: (Grid) throws(CellError) -> Grid) throws(CellError) -> Grid {
        vertical ? try body(self) : try body(transposed).transposed
    }
}
