import AppKit
import Darwin
import SkyDocs
import SkySheetCore
import SkySheetFiles
import SkySheetMCPKit

/// 工作区与项目相关的 MCP 工具实现：`list_workspace`、`create_file`、`manage_workspace`。
/// 默认 L2（只读浏览 + 项目内安全新建不覆盖）；L3 放开项目管理与删除（删除前必须用户确认并移入废纸篓）。
@MainActor
enum AIWorkspaceTools {
    enum DeletionConfirmation: Sendable, Equatable {
        case approved
        case declined
        case noVisibleWindow
    }

    struct DeletionRequest: Sendable {
        let client: String
        let projectName: String
        let url: URL
        let isDirectory: Bool
        let timeoutSeconds: TimeInterval
    }

    private struct ValidatedDeletionTarget: Sendable {
        let owningProject: WorkspaceProject
        let targetURL: URL
        let entryCanonical: String
        let targetCanonical: String
        let identity: FileSystemIdentity
        let isDirectory: Bool
    }

    /// helper 的 socket 读超时为 120 秒；排队与确认总时限留足回写余量，防止请求已超时后仍弹确认框。
    static var requestTimeoutSeconds: TimeInterval = 105
    static var confirmationTimeoutSeconds: TimeInterval = 60

    /// 测试中可替换；生产环境只在已有可见窗口时弹出非阻塞 sheet 确认，后台唤起无窗口时直接拒绝。
    static var confirmDeletion: @MainActor (DeletionRequest) async -> DeletionConfirmation = { request in
        await presentDeletionConfirmation(request)
    }

    static var store: WorkspaceStore { WorkspaceController.shared.store }

    // MARK: - list_workspace

    static func list(_ arguments: AIToolArguments) async throws -> AIToolResult {
        let limit = min(200, max(1, try arguments.int("limit") ?? 100))
        let query = try arguments.string("query")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let queryLower = (query?.isEmpty == false) ? query?.lowercased() : nil
        let projectQuery = try arguments.string("project")
        let currentStore = store
        _ = await currentStore.probeICloudRoot()

        // 把递归目录扫描移出主线程；指定 project 时先解析并仅扫描目标项目，避免被无关的慢速云盘或网络目录拖住。
        let payload: [String: JSONValue] = try await Task.detached(priority: .userInitiated) {
            let snap = currentStore.snapshot

            if let projectQuery, !projectQuery.isEmpty {
                let project: WorkspaceProject
                do { project = try currentStore.resolveProject(projectQuery) }
                catch { throw AIToolError(error.localizedDescription) }
                let scan: WorkspaceScanResult
                do {
                    scan = try currentStore.scanEntries(in: project, recursive: true)
                } catch {
                    throw AIToolError(error.localizedDescription)
                }
                let targetCount = scan.entries.filter { !$0.isFolder }.count
                let projectsJSON: [JSONValue] = snap.projects.map { item in
                    var obj: [String: JSONValue] = [
                        "id": .string(item.id.uuidString),
                        "name": .string(item.name),
                        "path": .string(item.path),
                        "storage": .string(item.storage.rawValue),
                    ]
                    if item.id == project.id {
                        obj["file_count"] = .number(Double(targetCount))
                        if scan.truncated { obj["file_count_truncated"] = .bool(true) }
                    }
                    return .object(obj)
                }
                var entries = scan.entries.filter { !$0.isFolder }
                if let queryLower {
                    entries = entries.filter {
                        $0.name.lowercased().contains(queryLower) || $0.folderLabel.lowercased().contains(queryLower)
                    }
                }
                let truncated = scan.truncated || entries.count > limit
                return [
                    "access_level": .string(snap.mcpAccessLevel.rawValue),
                    "default_storage": .string(snap.defaultStorage.rawValue),
                    "icloud_available": .bool(currentStore.isICloudAvailable),
                    "icloud_shared_container": .bool(currentStore.isUsingSharedICloudContainer),
                    "projects": .array(projectsJSON),
                    "project": [
                        "id": .string(project.id.uuidString),
                        "name": .string(project.name),
                        "path": .string(project.path),
                        "storage": .string(project.storage.rawValue),
                    ],
                    "files": .array(entries.prefix(limit).map(Self.fileJSON)),
                    "truncated": .bool(truncated),
                ]
            }

            var scansByID: [UUID: Result<WorkspaceScanResult, Error>] = [:]
            var projectsJSON: [JSONValue] = []
            for project in snap.projects {
                let outcome = Result { try currentStore.scanEntries(in: project, recursive: true) }
                scansByID[project.id] = outcome
                var obj: [String: JSONValue] = [
                    "id": .string(project.id.uuidString),
                    "name": .string(project.name),
                    "path": .string(project.path),
                    "storage": .string(project.storage.rawValue),
                ]
                switch outcome {
                case .success(let scan):
                    let count = scan.entries.filter { !$0.isFolder }.count
                    obj["file_count"] = .number(Double(count))
                    if scan.truncated { obj["file_count_truncated"] = .bool(true) }
                case .failure(let error):
                    obj["error"] = .string(error.localizedDescription)
                }
                projectsJSON.append(.object(obj))
            }

            var result: [String: JSONValue] = [
                "access_level": .string(snap.mcpAccessLevel.rawValue),
                "default_storage": .string(snap.defaultStorage.rawValue),
                "icloud_available": .bool(currentStore.isICloudAvailable),
                "icloud_shared_container": .bool(currentStore.isUsingSharedICloudContainer),
                "projects": .array(projectsJSON),
            ]

            if let queryLower {
                var byPath: [String: WorkspaceFileEntry] = [:]
                var anyTruncated = false
                for entry in currentStore.listRecents(pinnedOnly: false) {
                    byPath[entry.id] = entry
                }
                for project in snap.projects {
                    if let scan = try? scansByID[project.id]?.get() {
                        if scan.truncated { anyTruncated = true }
                        for entry in scan.entries where !entry.isFolder {
                            if byPath[entry.id] == nil { byPath[entry.id] = entry }
                        }
                    }
                }
                let matched = byPath.values
                    .filter { $0.name.lowercased().contains(queryLower) || $0.folderLabel.lowercased().contains(queryLower) }
                    .sorted { lhs, rhs in
                        if lhs.pinned != rhs.pinned { return lhs.pinned }
                        let leftDate = lhs.modifiedAt ?? .distantPast
                        let rightDate = rhs.modifiedAt ?? .distantPast
                        if leftDate != rightDate { return leftDate > rightDate }
                        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                    }
                result["matches"] = .array(matched.prefix(limit).map(Self.fileJSON))
                result["truncated"] = .bool(anyTruncated || matched.count > limit)
                return result
            }

            let pinned = currentStore.listRecents(pinnedOnly: true)
            let recents = currentStore.listRecents(pinnedOnly: false)
            result["pinned"] = .array(pinned.prefix(limit).map(Self.fileJSON))
            result["recent"] = .array(recents.prefix(limit).map(Self.fileJSON))
            return result
        }.value

        return .ok(.object(payload))
    }

