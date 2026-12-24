import Foundation

// MARK: - 给 AI 的总说明（MCP 的 `instructions`）：一份目录（设计 9.4 节）
//
// 管什么：所有工具共用的东西 —— SkySheet 是什么、平常的顺序、几条要 AI **主动**做的规矩，和按需求分组的工具目录。
// 不管什么：某一个工具怎么用（写在它自己的说明里，Claude Code 用到那个工具才加载）。
//
// **Claude Code 只读前 2,048 个字符**（JavaScript 的字符串长度，超了静默截掉），Codex 要求前 512 个字符自成一体：
// 所以开头一段就是完整的最短用法。Claude Code 会话开始时只看得到工具名和这份说明，清单里的每个工具名都要在目录里
// （自检钉着：长度、开头、工具名、只用英文）。SrtFlow 的教训（设计 9.1 节第 6 条）。

public enum MCPInstructions {
    public static let text = """
    SkyFolio opens spreadsheets, Word, PowerPoint, Markdown and PDF on the user's Mac. Start with get_status or open_file. \
    Use describe_sheet, then read_range, query or evaluate. Put results in a new AI sheet with add_sheet and \
    write_cells. For documents, use describe_document and read_document. Use edit_document for Word, PowerPoint and Markdown, \
    and show to point the user to results. Use list_functions or check_formulas to check formula support.

    Rules:
    - Original sheets are read-only. To edit their data, use add_sheet copy_from=<sheet> and work in the copy.
    - Prefer formulas that refer to the original cells so the user can trace results.
    - For heavy analysis on this Mac, export_sheet gives a CSV path. Import results with add_sheet from_csv or write_cells.
    - Only open files the user named or the tools returned. Do not open, edit or save the user's spreadsheets with other programs, \
    or edit any files open in SkyFolio with other programs.
    - PDF is read-only and read by page; scanned pages have no text and are listed as unreadable. \
    Cite document block ids such as b12. Edits autosave with local version history. \
    Use undo round=true to undo a round, and save_copy replace=true only when replacing an existing workbook.
    - Project changes need L3 access. Deletion moves files to Trash only after the user approves.

    Tools by need:
    - Workspace: list_workspace, create_file, manage_workspace
    - Files: get_status, open_file, save_copy
    - Read sheets: describe_sheet, read_range, query, evaluate, export_sheet
    - Formula support: list_functions, check_formulas
    - Write AI sheets: add_sheet, write_cells, format_cells, edit_rows_columns, edit_sheet
    - Documents: describe_document, read_document, find_in_document, edit_document
    - Undo and navigation: undo, show
    """
}
