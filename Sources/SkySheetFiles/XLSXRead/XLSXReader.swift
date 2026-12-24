import Foundation
import SkyOPC
import SkySheetCore

/// 读进来的 xlsx：工作簿模型，加上原来那个包。保存时没改过的部分从原包照抄（设计 7.2 节）。
public struct XLSXDocument: Sendable {
    public var workbook: Workbook
    public var source: XLSXSource
}

/// 原包的样子：zip 本身，以及哪个部件是什么。只有 XLSXWriter 用得到里面的东西。
public struct XLSXSource: Sendable {
    struct SheetPart: Sendable {
        let path: String
        let relationshipID: String
        /// 打开时的名字：图表、数据透视表这些部件按这个名字指着它（StructureLock 要找）。
        let name: String
    }

    struct TableSource: Sendable {
        let path: String
        /// 打开时的列名：和现在的比，知道改了哪几个表头。
        let columns: [String]
    }

    let package: OPCPackage
    let workbookPart: String
    /// sheetId → 它的部件和在 workbook 关系里的 id。
    let sheets: [Int: SheetPart]
    let stylesPart: String?
    /// 样式表里实际有的东西（没补默认值）。保存时比它多出来的才是新加的（设计 7.2 节）。
    let fileStyles: StyleTable
    let sharedStringsPart: String?
    let sharedStrings: [String]
    let richStrings: Set<Int>
    let calcChainPart: String?
    /// workbook 关系里已经用掉的 id：新加的不能撞上。
    let relationshipIDs: Set<String>
    /// docProps/custom.xml（有的话）和里面 SkySheet.AI.* 那几条：哪些是 AI 的 sheet、谁写的（设计 9.3 节）。
    let customPropertiesPart: String?
    let aiProperties: [String: String]
    /// sheetId → 格子 → 原来的 `<f>` 带着的属性（StoredFormula）：插删保护看原来的表上有没有模拟运算表。
    /// 写文件按 `Sheet.storedFormulas`（跟着复制 sheet 走）。
    let formulas: [Int: [CellAddress: StoredFormula]]
    /// 表格的 `id` → 它的部件。
    let tables: [Int: TableSource]
    /// `xl/metadata.xml`（有的话），和里面哪几条的意思是动态数组。
    let metadataPart: String?
    let dynamicArrays: Set<Int>
}

/// 读 xlsx，得到 SkySheetCore 的工作簿模型（设计 7.1 节）。读进来的公式都是 `.pending`：
/// 显示文件里的缓存值，调用方决定什么时候重算（`Recalculator`）。
///
/// 读格子、公式、样式（数字格式、字体、填充、边框、主题色）和几样版面信息。图片、批注、条件格式这些读不懂的部件不碰，
/// 保存时从原包照抄。图表 sheet、对话框 sheet 不是表格，跳过（保存时也原样留着）。
public enum XLSXReader {
    public static func read(contentsOf url: URL) throws -> Workbook {
        try read(Data(contentsOf: url))
    }

    public static func read(_ data: Data) throws(XLSXError) -> Workbook {
        try readDocument(data).workbook
    }

    public static func readDocument(_ data: Data) throws(XLSXError) -> XLSXDocument {
        do { return try readPackage(data) }
        catch { throw XLSXError(error) }
    }

