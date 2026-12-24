import Foundation
import SkySheetCore

/// xlsx 里用到的命名空间、关系类型、内容类型。
enum OOXML {
    static let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    static let relationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    static let packageRelationships = "http://schemas.openxmlformats.org/package/2006/relationships"
    static let contentTypes = "http://schemas.openxmlformats.org/package/2006/content-types"

    static let officeDocumentType = relationships + "/officeDocument"
    static let worksheetType = relationships + "/worksheet"
    static let stylesType = relationships + "/styles"
    static let sharedStringsType = relationships + "/sharedStrings"
    static let extendedPropertiesType = relationships + "/extended-properties"
    static let corePropertiesType = packageRelationships + "/metadata/core-properties"

    static let workbookContent = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"
    static let worksheetContent = "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"
    static let stylesContent = "application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"
    static let sharedStringsContent = "application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"
    static let coreContent = "application/vnd.openxmlformats-package.core-properties+xml"
    static let appContent = "application/vnd.openxmlformats-officedocument.extended-properties+xml"
    static let relationshipsContent = "application/vnd.openxmlformats-package.relationships+xml"

    /// Strict Open XML 的主命名空间。这种文件读得了，在上面改着写回去还不支持（XLSXWriteError.strictFormat）。
    static let strictMain = "http://purl.oclc.org/ooxml/spreadsheetml/main"

    static let declaration = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
}

/// 数字写进文件的样子：普通写法，不用科学计数法。带小数的写成能原样读回同一个 Double 的最短写法（Excel 就是按 Double 算的，
/// 再多的位数它也留不住）；整数留 17 位，编号这类长整数一位不变。读回来核对时两边都过一遍它（SaveVerifier）。
enum XLSXNumber {
    static func text(_ value: Decimal) -> String {
        if !DecimalMath.isInteger(value), let short = DecimalMath.decimal(DecimalMath.double(value)) { return DecimalMath.plainString(short) }
        return DecimalMath.plainString(DecimalMath.roundSignificant(value, digits: 17))
    }

    /// 读文件里的数字。Excel 把 1.1 写成 1.1000000000000001（Double 的 17 位写法），照字面读进来，`=A1=1.1` 就不成立了，
    /// ROUND(2.675,2) 也会少一分。16 位以上的小数按 Double 认，取最短写法，就是用户当初输入的那个数。
    static func parse(_ text: String) -> Decimal? {
        guard text.utf8.count > 16, text.utf8.contains(where: { $0 == UInt8(ascii: ".") || $0 | 0x20 == UInt8(ascii: "e") }),
              let double = Double(text) else { return DecimalMath.parse(text) }
        // 小到 Decimal 放不下的当 0：Excel 里这种数只来自误差。大到放不下的照旧留成文字。
        if double != 0, abs(double) < 1e-120 { return 0 }
        guard let value = DecimalMath.parse(text) else { return nil }
        return DecimalMath.isInteger(value) ? value : DecimalMath.decimal(double)
    }

    /// 列宽、行高、字号这类小数：整数不带 ".0"，其余用能原样读回来的最短写法。
    static func text(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : "\(value)"
    }
}

/// 共用字符串表：原文件里已有的文字复用原来的编号（富文本那几条不复用，免得把格式带到别的格子），新文字往后加。
/// 已有的编号一个不动（设计 7.2 节）。
struct SharedStringTable {
    private(set) var appended: [String] = []
    private var indices: [ExactText: Int] = [:]
    private let existing: [String]

    init(existing: [String] = [], rich: Set<Int> = []) {
        self.existing = existing
        for (index, text) in existing.enumerated() where !rich.contains(index) && indices[ExactText(text)] == nil {
            indices[ExactText(text)] = index
        }
    }

    /// `original` 是这一格在原文件里用的那条（富文本）：文字没变就接着用它，格式留着。
    mutating func index(of text: String, original: Int? = nil) -> Int {
        // 写回文件要保留每格的标量；原富文本也只有原文逐字节没变时才能接着用。
        let key = ExactText(text)
        if let original, existing.indices.contains(original), ExactText(existing[original]) == key { return original }
        if let known = indices[key] { return known }
        let index = existing.count + appended.count
        appended.append(text)
        indices[key] = index
        return index
    }

    /// 一条 `<si>`。
    static func item(_ text: String, prefix: String) -> String {
        "<\(prefix)si><\(prefix)t xml:space=\"preserve\">\(XMLText.text(text))</\(prefix)t></\(prefix)si>"
    }
}
