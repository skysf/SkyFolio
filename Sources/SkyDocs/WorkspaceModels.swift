import Foundation

/// 文件和项目存放位置：本机或 iCloud Drive（三端通过系统 iCloud Drive 原生互通）。
public enum WorkspaceStorageKind: String, Codable, CaseIterable, Sendable {
    case local
    case iCloud = "icloud"

    public var label: String {
        switch self {
        case .local:
            #if os(iOS)
            String(localized: "On This Device")
            #else
            String(localized: "On This Mac")
            #endif
        case .iCloud:
            String(localized: "iCloud Drive")
        }
    }

    public var shortLabel: String {
        switch self {
        case .local: String(localized: "Local")
        case .iCloud: String(localized: "iCloud")
        }
    }
}

/// 首页和项目内的文件类型筛选；为后续 PPT 预留 `.slides` 位置。
public enum WorkspaceFileCategory: String, CaseIterable, Codable, Sendable {
    case all
    case sheets
    case markdown
    case word
    case pdf
    case slides

    public var label: String {
        switch self {
        case .all: String(localized: "All")
        case .sheets: String(localized: "Sheets")
        case .markdown: String(localized: "Markdown")
        case .word: String(localized: "Word")
        case .pdf: String(localized: "PDF")
        case .slides: String(localized: "Slides")
        }
    }

    public static func category(for url: URL) -> WorkspaceFileCategory? {
        if let kind = DocumentKind(url: url) {
            switch kind {
            case .xlsx, .csv: return .sheets
            case .markdown: return .markdown
            case .word: return .word
            case .pdf: return .pdf
            }
        }
        let ext = url.pathExtension.lowercased()
        if ["pptx", "potx", "ppsx"].contains(ext) { return .slides }
        return nil
    }
}

/// 可以新建的空白文件类型。Word 目前只读、Slides 尚未支持，新建只开放能直接使用的格式。
public enum CreatableFileKind: String, CaseIterable, Codable, Sendable {
    case xlsx
    case word = "docx"
    case markdown = "md"

    public var fileExtension: String { rawValue }

    public var title: String {
        switch self {
        case .xlsx: String(localized: "Spreadsheet")
        case .word: String(localized: "Word Document")
        case .markdown: String(localized: "Markdown Note")
        }
    }

    public var defaultBaseName: String {
        switch self {
        case .xlsx: String(localized: "Untitled Sheet")
        case .word: String(localized: "Untitled Document")
        case .markdown: String(localized: "Untitled Note")
        }
    }
}

/// AI 通过 MCP 访问工作区的权限级别。默认 L2（只读浏览 + 项目内新建不覆盖），用户可在设置中开启 L3。
public enum MCPProjectAccessLevel: String, Codable, CaseIterable, Sendable {
    case l2 = "L2"
    case l3 = "L3"

    public var allowsManagement: Bool { self == .l3 }
}

/// 文件系统对象身份（设备号 + inode），用于将项目授权和删除确认绑定到具体对象，防止路径被调包或替换成软链。
public struct FileSystemIdentity: Codable, Equatable, Hashable, Sendable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

/// 一个工作区项目 = 一个真实文件夹（本机或 iCloud Drive）。不搬动原文件。
public struct WorkspaceProject: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var path: String
    public var storage: WorkspaceStorageKind
    public var addedAt: Date
    /// 登记时记录的目录身份，用于后续访问前核对是否仍是最初授权的文件夹。
    public var identity: FileSystemIdentity?
    /// 移动端和未来沙盒持久化文件夹访问权限的书签。
    public var bookmark: Data?
    /// 若项目位于应用本机根目录内（如 iOS Documents），保存相对路径以兼容系统更新后容器绝对路径变更。
    public var relativeToLocalRoot: String?

    public init(id: UUID = UUID(), name: String, path: String, storage: WorkspaceStorageKind,
                addedAt: Date = Date(), identity: FileSystemIdentity? = nil, bookmark: Data? = nil,
                relativeToLocalRoot: String? = nil) {
        self.id = id
        self.name = name
        self.path = URL(fileURLWithPath: path).standardizedFileURL.path
        self.storage = storage
        self.addedAt = addedAt
        self.identity = identity
        self.bookmark = bookmark
        self.relativeToLocalRoot = relativeToLocalRoot
    }

    public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
}