    // MARK: - create_file (L2 & L3)

    static func createFile(_ arguments: AIToolArguments, client: String? = nil) async throws -> AIToolResult {
        // 先完成全部参数校验，避免非法参数在已经落盘并记入目录后才抛错。
        let projectQuery = try arguments.requiredString("project")
        let rawName = try arguments.requiredString("name")
        let kind = try resolveCreatableKind(name: rawName, explicit: try arguments.string("kind"))
        let content = try arguments.string("content")
        let shouldOpen = try arguments.bool("open") ?? true
        // 保留子目录路径组件原有的首尾空格，避免把已有目录 `" Reports"` 误写进 `"Reports"`。
        let rawSubfolder = try arguments.string("subfolder")
        let subfolder = (rawSubfolder?.isEmpty == false) ? rawSubfolder : nil

        if let content {
            guard kind != .xlsx else { throw AIToolError("content is only supported when creating a .md or .docx file.") }
            guard content.utf8.count <= 2 * 1024 * 1024 else { throw AIToolError("Markdown content exceeds the 2 MB limit.") }
        }

        let project: WorkspaceProject
        do { project = try store.resolveProject(projectQuery) }
        catch { throw AIToolError("Unknown project \"\(projectQuery)\". Call list_workspace to see registered projects.") }

        let fileName: String
        do { fileName = try BlankFileCreator.normalizedFileName(rawName, kind: kind) }
        catch { throw AIToolError(error.localizedDescription) }

        // 打开并钉住已核验项目目录的内核文件描述符，再通过 openat(..., O_CREAT|O_EXCL|O_NOFOLLOW) 原子建文件。
        let dirFD: Int32
        let verifiedDirectory: URL
        do {
            (dirFD, verifiedDirectory) = try store.openVerifiedDirectoryFD(
                in: project,
                subfolder: subfolder,
                createMissingSubfolders: true
            )
        } catch let error as WorkspaceError {
            throw AIToolError(error.localizedDescription)
        } catch {
            throw AIToolError("Invalid subfolder: paths must stay inside project \(project.name).")
        }
        defer { close(dirFD) }

        // create_file 不接收 model 参数，只记录本次请求客户端的署名，不借用其他客户端上报过的模型名。
        let authorBrand = Self.authorBrand(for: client)
        let authorship = AIAuthorship(created: .init(.ai(client: authorBrand, model: nil), date: Date()))
        let createdFile: BlankFileCreator.CreatedFile
        do {
            createdFile = try BlankFileCreator.createVerified(
                kind: kind,
                named: fileName,
                inDirectoryFD: dirFD,
                directoryURL: verifiedDirectory,
                initialMarkdown: content,
                aiAuthor: kind == .xlsx ? authorship : nil
            )
        } catch let error as WorkspaceError {
            throw AIToolError(error.localizedDescription)
        }

        // 打开或登记最近列表前，按新建文件返回的真实 inode 重新校验路径未在写入后被替换。
        let pathStillMatchesCreated: Bool = {
            guard (try? store.verifyProjectRoot(project)) != nil,
                  store.isURL(createdFile.url, inside: project),
                  let live = WorkspaceStore.lstatIdentity(atPath: createdFile.url.path),
                  !live.isSymlink,
                  live.id == createdFile.identity else {
                return false
            }
            return true
        }()

        if pathStillMatchesCreated {
            store.recordOpen(url: createdFile.url)
        }
        WorkspaceController.shared.refresh()

        var result: [String: JSONValue] = [
            "created": true,
            "path": .string(createdFile.url.path),
            "name": .string(createdFile.url.lastPathComponent),
            "kind": .string(kind.rawValue),
            "project": .string(project.name),
            "opened": .bool(false),
        ]
        if shouldOpen {
            if !pathStillMatchesCreated {
                result["open_error"] = .string(
                    "Created \(createdFile.url.lastPathComponent), but its path changed before SkyFolio could open it; refused to open a different file.")
                return .ok(.object(result))
            }
            // 若该路径在创建前就已被 NSDocumentController 里的旧内存文档占用（例如旧文件在外部被移走但标签未关），
            // 绝不能把旧文档当成刚建的新文件返回或设为当前工作簿。
            if NSDocumentController.shared.document(for: createdFile.url) != nil {
                result["open_error"] = .string(
                    "Created \(createdFile.url.lastPathComponent), but another open document in SkyFolio already uses that path; close it first to open the new file.")
                return .ok(.object(result))
            }
            do {
                let (opened, wasAlreadyOpen) = try await WorkspaceWindowController.shared.performNonInteractive {
                    try await NSDocumentController.shared.openDocument(withContentsOf: createdFile.url, display: true)
                }
                if wasAlreadyOpen {
                    result["open_error"] = .string(
                        "Created \(createdFile.url.lastPathComponent), but SkyFolio already had an older document open at that path; refused to reuse it.")
                    return .ok(.object(result))
                }
                // 打开后再确认磁盘身份一致，避免竞争窗口打开替代文件并把它设为当前文档。
                guard let liveAfterOpen = WorkspaceStore.lstatIdentity(atPath: createdFile.url.path),
                      !liveAfterOpen.isSymlink, liveAfterOpen.id == createdFile.identity else {
                    opened.close()
                    result["open_error"] = .string(
                        "Created \(createdFile.url.lastPathComponent), but its path changed while opening; closed without switching current document.")
                    return .ok(.object(result))
                }
                result["opened"] = .bool(true)
                if let workbook = opened as? WorkbookDocument {
                    AIWorkbooks.makeCurrent(workbook)
                    result["workbook"] = AIWorkbookTools.summary(workbook, current: true)
                } else if let reader = opened as? ReadOnlyDocument {
                    AIDocumentTools.makeCurrent(reader)
                    result["document"] = .object(await AIDocumentTools.summary(reader, current: true, withPosition: false))
                }
            } catch {
                // 文件已经成功写盘：保留 created: true 和路径，单独报告未能打开及原因，避免调用方重试撞上不覆盖错误。
                result["opened"] = .bool(false)
                result["open_error"] = .string(error.localizedDescription)
            }
        }
        return .ok(.object(result))
    }

