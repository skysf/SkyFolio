import Foundation

// MARK: - 看和取的工具（不改工作簿）：get_status、open_file、describe_sheet、read_range、query、evaluate、export_sheet、
// show、save_copy（设计 9.2 节）。open_file 和 save_copy 不改数据但会开窗口、写文件（save_copy replace=true 还会覆盖），所以不标只读。

enum MCPReadTools {
    static func definition(for tool: MCPToolName) -> MCPToolDefinition {
        switch tool {
        case .getStatus:
            return MCPToolDefinition(
                .getStatus, title: "Get status",
                description: """
                    Gives the version and build date of the SkyFolio running on this Mac under app (answer questions \
                    about them from here; skysheet is an older name for the same value), and lists open workbooks and \
                    documents. For each workbook: path, save_state, and its sheets with their role (original data, \
                    read-only to you, or an AI sheet you may edit, with who wrote it) and used range; plus the sheet \
                    the user is looking at and their selection ("this block" or "these numbers" usually means the \
                    selection). Edits are written to the file automatically. save_state is "saved" (written to the \
                    file; save_note says what a .csv cannot hold), "saving" (being written; call again to confirm), "failed" (not in the file; save_error \
                    says why, tell the user) or "unsaved" (no file yet; ask the user to press ⌘S and pick a location). \
                    Call it first. If nothing is open, ask the user which file to use, then call open_file. The \
                    separate documents array gives titles, file types and read-only preview positions.
                    """,
                readOnly: true)
        case .openFile:
            return MCPToolDefinition(
                .openFile, title: "Open file",
                description: """
                    Opens .xlsx, .csv, .tsv, .md, .markdown, .docx, .dotx, .docm or .pdf and makes it current for its file type. A window appears \
                    but SkyFolio does not take keyboard focus. Only open paths the user gave you or tools returned. \
                    Opening a file that is already open just makes it current. Returns the same summary as get_status \
                    for that file.
                    """,
                input: MCPSchema.object(["path": MCPSchema.string("Absolute path, or starting with ~.")],
                                        required: ["path"]))
        case .describeSheet:
            return MCPToolDefinition(
                .describeSheet, title: "Describe sheet",
                description: """
                    Describes one sheet so you know where things are before reading: its used range; each table \
                    block (a header row and the rows under it, separated by empty rows) with the table name to use in \
                    query, and for each column its header, type (number, date, text, mixed), number format, count, \
                    a few sample values, and sum, min and max for numbers; Excel tables, which formulas can use by \
                    name, e.g. =SUM(Sales[Amount]); merged cells; frozen panes; column widths \
                    and row heights that differ from the default; hidden rows and columns; whether rows and columns \
                    can be inserted or deleted; how many formulas; and cells SkyFolio could not recalculate (they keep \
                    the value saved in the file).
                    """,
                input: MCPSchema.object(["sheet": MCPSchema.sheet, "workbook": MCPSchema.workbook], required: ["sheet"]),
                readOnly: true)
        case .readRange:
            return MCPToolDefinition(
                .readRange, title: "Read range",
                description: """
                    Reads a block of cells as rows. values hold full precision: numbers as numbers, dates as \
                    spreadsheet serial numbers, errors such as "#DIV/0!" as strings, empty cells as null. \
                    include=["text"] adds what each cell shows (formatted, e.g. a currency amount or a date) and \
                    include=["formulas"] adds formula text (null where there is none). At most 2,000 cells per call: \
                    for more, use query or export_sheet.
                    """,
                input: MCPSchema.object([
                    "range": MCPSchema.string("A1 range such as A1:K11, or with the sheet: Loan!A1:K11. Whole columns (C:E) read the rows in use."),
                    "sheet": MCPSchema.string("Sheet name, if range does not include it."),
                    "include": MCPSchema.array(of: MCPSchema.string("Extra", oneOf: MCPVocabulary.readExtras),
                                               "Extras to return besides values."),
                    "workbook": MCPSchema.workbook,
                ], required: ["range"]),
                readOnly: true)
        case .query:
            return MCPToolDefinition(
                .query, title: "Query with SQL",
                description: """
                    Runs one read-only SQL SELECT (SQLite) over the table blocks of the workbook. Table and column \
                    names come from describe_sheet; put them in double quotes (any language is fine). Every table \
                    also has a _row column: the sheet row of that record, so you can point formulas at it. Dates are \
                    text 'YYYY-MM-DD'; numbers are floating point, fine for sums and comparisons. For amounts that \
                    must be exact, write formulas instead. tables can name extra ranges, each read with its first \
                    row as the header. Returns at most 500 rows.
                    """,
                input: MCPSchema.object([
                    "sql": MCPSchema.string("One SELECT statement."),
                    "tables": MCPSchema.object([:], description:
                        "Optional extra tables: name -> range whose first row is the header, e.g. {\"plans\": \"Loan!A13:J26\"}."),
                    "workbook": MCPSchema.workbook,
                ], required: ["sql"]),
                readOnly: true)
        case .evaluate:
            return MCPToolDefinition(
                .evaluate, title: "Evaluate formula",
                description: """
                    Calculates one formula with SkyFolio's engine without writing it anywhere, e.g. \
                    =PMT(3.1%/12,360,-1000000) for a monthly payment, or =RATE(36,-1220.38,42318.57)*12. \
                    References such as B2 or Loan!B2 read the workbook; sheet sets where plain references point \
                    (default: the current sheet). Returns the value and how it displays; a formula that gives several \
                    values, e.g. =FILTER(Loan!A2:C9,Loan!C2:C9>0), returns all of them as rows. Use it to try a formula \
                    before writing it.
                    """,
                input: MCPSchema.object([
                    "formula": MCPSchema.string("The formula, with or without the leading =."),
                    "sheet": MCPSchema.sheet,
                    "workbook": MCPSchema.workbook,
                ], required: ["formula"]),
                readOnly: true)
        case .listFunctions:
            return MCPToolDefinition(
                .listFunctions, title: "List supported Excel functions",
                description: "Lists the functions registered in this version of SkyFolio, alphabetically and by category. Works without an open workbook.",
                readOnly: true)
        case .checkFormulas:
            return MCPToolDefinition(
                .checkFormulas, title: "Check formula compatibility",
                description: """
                    Statically checks existing formulas for unsupported features and editing restrictions before writing. \
                    It does not evaluate formulas or report ordinary runtime errors. \
                    Omit sheet to check every sheet in the current workbook. Returns sheet, cell, formula (original \
                    text without =, empty if unavailable) and reason. A data table or array is reported at its formula \
                    cell. Results follow workbook and cell order, up to 100 issues and a 32 KiB tool result per page. \
                    A field with a true fieldname_truncated flag contains a prefix. Pass next_offset as offset with \
                    the same workbook and sheet to continue. Restart after changing the workbook.
                    """,
                input: MCPSchema.object([
                    "workbook": MCPSchema.workbook, "sheet": MCPSchema.sheet,
                    "offset": MCPSchema.integer("Issues to skip. Defaults to zero.", minimum: 0),
                ]), readOnly: true)
        case .exportSheet:
            return MCPToolDefinition(
                .exportSheet, title: "Export sheet as CSV",
                description: """
                    Writes a sheet, or a range of it, to a UTF-8 CSV file in SkyFolio's cache folder and returns its \
                    local path, for Python or pandas running on this Mac. Numbers are written raw (no thousands \
                    separators; percents as fractions), dates as YYYY-MM-DD, formulas as their values; the first row \
                    is written as it is (usually the header). Bring results back with add_sheet from_csv or \
                    write_cells. Never change the user's own files with other programs.
                    """,
                input: MCPSchema.object([
                    "sheet": MCPSchema.sheet,
                    "range": MCPSchema.string("Optional A1 range; default: the sheet's used range."),
                    "workbook": MCPSchema.workbook,
                ], required: ["sheet"]),
                readOnly: true)
        case .show:
            return MCPToolDefinition(
                .show, title: "Show the user",
                description: """
                    Points the user at something: switches the window to the sheet, selects the range, and brings \
                    that window to the front without taking keyboard focus from the app the user is typing in. \
                    Pass document or block to bring a preview forward. Markdown scrolls to the block and PDF to its page. Word brings the system preview forward. \
                    Changes no data. Use it at the end to show your results.
                    """,
                input: MCPSchema.object([
                    "sheet": MCPSchema.sheet,
                    "range": MCPSchema.string("Optional A1 range to select."),
                    "workbook": MCPSchema.workbook,
                    "document": MCPDocumentTools.document,
                    "block": MCPSchema.string("Document block id, e.g. b12, t2 or f1."),
                ]),
                readOnly: true)
        case .saveCopy:
            return MCPToolDefinition(
                .saveCopy, title: "Save a copy or save over a file",
                description: """
                    Saves the workbook to a file: .xlsx keeps every sheet; .csv holds one sheet (sheet, or the one \
                    the user is looking at). By default the destination must be a new file. With replace=true it \
                    overwrites an existing file, including the workbook's own file (like pressing Cmd+S); use it to \
                    save back to the user's file or over a file the user named. Every overwrite is a step in \
                    SkyFolio's version history, so the user can go back. It refuses with a conflict, changing \
                    nothing, when another app changed the file or another SkyFolio window has changes not yet in it. \
                    The open window keeps working on its own file.
                    """,
                input: MCPSchema.object([
                    "path": MCPSchema.string("Absolute file path ending in .xlsx or .csv."),
                    "replace": MCPSchema.boolean("Overwrite the file if it exists. Default false."),
                    "sheet": MCPSchema.string("For .csv: which sheet to save."),
                    "workbook": MCPSchema.workbook,
                ], required: ["path"]),
                // replace=true 会盖掉已有文件（MCP 的 destructiveHint）。
                destructive: true)
        default:
            preconditionFailure("\(tool) is not a read tool")
        }
    }
}