    private static func readPackage(_ data: Data) throws(PackageError) -> XLSXDocument {
        let package = try OPCPackage(data: data)
        let workbookPath = try workbookPartName(in: package)
        let workbookPart = WorkbookPart()
        try XMLScanner.scan(try package.data(workbookPath), part: workbookPath, handler: workbookPart)

        let relationships = try package.relationships(of: workbookPath)
        func part(_ type: String) -> String? {
            relationships.first { $0.hasType(type) && !$0.isExternal }.map(\.target).flatMap { package.has($0) ? $0 : nil }
        }
        let styles = StylesPart()
        if let path = part("styles") {
            try XMLScanner.scan(try package.data(path), part: path, handler: styles)
        }
        let strings = SharedStringsPart()
        if let path = part("sharedStrings") {
            try XMLScanner.scan(try package.data(path), part: path, handler: strings)
        }
        let theme = ThemePart()
        if let path = part("theme") {
            try XMLScanner.scan(try package.data(path), part: path, handler: theme)
        }

        let metadataPart = part("sheetMetadata")
        let dynamicArrays = metadataPart.flatMap { path in
            (try? package.data(path)).map { MetadataPart.dynamicArrays(in: $0, part: path) }
        } ?? []

        var sheets: [Sheet] = []
        var sheetParts: [Int: XLSXSource.SheetPart] = [:]
        var formulas: [Int: [CellAddress: StoredFormula]] = [:]
        var tables: [Int: XLSXSource.TableSource] = [:]
        /// workbook.xml 里第几个 <sheet>（包括跳过的图表 sheet）→ 模型里第几张。定义名称的 localSheetId 按前者数。
        var modelIndex: [Int: Int] = [:]
        for (position, entry) in workbookPart.sheets.enumerated() {
            guard let relationship = relationships.first(where: { $0.id == entry.relationshipID }),
                  relationship.hasType("worksheet") else { continue }
            modelIndex[position] = sheets.count
            var sheet = Sheet(id: entry.sheetID, name: entry.name)
            sheet.visibility = entry.visibility
            let reader = WorksheetPart(sheet: sheet, sharedStrings: strings.strings, richIndices: strings.richIndices,
                                       dateSystem: workbookPart.dateSystem, dynamicArrays: dynamicArrays)
            try XMLScanner.scan(try package.data(relationship.target), part: relationship.target, handler: reader)
            var read = reader.sheet
            read.storedFormulas = reader.storedFormulas
            // 表格的定义在单独的部件里。读不出来就当没有这个表格，引用它的公式显示缓存值，文件照常打开。
            for link in (try? package.relationships(of: relationship.target)) ?? [] where link.hasType("table") && !link.isExternal {
                let part = TablePart()
                guard let data = try? package.data(link.target),
                      (try? XMLScanner.scan(data, part: link.target, handler: part)) != nil, let table = part.table else { continue }
                read.tables.append(table)
                if let rows = part.filteredRows { read.filteredRows.append(rows) }
                if tables[table.id] == nil { tables[table.id] = .init(path: link.target, columns: table.columns) }
            }
            sheets.append(read)
            if !reader.storedFormulas.isEmpty { formulas[entry.sheetID] = reader.storedFormulas }
            sheetParts[entry.sheetID] = XLSXSource.SheetPart(path: relationship.target, relationshipID: entry.relationshipID,
                                                             name: entry.name)
        }

        // 哪些是 AI 的 sheet：custom.xml 里的 SkySheet.AI.<sheetId>。认不出来的就当原始数据（设计 9.3 节第 3 条）。
        let customPart = try package.relationships(of: "").first { $0.hasType("custom-properties") && !$0.isExternal }
            .map(\.target).flatMap { package.has($0) ? $0 : nil }
        var aiProperties: [String: String] = [:]
        if let customPart {
            let properties = CustomPropertiesPart()
            try XMLScanner.scan(try package.data(customPart), part: customPart, handler: properties)
            aiProperties = properties.values.filter { $0.key.hasPrefix(AIProperties.prefix) }
        }
        for index in sheets.indices {
            if let value = aiProperties[AIProperties.prefix + String(sheets[index].id)],
               let authorship = AIProperties.decode(value) {
                sheets[index].role = .ai(authorship)
            }
        }

        // 模型里的样式表每一项至少有一个（缺的补新建工作簿的默认值），保存时补上的这几项算新加的。
        let fileStyles = StyleTable(customNumberFormats: styles.numberFormats, cellFormats: styles.cellFormats,
                                    fonts: styles.fonts, fills: styles.fills, borders: styles.borders)
        let defaults = StyleTable()
        let styleTable = StyleTable(customNumberFormats: styles.numberFormats,
                                    cellFormats: styles.cellFormats.isEmpty ? defaults.cellFormats : styles.cellFormats,
                                    fonts: styles.fonts.isEmpty ? defaults.fonts : styles.fonts,
                                    fills: styles.fills.isEmpty ? defaults.fills : styles.fills,
                                    borders: styles.borders.isEmpty ? defaults.borders : styles.borders)
        // 只在图表 sheet 里有效的名称没地方放，不读（第一版公式里也用不到定义的名称）。
        let names = workbookPart.definedNames.compactMap { entry -> DefinedName? in
            let scope = entry.sheetPosition.map { modelIndex[$0] }
            if case .some(.none) = scope { return nil }
            return DefinedName(name: entry.name, formula: entry.formula, sheetIndex: scope ?? nil,
                               extraAttributes: entry.extraAttributes)
        }
        let workbook = Workbook(sheets: sheets, styles: styleTable, dateSystem: workbookPart.dateSystem,
                                definedNames: names, themeColors: theme.colors ?? Workbook.defaultThemeColors,
                                nextSheetID: (workbookPart.sheets.map(\.sheetID).max() ?? 0) + 1)
        let source = XLSXSource(package: package, workbookPart: workbookPath, sheets: sheetParts,
                                stylesPart: part("styles"), fileStyles: fileStyles, sharedStringsPart: part("sharedStrings"),
                                sharedStrings: strings.strings, richStrings: strings.richIndices,
                                calcChainPart: part("calcChain"), relationshipIDs: Set(relationships.map(\.id)),
                                customPropertiesPart: customPart, aiProperties: aiProperties, formulas: formulas,
                                tables: tables, metadataPart: metadataPart, dynamicArrays: dynamicArrays)
        return XLSXDocument(workbook: workbook, source: source)
    }

    /// 包的根关系里 officeDocument 指向的部件；没写关系的不规范文件退到约定的 xl/workbook.xml。
    private static func workbookPartName(in package: OPCPackage) throws(PackageError) -> String {
        if let target = try package.relationships(of: "").first(where: { $0.hasType("officeDocument") })?.target,
           package.has(target) {
            return target
        }
        guard package.has("xl/workbook.xml") else { throw PackageError.missingPart("xl/workbook.xml") }
        return "xl/workbook.xml"
    }
}