    // MARK: - manage_workspace (L3 only)

    static func manage(_ arguments: AIToolArguments, client: String? = nil,
                       arrivedAt: ContinuousClock.Instant = ContinuousClock.now) async throws -> AIToolResult {
        guard store.snapshot.mcpAccessLevel.allowsManagement else {
            throw AIToolError(
                "Workspace management requires L3 access (currently L2). Ask the user to enable L3 in SkyFolio > AI Connections > MCP Access.")
        }
        let action = try arguments.requiredString("action")
        switch action {
        case "create_project":
            let name = try arguments.requiredString("name")
            let storage: WorkspaceStorageKind
            if let rawStorage = try arguments.string("storage") {
                guard let parsed = WorkspaceStorageKind(rawValue: rawStorage.lowercased()) else {
                    throw AIToolError("storage must be \"local\" or \"icloud\".")
                }
                storage = parsed
            } else {
                storage = store.snapshot.defaultStorage
            }
            if storage == .iCloud, !store.isICloudAvailable {
                _ = await store.probeICloudRoot()
                guard store.snapshot.mcpAccessLevel.allowsManagement else {
                    throw AIToolError(
                        "Workspace management requires L3 access (currently L2). Ask the user to enable L3 in SkyFolio > AI Connections > MCP Access.")
                }
            }
            do {
                let project = try store.createProjectFolder(name: name, storage: storage)
                WorkspaceController.shared.refresh()
                return .ok([
                    "created": true,
                    "project": [
                        "id": .string(project.id.uuidString),
                        "name": .string(project.name),
                        "path": .string(project.path),
                        "storage": .string(project.storage.rawValue),
                    ],
                ])
            } catch let error as WorkspaceError {
                throw AIToolError(error.localizedDescription)
            }

        case "rename_project":
            let projectQuery = try arguments.requiredString("project")
            let newName = try arguments.requiredString("new_name")
            do {
                let project = try store.resolveProject(projectQuery)
                let updated = try store.renameProject(id: project.id, newName: newName)
                WorkspaceController.shared.refresh()
                return .ok([
                    "renamed": true,
                    "project": [
                        "id": .string(updated.id.uuidString),
                        "name": .string(updated.name),
                        "path": .string(updated.path),
                        "storage": .string(updated.storage.rawValue),
                    ],
                ])
            } catch let error as WorkspaceError {
                throw AIToolError(error.localizedDescription)
            }

        case "unlink_project":
            let projectQuery = try arguments.requiredString("project")
            do {
                let project = try store.resolveProject(projectQuery)
                try store.removeProject(id: project.id)
                WorkspaceController.shared.refresh()
                return .ok([
                    "unlinked": true,
                    "project": .string(project.name),
                    "path": .string(project.path),
                    "files_kept_on_disk": true,
                ])
            } catch let error as WorkspaceError {
                throw AIToolError(error.localizedDescription)
            }

        case "delete_file":
            return try await deleteFile(arguments, client: client, arrivedAt: arrivedAt)

        default:
            throw AIToolError("Unknown manage_workspace action \"\(action)\". Use create_project, rename_project, unlink_project or delete_file.")
        }
    }

