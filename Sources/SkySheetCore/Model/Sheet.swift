import Foundation

/// 一张表。值类型：快照、撤销、「撤销这一轮」都只是复制一份（设计第四节）。
public struct Sheet: Hashable, Sendable {
    /// xlsx 里的 sheetId。新建的 sheet 取工作簿里最大的加一。
    public var id: Int
    public var name: String
    public var role: SheetRole
    public var visibility: SheetVisibility
    public var cells: SparseGrid<Cell>
    /// 列宽和隐藏，按 xlsx 的 `<col min max>` 一段一段记。
    public var columns: [ColumnFormat]
    public var rowFormats: [Int: RowFormat]
    /// 文件里有条件、正在生效的筛选管着哪几行（表和「表格」上的都算，不含表头）。xlsx 的行标记只说藏没藏，没说是谁藏的；
    /// Excel 的规矩是筛选生效时，这个区域里藏着的行都算筛掉的，手动藏的也一样。`SUBTOTAL` 的 1–11 只跳过筛掉的行。
    public var filteredRows: [ClosedRange<Int>] = []
    public var frozen: FrozenPanes?
    public var merges: [CellRange]
    /// 页签颜色，xlsx 里的 ARGB 十六进制（如 "FFFFFFFF"）。
    public var tabColor: String?
    public var defaultColumnWidth: Double?
    public var defaultRowHeight: Double?
    /// 原文件里用了富文本共用字符串的格子 → 那一条在共用字符串表里的编号（设计 7.2 节）。保存时文字没变就接着用那一条，
    /// 一个格子里几种字体的样子不丢。记在 sheet 上而不是原包里：插删行列时它跟着格子挪，复制 sheet 时跟着复制。
    public var richTextSources: [CellAddress: Int]
    /// 文件里带属性的 `<f>`（StoredFormula，设计 7.2 节）：没改过的公式保存时照原样写回类型和全部属性。记在 sheet 上：
    /// 复制 sheet 时跟着复制，副本里的共享公式组、模拟运算表照原样写。插删行列以后对不上了，整个清空（有模拟运算表、
    /// 有算不出来的共享公式的表本来就不让插删）。
    public var storedFormulas: [CellAddress: StoredFormula]
    /// 这张表上的 Excel「表格」（SheetTable）。插删行列在有表格的表上本来就不许做（StructureLock），区域不会变。
    public var tables: [SheetTable] = []
    /// 上一次重算时数组公式铺到了哪：起始格 → 整块（含起始格）。只记多于一格的。起始格的公式删掉以后，靠它找到要清掉的格子。
    public var spills: [CellAddress: CellRange] = [:]

    public init(id: Int, name: String, role: SheetRole = .original) {
        self.id = id
        self.name = name
        self.role = role
        visibility = .visible
        cells = SparseGrid()
        columns = []
        rowFormats = [:]
        frozen = nil
        merges = []
        tabColor = nil
        defaultColumnWidth = nil
        defaultRowHeight = nil
        richTextSources = [:]
        storedFormulas = [:]
    }
}

/// 原始数据，还是 AI 的。原始 sheet 对 AI 只读（设计第 12 条）；AI 的 sheet 带着署名（第 23 条，见 AIAuthorship）。
public enum SheetRole: Hashable, Sendable {
    case original
    /// AI 用 add_sheet 建的，或者用户在页签上标成「AI 可改」的。
    case ai(AIAuthorship)

    public var isAI: Bool {
        if case .ai = self { return true }
        return false
    }

    public var authorship: AIAuthorship? {
        if case .ai(let authorship) = self { return authorship }
        return nil
    }
}

extension Sheet {
    /// 写进 sheet 部件里的内容一样不一样（名字、隐藏、角色写在 workbook.xml 和别处，不算）。
    /// 保存时一样就整个部件原字节照抄（设计 7.2 节）；用户改了 AI 的 sheet 时据此记「最后是谁改的」。
    public func hasSameContent(as other: Sheet) -> Bool {
        cells == other.cells && columns == other.columns && rowFormats == other.rowFormats && frozen == other.frozen
            && merges == other.merges && tabColor == other.tabColor && defaultColumnWidth == other.defaultColumnWidth
            && defaultRowHeight == other.defaultRowHeight && richTextSources == other.richTextSources
            && storedFormulas == other.storedFormulas
    }
}

extension Sheet {
    /// 有内容的格子（有值或公式）围成的范围；只刷了样式的空格子不算（腾讯文档常给一大片空格子刷样式，loan.xlsx 一直刷到
    /// AG212）。给 AI 看的「用到的范围」、整列整行读到哪为止，都按它。
    public var contentRange: CellRange? {
        var top = Int.max, left = Int.max, bottom = -1, right = -1
        cells.forEach { address, cell in
            guard cell.value != .empty || cell.formula != nil else { return }
            top = min(top, address.row)
            bottom = max(bottom, address.row)
            left = min(left, address.column)
            right = max(right, address.column)
        }
        guard bottom >= 0 else { return nil }
        return CellRange(CellAddress(row: top, column: left), CellAddress(row: bottom, column: right))
    }
}

public enum SheetVisibility: Hashable, Sendable {
    case visible
    case hidden
    /// 只能用 VBA 取消隐藏的那种。
    case veryHidden
}

/// 一段连续的列（从 `first` 到 `last`，都从 0 开始）共用的宽度和隐藏状态。
public struct ColumnFormat: Hashable, Sendable {
    public var first: Int
    public var last: Int
    /// Excel 的列宽单位：默认字体里「0」的个数。
    public var width: Double?
    public var hidden: Bool
    public var styleIndex: Int?

    public init(first: Int, last: Int, width: Double? = nil, hidden: Bool = false, styleIndex: Int? = nil) {
        self.first = first
        self.last = last
        self.width = width
        self.hidden = hidden
        self.styleIndex = styleIndex
    }
}

public struct RowFormat: Hashable, Sendable {
    /// 行高，单位是磅。
    public var height: Double?
    public var hidden: Bool
    public var styleIndex: Int?

    public init(height: Double? = nil, hidden: Bool = false, styleIndex: Int? = nil) {
        self.height = height
        self.hidden = hidden
        self.styleIndex = styleIndex
    }
}

/// 冻结窗格：上面冻住几行、左边冻住几列。
public struct FrozenPanes: Hashable, Sendable {
    public var rows: Int
    public var columns: Int

    public init(rows: Int, columns: Int) {
        self.rows = rows
        self.columns = columns
    }
}
