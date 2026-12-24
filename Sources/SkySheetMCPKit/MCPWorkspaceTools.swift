import Foundation

/// 工作区与项目相关的 MCP 工具定义：`list_workspace`、`create_file`、`manage_workspace`。
enum MCPWorkspaceTools {
    static func definition(for tool: MCPToolName) -> MCPToolDefinition {
        switch tool {
        case .listWorkspace:
            return MCPToolDefinition(
                .listWorkspace, title: "List workspace projects and files",
                description: """
                    Lists SkyFolio's registered project folders (with local or iCloud location), pinned files, recent \
                    files, and current MCP access level (L2 or L3). Pass project (name or path) to list files inside \
                    that project, or query to search filenames across projects and recents. Returned paths with \
                    openable: true may be passed to open_file; slides (.pptx) open only in a system app.
                    """,
                input: MCPSchema.object([
                    "project": MCPSchema.string("Optional project name or folder path to list files inside."),
                    "query": MCPSchema.string("Optional filename substring filter (case-insensitive)."),
                    "limit": MCPSchema.integer("Maximum entries to return (1-200). Default 100.", minimum: 1, maximum: 200),
                ]),
                readOnly: true)
        case .createFile:
            return MCPToolDefinition(
                .createFile, title: "Create a new file in a project",
                description: """
                    Creates a new blank .xlsx workbook, .docx Word document, .pptx presentation or .md Markdown file inside a registered SkyFolio project \
                    folder (available in L2 and L3). Refuses to overwrite existing files or write outside the project. \
                    For .xlsx, the initial sheet is created as an AI sheet so you can write into it immediately. \
                    Opens the new file in SkyFolio by default.
                    """,
                input: MCPSchema.object([
                    "project": MCPSchema.string("Registered project name or folder path from list_workspace."),
                    "name": MCPSchema.string("File name such as Budget.xlsx, Report.docx, Deck.pptx or Notes.md."),
                    "kind": MCPSchema.string("Optional file type; inferred from name if omitted.", oneOf: ["xlsx", "docx", "pptx", "md"]),
                    "subfolder": MCPSchema.string("Optional relative subfolder inside the project."),
                    "content": MCPSchema.string("Optional initial text in Markdown, for .md, .docx and .pptx files. In .pptx each # or ## heading starts a slide."),
                    "open": MCPSchema.boolean("Open the new file in SkyFolio immediately. Default true."),
                ], required: ["project", "name"]))
        case .manageWorkspace:
            return MCPToolDefinition(
                .manageWorkspace, title: "Manage projects or trash project files (L3)",
                description: """
                    Manages SkyFolio projects and deletes files inside registered projects. Requires L3 MCP access in \
                    SkyFolio settings. Actions: create_project (name, optional storage: local or icloud), \
                    rename_project (project, new_name), unlink_project (project; keeps disk files), delete_file \
                    (path inside a registered project; always asks the user to confirm and moves to Trash).
                    """,
                input: MCPSchema.object([
                    "action": MCPSchema.string("Workspace action to perform.",
                                               oneOf: ["create_project", "rename_project", "unlink_project", "delete_file"]),
                    "project": MCPSchema.string("Project name or path (for rename_project, unlink_project, or relative delete_file)."),
                    "name": MCPSchema.string("New project folder name (for create_project)."),
                    "new_name": MCPSchema.string("New display name (for rename_project)."),
                    "storage": MCPSchema.string("Storage location for create_project.", oneOf: ["local", "icloud"]),
                    "path": MCPSchema.string("File or subfolder path inside a registered project (for delete_file)."),
                ], required: ["action"]),
                destructive: true)
        default:
            preconditionFailure("\(tool) is not a workspace tool")
        }
    }
}
