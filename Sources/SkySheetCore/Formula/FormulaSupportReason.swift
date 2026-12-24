import Foundation

/// 保留原因的类型和参数：MCP 固定用英文，面板可以使用界面的语言，两边读的是同一个判断。
public enum FormulaSupportReason: Error, Equatable, Sendable {
    case syntax(FormulaSyntaxError)
    case function(String)
    case argumentCount(String, ClosedRange<Int>, Int)
    case unpairedArguments(function: String, leading: Int, count: Int)
    case unsupportedArrayResult(function: String)
    case definedName(String)
    /// 名称里写的是相对引用，指到哪随公式的位置变。
    case relativeDefinedName(String)
    case unknownTable(String)
    case unknownTableColumn(table: String, column: String)
    /// `[@Amount]` 这种不写表格名字的，写在了表格外面。
    case tableReferenceOutsideTable
    case missingSheet(String)
    case dynamicRange
    case unknownConditionalTarget(function: String)
    case array(CellRange?)
    case circular
    case possibleIndexCycle
    case dataTable(CellRange)
    case sharedFollower(master: CellAddress?)
    case lockedSharedGroup(CellRange)

    public var message: LocalizedStringResource {
        switch self {
        case .syntax(.unexpectedCharacter(let character)):
            "could not read the formula: unexpected character ‘\(character)’"
        case .syntax(.unexpectedToken(let token)):
            "could not read the formula: unexpected token ‘\(token)’"
        case .syntax(.unterminatedText):
            "could not read the formula: missing closing quote"
        case .syntax(.unexpectedEnd):
            "could not read the formula: unexpected end of input"
        case .syntax(.unsupported(let feature)):
            "could not read the formula: unsupported \(feature)"
        case .function(let name):
            "function \(name) is not supported yet"
        case let .argumentCount(name, range, count):
            "\(name) takes \(range.lowerBound) to \(range.upperBound) arguments, got \(count)"
        case let .unpairedArguments(name, 0, count):
            "\(name) requires arguments in pairs, got \(count) arguments"
        case let .unpairedArguments(name, leading, count):
            "\(name) requires pairs after the first \(leading) argument, got \(count) arguments"
        case .unsupportedArrayResult(let name):
            "this use of \(name) returns an array, which SkyFolio cannot calculate"
        case .definedName(let name):
            "this workbook has no table or defined name called \(name)"
        case .relativeDefinedName(let name):
            "the defined name \(name) uses a relative reference, which SkyFolio cannot calculate"
        case .unknownTable(let name):
            "this workbook has no table called \(name)"
        case let .unknownTableColumn(table, column):
            "table \(table) has no column called \(column)"
        case .tableReferenceOutsideTable:
            "a reference such as [@Amount] needs a table name outside the table"
        case .missingSheet(let name):
            "sheet \(name) is not in this workbook"
        case .dynamicRange:
            "ranges built from expressions (such as A1:INDEX(…)) are not supported yet"
        case .unknownConditionalTarget(let name):
            "\(name) cannot determine how far its target reference may extend"
        case .array(let range?):
            "array formulas are not supported yet (range \(range.a1))"
        case .array(nil):
            "array formulas are not supported yet"
        case .circular:
            "the formula is part of a circular reference"
        case .possibleIndexCycle:
            "a dynamic INDEX target in a conditional aggregate may cause a circular reference"
        case .dataTable(let range):
            "Excel what-if data table \(range.a1) cannot be recalculated or edited in SkyFolio"
        case .sharedFollower(let master?):
            "the shared formula cannot be expanded from its master at \(master.a1)"
        case .sharedFollower(nil):
            "the shared formula has no master in this sheet"
        case .lockedSharedGroup(let range):
            "members of the shared formula group in \(range.a1) can only be edited in Excel"
        }
    }

    public var english: String {
        var resource = message
        resource.locale = Locale(identifier: "en")
        return String(localized: resource)
    }
}