    private static func deleteFile(_ arguments: AIToolArguments, client: String?,
                                   arrivedAt: ContinuousClock.Instant) async throws -> AIToolResult {
        let rawPath = try arguments.requiredString("path")
        let projectQuery = try arguments.string("project")
        let initial = try validateDeletionTarget(rawPath: rawPath, projectQuery: projectQuery)

        // 若目标下存在未保存或自动保存失败的工作簿，直接拒绝而不再白问用户确认。
        try ensureOpenDocumentsCanBeClosedSafely(under: initial.targetURL)

        // 把路由器里的排队耗时计入请求期限：若已接近或超过 helper 读超时，不再继续弹确认框。
        let remaining = Self.remainingSeconds(since: arrivedAt, budget: requestTimeoutSeconds)
        guard remaining > 2 else {
            throw AIToolError("The deletion request timed out while waiting in queue. Ask again if you still want to delete this item.")
        }

        let request = DeletionRequest(
            client: Self.brand(for: client),
            projectName: initial.owningProject.name,
            url: initial.targetURL,
            isDirectory: initial.isDirectory,
            timeoutSeconds: min(confirmationTimeoutSeconds, remaining)
        )
        switch await confirmDeletion(request) {
        case .approved:
            break
        case .noVisibleWindow:
            throw AIToolError(
                "SkyFolio has no open workspace window to confirm deleting \(initial.targetURL.lastPathComponent). Ask the user to open SkyFolio first. Nothing was deleted.")
        case .declined:
            throw AIToolError("The user declined to move \(initial.targetURL.lastPathComponent) to the Trash. Nothing was deleted.")
        }

        // 先复核期限、权限、对象身份与文档可关闭性，但不提前关闭标签；
        // 仅在受协调的 .forDeleting 临界区内成功移入废纸篓后，才卸载并关闭受影响的已开文档。
        guard Self.remainingSeconds(since: arrivedAt, budget: requestTimeoutSeconds) > 0 else {
            throw AIToolError("The deletion request timed out before it could be executed. Ask again if you still want to delete this item.")
        }
        let postApproval = try validateDeletionTarget(rawPath: rawPath, projectQuery: projectQuery)
        try ensureSameTarget(postApproval, as: initial)
        let affected = affectedOpenDocuments(under: postApproval.targetURL)
        let affectedWorkbooks = affected.compactMap { $0 as? WorkbookDocument }
        let affectedMarkdown = affected.compactMap { $0 as? MarkdownDocument }
        let affectedPDFs = affected.compactMap { $0 as? SkyPDFDocument }
        let affectedWord = affected.compactMap { $0 as? WordDocument }
        // 在最后一次安全检查之前即暂停受影响工作簿的新编辑，防止后台文件协调等待期间产生未保存输入并在回收后丢失；
        // 只要检查或回收失败，立即恢复可编辑状态和 FilePresenter。
        for doc in affectedWorkbooks { doc.session?.isEditingLocked = true }
        for doc in affectedMarkdown { doc.lockEditing(true) }
        for doc in affectedPDFs { doc.session?.isLocked = true }
        for doc in affectedWord { doc.editor?.setLocked(true) }

        let targetStore = store
        let timeoutBudget = requestTimeoutSeconds
        let targetURL = postApproval.targetURL
        let trashedDest: URL?
        var presentersRemoved = false
        do {
            try ensureOpenDocumentsCanBeClosedSafely(under: postApproval.targetURL, flushPendingAutosave: true)

            // 暂时注销受影响文档的 FilePresenter，避免回收失败前提前关窗；并把文件协调和移入废纸篓放到后台线程，
            // 避免慢速 FileProvider 锁卡住主线程与不排队的 get_status。
            for doc in affected { NSFileCoordinator.removeFilePresenter(doc) }
            presentersRemoved = true

            trashedDest = try await Task.detached(priority: .userInitiated) {
                var coordError: NSError?
                var innerError: Error?
                var resultingURL: URL?
                NSFileCoordinator().coordinate(writingItemAt: targetURL, options: .forDeleting, error: &coordError) { coordinatedURL in
                    do {
                        guard Self.remainingSeconds(since: arrivedAt, budget: timeoutBudget) > 0 else {
                            throw AIToolError("The deletion request timed out before it could be executed. Nothing was deleted.")
                        }
                        let finalCheck = try Self.validateDeletionTarget(in: targetStore, rawPath: rawPath, projectQuery: projectQuery)
                        try Self.ensureSameTarget(finalCheck, as: initial)
                        guard let liveInfo = WorkspaceStore.lstatIdentity(atPath: coordinatedURL.path),
                              !liveInfo.isSymlink,
                              liveInfo.id == initial.identity,
                              liveInfo.isDirectory == initial.isDirectory else {
                            throw AIToolError("Refused: \(initial.targetURL.lastPathComponent) changed while waiting for confirmation. Nothing was deleted.")
                        }
                        var resulting: NSURL?
                        try FileManager.default.trashItem(at: coordinatedURL, resultingItemURL: &resulting)
                        resultingURL = resulting as URL?
                    } catch {
                        innerError = error
                    }
                }
                if let failure = innerError ?? coordError { throw failure }
                return resultingURL
            }.value
        } catch {
            if presentersRemoved {
                for doc in affected { NSFileCoordinator.addFilePresenter(doc) }
            }
            for doc in affectedWorkbooks { doc.session?.isEditingLocked = false }
            for doc in affectedMarkdown { doc.lockEditing(false) }
            for doc in affectedPDFs { doc.session?.isLocked = false }
            for doc in affectedWord { doc.editor?.setLocked(false) }
            throw error
        }

        // 文件已成功移入废纸篓：现在再安全卸载标签并关闭文档（detach 不提交其他无关工作簿的格内草稿）。
        for doc in affected {
            WorkspaceWindowController.shared.detach(doc)
            doc.close()
        }

        store.forgetFile(url: postApproval.targetURL)
        WorkspaceController.shared.refresh()

        var response: [String: JSONValue] = [
            "trashed": true,
            "path": .string(postApproval.targetURL.path),
            "project": .string(postApproval.owningProject.name),
        ]
        if let dest = trashedDest { response["trash_path"] = .string(dest.path) }
        return .ok(.object(response))
    }

