import Foundation
import SkyOPC
import SkySheetCore

/// 读一个 `<autoFilter>`：有没有生效的条件、管着哪几行（第一行是表头，不算）。规则原文由保存端照抄。
struct FilterScan {
    private var range: CellRange?
    private var isActive = false

    mutating func start(_ element: String, attributes: [String: String]) {
        switch element {
        case "autoFilter":
            range = attributes["ref"].flatMap { CellRange(a1: $0) }
            isActive = false
        case "filters", "customFilters", "top10", "dynamicFilter", "colorFilter", "iconFilter":
            isActive = true
        default: break
        }
    }

    mutating func finish() -> ClosedRange<Int>? {
        defer { range = nil }
        guard isActive, let range, range.start.row < range.end.row else { return nil }
        return (range.start.row + 1)...range.end.row
    }
}

/// `xl/tables/tableN.xml`：Excel 的「表格」。读出公式按名字引用要用的几样（SheetTable）；部件本身保存时照抄，
/// 只有改了表头才换里面的列名，以及跟着列名走的几条公式。
final class TablePart: XMLScanHandler {
    private(set) var table: SheetTable?
    /// 筛选正在生效时管着的几行。
    private(set) var filteredRows: ClosedRange<Int>?
    private var filter = FilterScan()

    func start(_ element: String, attributes: [String: String]) {
        switch element {
        case "table":
            guard let id = attributes["id"].flatMap({ Int($0) }), let range = attributes["ref"].flatMap({ CellRange(a1: $0) }),
                  let name = attributes["displayName"] ?? attributes["name"] else { return }
            // 行数写得再离谱也不超出表格自己的区域，后面拿它加减才不会越界。
            func rows(_ text: String?, default fallback: Int) -> Int {
                min(max(text.flatMap { Int($0) } ?? fallback, 0), range.rowCount)
            }
            table = SheetTable(id: id, name: XMLText.decodeEscapes(name), range: range,
                               headerRows: rows(attributes["headerRowCount"], default: 1),
                               totalsRows: rows(attributes["totalsRowCount"], default: 0), columns: [])
        case "tableColumn":
            table?.columns.append(XMLText.decodeEscapes(attributes["name"] ?? ""))
        default:
            filter.start(element, attributes: attributes)
        }
    }

    func end(_ element: String, text: String) {
        if element == "autoFilter" { filteredRows = filter.finish() }
    }

    /// 改过表头的列换上新名字，计算列、合计行的公式里引用到的也跟着换。拆不开部件返回 nil。
    static func patched(_ data: Data, columns: [String], renames: [TableColumnRename], table: String) -> Data? {
        guard var document = XMLFragments(data), let list = document.child("tableColumns")?.raw,
              var items = XMLFragments(Data(list.utf8)) else { return nil }
        var position = 0
        for index in items.children.indices where items.children[index].name == "tableColumn" {
            defer { position += 1 }
            guard columns.indices.contains(position) else { return nil }
            var raw = items.children[index].raw
            let name = XMLFragments.attribute("name", in: raw).map(XMLText.decodeEscapes)
            if name.map(ExactText.init) != ExactText(columns[position]) {
                raw = XMLFragments.settingAttribute("name", to: escapedName(columns[position]), in: raw)
            }
            items.children[index].raw = rewritingFormulas(in: raw, renames: renames, table: table)
        }
        guard position == columns.count else { return nil }
        items.declaration = ""
        document.set("tableColumns", raw: String(decoding: items.serialized(), as: UTF8.self), order: [])
        return document.serialized()
    }

    /// 列名里的换行，Excel 写成 `_x000a_`；名字里本来就长这样的字先护住。
    private static func escapedName(_ name: String) -> String {
        let guarded = name.replacingOccurrences(of: "_(?=x[0-9A-Fa-f]{4}_)", with: "_x005F_", options: .regularExpression)
        return guarded.unicodeScalars.map { $0.value < 0x20 ? String(format: "_x%04x_", $0.value) : String($0) }.joined()
    }

    private static func rewritingFormulas(in raw: String, renames: [TableColumnRename], table: String) -> String {
        var result = raw
        for element in ["calculatedColumnFormula", "totalsRowFormula"] {
            let pattern = "(<(?:\\w+:)?\(element)\\b[^>]*>)([^<]*)(</)"
            guard let expression = try? NSRegularExpression(pattern: pattern),
                  let match = expression.firstMatch(in: result, range: NSRange(result.startIndex..., in: result)),
                  let range = Range(match.range(at: 2), in: result) else { continue }
            let formula = XMLText.unescape(String(result[range]))
            let rewritten = renames.reduce(formula) { FormulaRewriter.renameTableColumns(in: $0, $1, inside: table) }
            if rewritten != formula { result.replaceSubrange(range, with: XMLText.formula(rewritten)) }
        }
        return result
    }
}
