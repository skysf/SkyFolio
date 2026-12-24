import Foundation
import SkyOPC
import SkyZip

/// 打不开 xlsx 的原因。界面上给用户看的话按这里的分类写。
public enum XLSXError: Error, Equatable, Sendable {
    /// 有密码的 xlsx：其实是一个加密的 OLE 文件，不是 zip。
    case passwordProtected
    /// 老的 .xls（Excel 97–2003 的二进制格式），也是 OLE 文件。第一版不支持（设计第十五节）。
    case legacyExcelFormat
    case zip(ZipError)
    /// 缺少必需的部件（比如 workbook.xml），或者关系指向一个不存在的部件。
    case missingPart(String)
    case malformedXML(part: String, line: Int, reason: String)
}

extension XLSXError {
    init(_ error: PackageError) {
        switch error {
        case .passwordProtected: self = .passwordProtected
        case .legacyOLE: self = .legacyExcelFormat
        case .zip(let cause): self = .zip(cause)
        case .missingPart(let part): self = .missingPart(part)
        case .malformedXML(let part, let line, let reason): self = .malformedXML(part: part, line: line, reason: reason)
        case .partLimit(let part): self = .malformedXML(part: part, line: 0, reason: "Part exceeds the reading limit")
        // 只有改 Word 重新打包时才有，读表格见不到。
        case .rewriteMismatch(let part): self = .missingPart(part)
        }
    }
}