    private nonisolated static func ensureSameTarget(_ current: ValidatedDeletionTarget, as initial: ValidatedDeletionTarget) throws {
        guard current.owningProject.id == initial.owningProject.id,
              current.entryCanonical == initial.entryCanonical,
              current.targetCanonical == initial.targetCanonical,
              current.identity == initial.identity,
              current.isDirectory == initial.isDirectory else {
            throw AIToolError("Refused: \(initial.targetURL.lastPathComponent) changed while waiting for confirmation. Nothing was deleted.")
        }
    }

    private static func validateDeletionTarget(rawPath: String, projectQuery: String?) throws -> ValidatedDeletionTarget {
        try Self.validateDeletionTarget(in: store, rawPath: rawPath, projectQuery: projectQuery)
    }

    /// 校验删除请求：L3 权限、项目根目录身份、拒绝末端软链、校验实际目录项及父目录均严格位于项目内、
    /// 保护所有（含嵌套）已登记项目根、返回目标对象真实 inode 身份。
    private nonisolated static func validateDeletionTarget(in targetStore: WorkspaceStore, rawPath: String,
                                                           projectQuery: String?) throws -> ValidatedDeletionTarget {
        guard targetStore.snapshot.mcpAccessLevel.allowsManagement else {
            throw AIToolError(
                "Workspace management requires L3 access (currently L2). Ask the user to enable L3 in SkyFolio > AI Connections > MCP Access.")
        }

        let targetURL: URL
        let owningProject: WorkspaceProject
        if let projectQuery, !projectQuery.isEmpty, !rawPath.hasPrefix("/"), !rawPath.hasPrefix("~") {
            do {
                owningProject = try targetStore.resolveProject(projectQuery)
                targetURL = try targetStore.resolveSafeSubpath(rawPath, inside: owningProject)
            } catch {
                throw AIToolError(error.localizedDescription)
            }
        } else {
            let expanded = (rawPath as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else {
                throw AIToolError("Pass an absolute path or provide both project and relative path.")
            }
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            // 先对原路径做 lstat：如果末端就是软链接（例如项目外的软链指向项目内文件），直接拒绝。
            guard let rawInfo = WorkspaceStore.lstatIdentity(atPath: url.path) else {
                throw AIToolError("There is no file or folder at \(url.path).")
            }
            guard !rawInfo.isSymlink else {
                throw AIToolError("Refused: delete_file does not delete symbolic links.")
            }
            // 按实际要回收的目录项所在父目录检查归属，而不是只看解析后的目标位置。
            let parentCanonical = WorkspaceStore.canonicalPath(of: url.deletingLastPathComponent())
            let entryURL = URL(fileURLWithPath: parentCanonical, isDirectory: true).appendingPathComponent(url.lastPathComponent)
            guard let project = targetStore.owningProject(for: entryURL) else {
                throw AIToolError("Refused: \(url.path) is outside all registered SkyFolio projects.")
            }
            owningProject = project
            targetURL = entryURL
        }

        let verifiedRoot: URL
        do {
            verifiedRoot = try targetStore.verifyProjectRoot(owningProject)
            // 若目标路径同时落在更深一层已登记子项目内，必须核验该子项目自身目录身份，绝不回退到外层父项目权限。
            if let deepest = targetStore.registeredProjectCovering(targetURL), deepest.id != owningProject.id {
                _ = try targetStore.verifyProjectRoot(deepest)
            }
        } catch {
            throw AIToolError(error.localizedDescription)
        }

        guard let info = WorkspaceStore.lstatIdentity(atPath: targetURL.path) else {
            throw AIToolError("There is no file or folder at \(targetURL.path).")
        }
        guard !info.isSymlink else {
            throw AIToolError("Refused: delete_file does not delete symbolic links.")
        }

        let rootCanonical = WorkspaceStore.canonicalPath(of: verifiedRoot)
        let parentCanonical = WorkspaceStore.canonicalPath(of: targetURL.deletingLastPathComponent())
        let entryCanonical = URL(fileURLWithPath: parentCanonical, isDirectory: true)
            .appendingPathComponent(targetURL.lastPathComponent)
            .standardizedFileURL.path
        let targetCanonical = WorkspaceStore.canonicalPathForExistingOrNew(targetURL)

        guard WorkspaceStore.isPath(parentCanonical, inside: rootCanonical),
              entryCanonical != rootCanonical,
              WorkspaceStore.isPath(entryCanonical, inside: rootCanonical),
              targetCanonical != rootCanonical,
              WorkspaceStore.isPath(targetCanonical, inside: rootCanonical) else {
            throw AIToolError("Refused: delete_file only removes files or subfolders strictly inside a registered project.")
        }

        // 保护所有已登记的项目根（包括嵌套在父项目里的子项目根及其上级目录）：移除项目只能用 unlink_project。
        for registered in targetStore.snapshot.projects {
            let regCanonical = WorkspaceStore.canonicalPath(of: targetStore.resolveProjectURL(registered))
            if entryCanonical == regCanonical || WorkspaceStore.isPath(regCanonical, inside: entryCanonical)
                || targetCanonical == regCanonical || WorkspaceStore.isPath(regCanonical, inside: targetCanonical) {
                throw AIToolError(
                    "Refused: \(targetURL.lastPathComponent) is or contains registered project \"\(registered.name)\". Unlink the project first.")
            }
        }

        return ValidatedDeletionTarget(
            owningProject: owningProject,
            targetURL: targetURL,
            entryCanonical: entryCanonical,
            targetCanonical: targetCanonical,
            identity: info.id,
            isDirectory: info.isDirectory
        )
    }

    private static func affectedOpenDocuments(under target: URL) -> [NSDocument] {
        let canonicalTarget = WorkspaceStore.canonicalPath(of: target)
        return NSDocumentController.shared.documents.filter { document in
            guard let fileURL = document.fileURL else { return false }
            return WorkspaceStore.isPath(WorkspaceStore.canonicalPath(of: fileURL), inside: canonicalTarget)
        }
    }

    private static func ensureOpenDocumentsCanBeClosedSafely(under target: URL, flushPendingAutosave: Bool = false) throws {
        for document in affectedOpenDocuments(under: target) {
            if let workbook = document as? WorkbookDocument {
                let name = AIWorkbooks.label(workbook)
                // 绝不替用户提交未按回车的格内草稿；只要存在编辑草稿就直接拒绝删除。
                if workbook.session?.editing != nil {
                    throw AIToolError(
                        "Refused: \"\(name)\" has an uncommitted cell edit in SkyFolio. Finish or cancel editing before deleting.")
                }
                if flushPendingAutosave, workbook.latestEdit != nil {
                    workbook.finishAutosave()
                }
                if workbook.lastSaveIssue != nil
                    || (flushPendingAutosave && workbook.latestEdit != nil)
                    || (workbook.isDocumentEdited && (flushPendingAutosave || workbook.latestEdit == nil)) {
                    throw AIToolError(
                        "Refused: \"\(name)\" has unsaved changes that have not been written to disk. Save or close it in SkyFolio before deleting.")
                }
            } else if let markdown = document as? MarkdownDocument, markdown.editor?.textView.hasMarkedText() == true {
                throw AIToolError("Refused: Finish the Markdown input before deleting this file.")
            } else if let office = document as? OfficeDocument {
                guard !office.isComposing else { throw AIToolError("Refused: Finish the Word input before deleting this file.") }
                if flushPendingAutosave { office.saving?.flush() }
                guard !office.isDocumentEdited || (!flushPendingAutosave && office.saving?.problem == nil) else {
                    throw AIToolError("Refused: \"\(office.fileURL?.lastPathComponent ?? "document")\" has unsaved changes that have not been written to disk. Save or close it in SkyFolio before deleting.")
                }
            } else if let pdf = document as? SkyPDFDocument {
                let name = pdf.fileURL?.lastPathComponent ?? "document"
                // 没打完的字还没进草稿，不替用户收尾，和表格里的格内草稿一样。
                guard pdf.session?.isEditingText != true else {
                    throw AIToolError("Refused: The user is typing in \"\(name)\" in SkyFolio. Finish the text before deleting.")
                }
                // 没导出的标注存在本机草稿里，文件从废纸篓放回来还在；存不进去的才算会丢。
                guard pdf.finishDraft() else {
                    throw AIToolError("Refused: The user's additions to \"\(name)\" could not be saved. Export or close it in SkyFolio before deleting.")
                }
            } else if document.isDocumentEdited {
                let name = document.fileURL?.lastPathComponent ?? document.displayName ?? "document"
                throw AIToolError("Refused: \"\(name)\" has unsaved changes. Save or close it in SkyFolio before deleting.")
            }
        }
    }

    /// 确认对话框中显示的请求者名：缺少客户端名时用中性提示，绝不借用其他会话留在 AISession 里的名字。
    private static func brand(for client: String?) -> String {
        if let client, !client.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return AIAuthorship.brand(ofClient: client)
        }
        return String(localized: "An AI client")
    }