/// 最近打开与置顶记录（散落文件与项目文件共用）。
public struct WorkspaceRecentItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { path }
    public var path: String
    public var storage: WorkspaceStorageKind
    public var pinned: Bool
    public var lastOpened: Date
    /// 移动端外部文件提供方的持久化访问书签。
    public var bookmark: Data?
    /// 文件系统身份（设备号 + inode），用于在文件被移动或重命名后仍匹配原最近/置顶记录。
    public var identity: FileSystemIdentity?
    /// 若该文件最初属于某个已登记项目，记录项目 ID，避免项目根失效后被静默降级为独立文件绕过核验。
    public var projectID: UUID?

    public init(path: String, storage: WorkspaceStorageKind, pinned: Bool = false,
                lastOpened: Date = Date(), bookmark: Data? = nil, identity: FileSystemIdentity? = nil,
                projectID: UUID? = nil) {
        self.path = URL(fileURLWithPath: path).standardizedFileURL.path
        self.storage = storage
        self.pinned = pinned
        self.lastOpened = lastOpened
        self.bookmark = bookmark
        self.identity = identity
        self.projectID = projectID
    }

    public var url: URL { URL(fileURLWithPath: path) }
}

/// 首页列表 / 网格与 MCP 浏览共用的单条文件或子文件夹视图模型。
public struct WorkspaceFileEntry: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { url.standardizedFileURL.path }
    public let url: URL
    public let name: String
    public let fileExtension: String
    public let category: WorkspaceFileCategory?
    public let documentKind: DocumentKind?
    public let isFolder: Bool
    public let projectID: UUID?
    public let folderLabel: String
    public let storage: WorkspaceStorageKind
    public let modifiedAt: Date?
    public let fileSize: Int64?
    public let pinned: Bool
    public let bookmark: Data?

    public var isPlannedFormat: Bool { category == .slides }

    public init(url: URL, name: String, fileExtension: String, category: WorkspaceFileCategory?,
                documentKind: DocumentKind?, isFolder: Bool, projectID: UUID?, folderLabel: String,
                storage: WorkspaceStorageKind, modifiedAt: Date?, fileSize: Int64?, pinned: Bool,
                bookmark: Data? = nil) {
        self.url = url
        self.name = name
        self.fileExtension = fileExtension
        self.category = category
        self.documentKind = documentKind
        self.isFolder = isFolder
        self.projectID = projectID
        self.folderLabel = folderLabel
        self.storage = storage
        self.modifiedAt = modifiedAt
        self.fileSize = fileSize
        self.pinned = pinned
        self.bookmark = bookmark
    }
}

/// 扫描项目的结果，显式标明是否因条目数或深度上限提前截断。
public struct WorkspaceScanResult: Sendable {
    public let entries: [WorkspaceFileEntry]
    public let truncated: Bool

    public init(entries: [WorkspaceFileEntry], truncated: Bool) {
        self.entries = entries
        self.truncated = truncated
    }
}

/// 持久化到 `workspace.json` 的全部工作区状态。
public struct WorkspaceCatalog: Codable, Equatable, Sendable {
    public var projects: [WorkspaceProject]
    public var recents: [WorkspaceRecentItem]
    public var defaultStorage: WorkspaceStorageKind
    public var mcpAccessLevel: MCPProjectAccessLevel

    public init(projects: [WorkspaceProject] = [], recents: [WorkspaceRecentItem] = [],
                defaultStorage: WorkspaceStorageKind = .local, mcpAccessLevel: MCPProjectAccessLevel = .l2) {
        self.projects = projects
        self.recents = recents
        self.defaultStorage = defaultStorage
        self.mcpAccessLevel = mcpAccessLevel
    }
}

public enum WorkspaceError: Error, LocalizedError, Equatable, Sendable {
    case invalidName(String)
    case outsideProject
    case projectNotFound(String)
    case projectRootChanged(String)
    case duplicateProject(String)
    case folderNotFound(String)
    case icloudUnavailable
    case alreadyExists(String)
    case cannotLinkRoot
    case catalogUnreadable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let name): String(localized: "Invalid name: \(name)")
        case .outsideProject: String(localized: "The path is outside the registered project folder.")
        case .projectNotFound(let name): String(localized: "Project not found: \(name)")
        case .projectRootChanged(let name):
            String(localized: "Project \"\(name)\" no longer points to the original authorized folder. Re-link it in SkyFolio.")
        case .duplicateProject(let name): String(localized: "This folder is already registered as project \(name).")
        case .folderNotFound(let path): String(localized: "Folder does not exist: \(path)")
        case .icloudUnavailable: String(localized: "iCloud Drive is not available on this device.")
        case .alreadyExists(let path): String(localized: "A file already exists at \(path).")
        case .cannotLinkRoot: String(localized: "Choose a specific folder rather than the root volume.")
        case .catalogUnreadable(let path):
            String(localized: "SkyFolio couldn't read its workspace catalog at \(path) and refused to overwrite it.")
        }
    }
}
