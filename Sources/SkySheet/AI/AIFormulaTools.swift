import Foundation
import SkySheetCore
import SkySheetMCPKit

enum AIFormulaTools {
    static func list() -> AIToolResult {
        let groups: [JSONValue] = FunctionLibrary.groups.map { group in
            ["category": .string(group.category), "functions": .array(group.names.map(JSONValue.string))]
        }
        return .ok(["functions": .array(FunctionLibrary.names.map(JSONValue.string)), "groups": .array(groups)])
    }

    static let responseByteLimit = 32 * 1024

    @MainActor
    static func check(_ arguments: AIToolArguments) async throws -> AIToolResult {
        let context = try AIWorkbooks.context(arguments)
        let index = try arguments.string("sheet").map(context.sheetIndex)
        let offset = try arguments.int("offset") ?? 0
        guard offset >= 0 else { throw AIToolError("offset must be zero or greater.") }

        let session = context.session
        let version = session.workbookVersion
        let workbook = context.workbook
        let issues = await session.formulaIssueCache.issues(in: workbook, version: version, sheet: index,
                                                          recalcCache: session.recalcCache)
        guard context.document.session === session, AIWorkbooks.open.contains(where: { $0 === context.document }),
              session.workbookVersion == version else {
            throw AIToolError("The workbook changed or closed while checking formulas. Start again from offset 0.")
        }
        return try page(issues, workbook: context.label, sheet: index.map { workbook.sheets[$0].name }, offset: offset)
    }

    private static func page(_ issues: [FormulaIssue], workbook: String, sheet: String?, offset: Int) throws -> AIToolResult {
        var result: [String: JSONValue] = ["total": .number(Double(issues.count)), "issues": .array([])]
        addText(workbook, as: "workbook", limit: 512, to: &result)
        if let sheet { addText(sheet, as: "sheet", limit: 512, to: &result) }
        let remaining = issues.dropFirst(offset)
        // 先为续页字段留足空间，再算 JSON 本文被 MCP 作为字符串再次转义后的实际字节数。
        if !remaining.isEmpty { result["next_offset"] = .number(Double(issues.count)) }
        var bytes = try AIToolResult.ok(.object(result)).json.encodedData().count
        var rows: [JSONValue] = []
        for issue in remaining.prefix(100) {
            var row: [String: JSONValue] = ["cell": .string(issue.address.a1)]
            addText(issue.sheetName, as: "sheet", limit: 512, to: &row)
            addText(issue.source, as: "formula", limit: 2048, to: &row)
            addText(issue.reasons.map(\.english).joined(separator: ". "), as: "reason", limit: 1024, to: &row)
            let item = JSONValue.object(row)
            let rowBytes = try JSONValue.string(item.encodedString()).encodedData().count - 2
            let addedBytes = rowBytes + (rows.isEmpty ? 0 : 1)
            guard bytes + addedBytes <= responseByteLimit else { break }
            bytes += addedBytes
            rows.append(item)
        }
        guard remaining.isEmpty || !rows.isEmpty else { throw AIToolError("The first formula issue exceeds the response size limit.") }
        result["issues"] = .array(rows)
        let next = offset + rows.count
        result["next_offset"] = next < issues.count ? .number(Double(next)) : nil
        return .ok(.object(result))
    }

    private static func addText(_ value: String, as key: String, limit: Int, to result: inout [String: JSONValue]) {
        let bytes = value.utf8
        guard var end = bytes.index(bytes.startIndex, offsetBy: limit, limitedBy: bytes.endIndex), end < bytes.endIndex else {
            result[key] = .string(value)
            return
        }
        // 避免从 UTF-8 字符的中间截断，导致返回片段带上原文没有的替换字符。
        while bytes[end] & 0xC0 == 0x80 { bytes.formIndex(before: &end) }
        result[key] = .string(String(decoding: bytes[..<end], as: UTF8.self))
        result[key + "_truncated"] = true
    }
}