    private static func authorBrand(for client: String?) -> String {
        if let client, !client.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return AIAuthorship.brand(ofClient: client)
        }
        return "AI"
    }

    private nonisolated static func remainingSeconds(since arrivedAt: ContinuousClock.Instant, budget: TimeInterval) -> TimeInterval {
        let elapsed = ContinuousClock.now - arrivedAt
        let elapsedSec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return budget - elapsedSec
    }

    private static func resolveCreatableKind(name: String, explicit: String?) throws -> CreatableFileKind {
        let ext = (name as NSString).pathExtension.lowercased()
        let inferred: CreatableFileKind? = switch ext {
        case "xlsx": .xlsx
        case "md", "markdown": .markdown
        case "docx": .word
        default: nil
        }
        if let explicit {
            guard let chosen = CreatableFileKind(rawValue: explicit.lowercased()) else {
                throw AIToolError("kind must be \"xlsx\", \"docx\" or \"md\".")
            }
            if let inferred, inferred != chosen {
                throw AIToolError("File name \"\(name)\" does not match kind \"\(explicit)\".")
            }
            return chosen
        }
        if let inferred { return inferred }
        throw AIToolError("Specify a .xlsx, .docx or .md extension in name, or pass kind (\"xlsx\", \"docx\" or \"md\").")
    }

    private nonisolated static func fileJSON(_ entry: WorkspaceFileEntry) -> JSONValue {
        var obj: [String: JSONValue] = [
            "name": .string(entry.name),
            "path": .string(entry.url.path),
            "kind": .string(entry.documentKind?.rawValue ?? entry.fileExtension),
            "folder": .string(entry.folderLabel),
            "storage": .string(entry.storage.rawValue),
            "pinned": .bool(entry.pinned),
            "openable": .bool(!entry.isPlannedFormat),
        ]
        if entry.isPlannedFormat {
            obj["note"] = .string("Opens only in a system app; not supported by open_file.")
        }
        if let date = entry.modifiedAt { obj["modified"] = .string(date.ISO8601Format()) }
        if let size = entry.fileSize { obj["size"] = .number(Double(size)) }
        return .object(obj)
    }

    /// 面向用户的非阻塞异步确认弹窗：仅在已有可见窗口时弹出 sheet，后台唤起无窗口时绝不抢前台或阻塞 runloop。
    private static func presentDeletionConfirmation(_ request: DeletionRequest) async -> DeletionConfirmation {
        guard NSApp.activationPolicy() != .prohibited else { return .declined }
        let hostWindow = [WorkspaceWindowController.shared.window, NSApp.keyWindow, NSApp.mainWindow]
            .compactMap { $0 }
            .first { $0.isVisible }
        guard let hostWindow else { return .noVisibleWindow }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Allow \(request.client) to Move to Trash?")
        alert.informativeText = String(localized: """
            \(request.client) requested to delete "\(request.url.lastPathComponent)" in project \(request.projectName).

            Path: \(request.url.path)

            SkyFolio will move it to the Trash so you can restore it if needed.
            """)
        let denyButton = alert.addButton(withTitle: String(localized: "Deny"))
        denyButton.keyEquivalent = "\u{1b}"
        let trashButton = alert.addButton(withTitle: String(localized: "Move to Trash"))
        trashButton.hasDestructiveAction = true

        NSApp.activate(ignoringOtherApps: true)

        return await withCheckedContinuation { continuation in
            final class Gate: @unchecked Sendable {
                private var settled = false
                private var continuation: CheckedContinuation<DeletionConfirmation, Never>?
                init(_ continuation: CheckedContinuation<DeletionConfirmation, Never>) { self.continuation = continuation }
                @MainActor func finish(_ outcome: DeletionConfirmation) {
                    guard !settled else { return }
                    settled = true
                    continuation?.resume(returning: outcome)
                    continuation = nil
                }
            }
            let gate = Gate(continuation)

            let timer = Timer(timeInterval: max(1, request.timeoutSeconds), repeats: false) { _ in
                MainActor.assumeIsolated {
                    if alert.window.isSheet {
                        hostWindow.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
                    }
                    gate.finish(.declined)
                }
            }
            RunLoop.main.add(timer, forMode: .common)

            alert.beginSheetModal(for: hostWindow) { response in
                timer.invalidate()
                gate.finish(response == .alertSecondButtonReturn ? .approved : .declined)
            }
        }
    }
}
