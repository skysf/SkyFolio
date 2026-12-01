import Darwin
import Foundation

/// 管理工作区项目清单、最近打开、置顶、本机 / iCloud 路径选择与项目边界校验。
/// 不依赖 AppKit / SwiftUI，供 Mac、iPad、iPhone 和自检程序共用。
public final class WorkspaceStore: @unchecked Sendable {
    public static let maxRecents = 100
    public static let maxScanEntries = 2_000
    /// 每次扫描实际枚举目录项的总预算（包含非表格文件与子目录），防止扫描巨型共享目录长时间占住磁盘和 MCP 队列。
    public static let maxVisitedItems = 5_000
    public static let maxScanDepth = 6
    public static let iCloudContainerID = "iCloud.ai.skylu.skyfolio"

    public let catalogURL: URL
    public let localRootURL: URL

    private let lock = NSLock()
    private var _iCloudRootURL: URL?
    private var _isSharedICloudContainer: Bool
    private var hasProbedICloud: Bool
    private let iCloudWasInjected: Bool
    private var catalog: WorkspaceCatalog
    private var catalogLoadFailed: Bool
    private let fallbackStorage: WorkspaceStorageKind

    /// 初始化时绝不在调用线程（通常是主线程）同步调用 `url(forUbiquityContainerIdentifier:)`，
    /// 先以本机目录快速就绪，再通过 `probeICloudRoot()` 在后台线程探测 iCloud 容器。
    public init(catalogURL: URL? = nil, localRootURL: URL? = nil, iCloudRootURL: URL?? = nil) {
        let resolvedCatalog = catalogURL ?? Self.defaultCatalogURL()
        let resolvedLocal = localRootURL ?? Self.defaultLocalRootURL()
        self.catalogURL = resolvedCatalog
        self.localRootURL = resolvedLocal
        if let injected = iCloudRootURL {
            self._iCloudRootURL = injected
            self._isSharedICloudContainer = injected != nil
            self.hasProbedICloud = true
            self.iCloudWasInjected = true
        } else {
            self._iCloudRootURL = nil
            self._isSharedICloudContainer = false
            self.hasProbedICloud = false
            self.iCloudWasInjected = false
        }
        let initialDefault: WorkspaceStorageKind = self._iCloudRootURL != nil ? .iCloud : .local
        self.fallbackStorage = initialDefault
        let loaded = Self.loadCatalog(from: resolvedCatalog, fallbackStorage: initialDefault)
        self.catalog = loaded.catalog
        self.catalogLoadFailed = loaded.loadFailed
    }

    public var iCloudRootURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return _iCloudRootURL
    }

    /// Mac 端是否命中了与 iOS/iPadOS 共用的 `iCloud.ai.skylu.skyfolio` 容器；若退回到通用 `iCloud Drive/SkyFolio` 则为 false。
    public var isUsingSharedICloudContainer: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isSharedICloudContainer
    }

    public var iCloudStorageLabel: String {
        isUsingSharedICloudContainer
            ? WorkspaceStorageKind.iCloud.label
            : String(localized: "iCloud Drive (Mac Folder)")
    }

    public var snapshot: WorkspaceCatalog {
        lock.lock()
        defer { lock.unlock() }
        return catalog
    }

    public var isICloudAvailable: Bool { iCloudRootURL != nil }

    /// 在后台线程探测系统 iCloud 容器目录并更新可用状态，避免首次启动在主线程等待 iCloud 守护进程。
    @discardableResult
    public func probeICloudRoot(force: Bool = false) async -> URL? {
        if iCloudWasInjected { return iCloudRootURL }
        let alreadyProbed = lock.withLock { hasProbedICloud && !force }
        if alreadyProbed { return iCloudRootURL }
        let discovered = await Task.detached(priority: .utility) {
            Self.detectICloudLocation()
        }.value
        lock.withLock {
            _iCloudRootURL = discovered?.url
            _isSharedICloudContainer = discovered?.isSharedContainer ?? false
            hasProbedICloud = true
        }
        return discovered?.url
    }

    public func defaultFolder(for storage: WorkspaceStorageKind) -> URL? {
        switch storage {
        case .local: localRootURL
        case .iCloud: iCloudRootURL
        }
    }

    /// 识别某个路径属于 iCloud Drive 还是本机存储（包含开启「桌面与文稿同步」后的 ubiquitous 目录）。
    public func classifyStorage(for url: URL) -> WorkspaceStorageKind {
        let resolved = Self.canonicalPath(of: url)
        if let icloud = iCloudRootURL {
            let icloudRoot = Self.canonicalPath(of: icloud)
            if Self.isPath(resolved, inside: icloudRoot) { return .iCloud }
            let cloudDocs = icloud.deletingLastPathComponent()
            if Self.isPath(resolved, inside: Self.canonicalPath(of: cloudDocs)) { return .iCloud }
        }
        if resolved.contains("/Library/Mobile Documents/") || resolved.contains("/com~apple~CloudDocs/") { return .iCloud }
        if (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true { return .iCloud }
        return .local
    }

    // MARK: - 设置项

    public func setDefaultStorage(_ storage: WorkspaceStorageKind) throws {
        if storage == .iCloud, !isICloudAvailable { throw WorkspaceError.icloudUnavailable }
        try mutate { $0.defaultStorage = storage }
    }

    public func setMCPAccessLevel(_ level: MCPProjectAccessLevel) throws {
        try mutate { $0.mcpAccessLevel = level }
    }

    // MARK: - 项目管理

    @discardableResult
    public func createProjectFolder(name: String, storage: WorkspaceStorageKind) throws -> WorkspaceProject {
        let clean = try Self.validateSingleComponent(name)
        guard let root = defaultFolder(for: storage) else { throw WorkspaceError.icloudUnavailable }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = root.appendingPathComponent(clean, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return try linkProjectFolder(url: folder, displayName: clean, storage: storage)
    }

    @discardableResult
    public func linkProjectFolder(url: URL, displayName: String? = nil,
                                  storage: WorkspaceStorageKind? = nil, bookmark: Data? = nil) throws -> WorkspaceProject {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let standardized = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw WorkspaceError.folderNotFound(standardized.path)
        }
        // 拒绝把符号链接直接登记为项目根：一律按解析后的真实目录和它的 inode 绑定授权。
        let canonicalURL = standardized.resolvingSymlinksInPath().standardizedFileURL
        let canonical = canonicalURL.path
        guard canonical != "/" else { throw WorkspaceError.cannotLinkRoot }
        guard let identity = Self.lstatIdentity(atPath: canonical), identity.isDirectory else {
            throw WorkspaceError.folderNotFound(canonical)
        }
        let name = try Self.validateSingleComponent(displayName ?? standardized.lastPathComponent)
        let resolvedStorage = storage ?? classifyStorage(for: canonicalURL)
        let localRootCanonical = Self.canonicalPath(of: localRootURL)
        let relativeLocal: String? = {
            guard Self.isPath(canonical, inside: localRootCanonical), canonical != localRootCanonical else { return nil }
            let prefix = localRootCanonical.hasSuffix("/") ? localRootCanonical : localRootCanonical + "/"
            guard canonical.hasPrefix(prefix) else { return nil }
            return String(canonical.dropFirst(prefix.count))
        }()

        return try mutate { catalog in
            if let existing = catalog.projects.first(where: {
                ($0.identity != nil && $0.identity == identity.id)
                    || Self.canonicalPath(of: resolveProjectURL($0)) == canonical
            }) {
                throw WorkspaceError.duplicateProject(existing.name)
            }
            let project = WorkspaceProject(name: name, path: canonical, storage: resolvedStorage,
                                           identity: identity.id, bookmark: bookmark,
                                           relativeToLocalRoot: relativeLocal)
            catalog.projects.append(project)
            return project
        }
    }

    @discardableResult
    public func renameProject(id: UUID, newName: String) throws -> WorkspaceProject {
        let clean = try Self.validateSingleComponent(newName)
        return try mutate { catalog in
            guard let index = catalog.projects.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.projectNotFound(id.uuidString)
            }
            catalog.projects[index].name = clean
            return catalog.projects[index]
        }
    }

    public func removeProject(id: UUID) throws {
        try mutate { catalog in
            guard let index = catalog.projects.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.projectNotFound(id.uuidString)
            }
            catalog.projects.remove(at: index)
        }
    }

    /// 仅在用户显式通过系统文件夹选择器重新选中目录后调用：把失效项目的路径、inode 身份和书签更新为新授权目录。
    @discardableResult
    public func reauthorizeProject(id: UUID, url: URL, bookmark: Data? = nil) throws -> WorkspaceProject {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let standardized = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw WorkspaceError.folderNotFound(standardized.path)
        }
        let canonicalURL = standardized.resolvingSymlinksInPath().standardizedFileURL
        let canonical = canonicalURL.path
        guard canonical != "/" else { throw WorkspaceError.cannotLinkRoot }
        guard let identity = Self.lstatIdentity(atPath: canonical), identity.isDirectory else {
            throw WorkspaceError.folderNotFound(canonical)
        }
        let resolvedStorage = classifyStorage(for: canonicalURL)
        let localRootCanonical = Self.canonicalPath(of: localRootURL)
        let relativeLocal: String? = {
            guard Self.isPath(canonical, inside: localRootCanonical), canonical != localRootCanonical else { return nil }
            let prefix = localRootCanonical.hasSuffix("/") ? localRootCanonical : localRootCanonical + "/"
            guard canonical.hasPrefix(prefix) else { return nil }
            return String(canonical.dropFirst(prefix.count))
        }()

        return try mutate { catalog in
            guard let index = catalog.projects.firstIndex(where: { $0.id == id }) else {
                throw WorkspaceError.projectNotFound(id.uuidString)
            }
            if let conflict = catalog.projects.first(where: {
                $0.id != id && (($0.identity != nil && $0.identity == identity.id) || Self.canonicalPath(of: resolveProjectURL($0)) == canonical)
            }) {
                throw WorkspaceError.duplicateProject(conflict.name)
            }
            catalog.projects[index].path = canonical
            catalog.projects[index].storage = resolvedStorage
            catalog.projects[index].identity = identity.id
            catalog.projects[index].bookmark = bookmark
            catalog.projects[index].relativeToLocalRoot = relativeLocal
            return catalog.projects[index]
        }
    }

    /// 核对项目根路径仍然指向最初授权的真实目录（没有被移走、也没有被替换成指向别处的符号链接或同名目录）。
    @discardableResult
    public func verifyProjectRoot(_ project: WorkspaceProject) throws -> URL {
        let url = resolveProjectURL(project)
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let path = url.standardizedFileURL.path
        guard let info = Self.lstatIdentity(atPath: path) else {
            throw WorkspaceError.folderNotFound(path)
        }
        guard info.isDirectory, !info.isSymlink else {
            throw WorkspaceError.projectRootChanged(project.name)
        }
        if let expected = project.identity, expected != info.id {
            throw WorkspaceError.projectRootChanged(project.name)
        }
        return url.standardizedFileURL
    }

    /// 打开并钉住已核验项目目录（及可选相对子目录）的文件描述符，用于 `openat` 原子建文件，防止路径校验后目录被替换。
    /// 调用方负责 `close(fd)`。
    public func openVerifiedDirectoryFD(in project: WorkspaceProject, subfolder: String? = nil,
                                        createMissingSubfolders: Bool = false) throws -> (fd: Int32, url: URL) {
        let rootURL = resolveProjectURL(project)
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }

        let rootPath = rootURL.standardizedFileURL.path
        let rootFD = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            let err = errno
            if err == ELOOP || err == ENOTDIR { throw WorkspaceError.projectRootChanged(project.name) }
            throw WorkspaceError.folderNotFound(rootPath)
        }

        var st = stat()
        guard fstat(rootFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            close(rootFD)
            throw WorkspaceError.projectRootChanged(project.name)
        }
        let actualIdentity = FileSystemIdentity(
            device: UInt64(bitPattern: Int64(st.st_dev)),
            inode: UInt64(st.st_ino)
        )
        if let expected = project.identity, expected != actualIdentity {
            close(rootFD)
            throw WorkspaceError.projectRootChanged(project.name)
        }

        guard let subfolder, !subfolder.isEmpty else {
            return (rootFD, rootURL.standardizedFileURL)
        }
        guard !subfolder.hasPrefix("/"), !subfolder.hasPrefix("~"), !subfolder.contains("\0") else {
            close(rootFD)
            throw WorkspaceError.outsideProject
        }

        // 先完整校验所有路径组件再开始遍历或创建，避免后段非法时把前段新建目录留在磁盘上。
        let parts = subfolder.split(separator: "/").map(String.init)
        var validatedParts: [String] = []
        validatedParts.reserveCapacity(parts.count)
        for part in parts {
            guard part != ".", part != ".." else {
                close(rootFD)
                throw WorkspaceError.outsideProject
            }
            do {
                validatedParts.append(try Self.validateExistingPathComponent(part))
            } catch {
                close(rootFD)
                throw error
            }
        }

        let otherProjects = snapshot.projects.filter { $0.id != project.id }
        let rootCaseSensitive = Self.volumeIsCaseSensitive(for: rootURL)

        var currentFD = rootFD
        var currentURL = rootURL.standardizedFileURL
        var currentCanonicalURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        for validated in validatedParts {
            var nextFD = openat(currentFD, validated, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0, errno == ENOENT, createMissingSubfolders {
                if mkdirat(currentFD, validated, 0o755) != 0, errno != EEXIST {
                    let err = errno
                    close(currentFD)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }
                nextFD = openat(currentFD, validated, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard nextFD >= 0 else {
                let err = errno
                close(currentFD)
                if err == ELOOP || err == ENOTDIR { throw WorkspaceError.outsideProject }
                throw WorkspaceError.folderNotFound(currentURL.appendingPathComponent(validated).path)
            }
            let nextURL = currentURL.appendingPathComponent(validated, isDirectory: true).standardizedFileURL
            let nextCanonicalURL = currentCanonicalURL.appendingPathComponent(validated, isDirectory: true).standardizedFileURL
            // 途经单独登记的子项目目录时同步核验其 inode 身份，防止子项目被同名目录替换后绕过保护。
            if let childProject = otherProjects.first(where: { other in
                let otherURL = resolveProjectURL(other).standardizedFileURL
                let sensitive = rootCaseSensitive && Self.volumeIsCaseSensitive(for: otherURL)
                return Self.pathEquals(nextURL.path, other.path, caseSensitive: sensitive)
                    || Self.pathEquals(nextURL.path, otherURL.path, caseSensitive: sensitive)
                    || Self.pathEquals(nextCanonicalURL.path, other.path, caseSensitive: sensitive)
                    || Self.pathEquals(nextCanonicalURL.path, otherURL.path, caseSensitive: sensitive)
            }) {
                var stepStat = stat()
                guard fstat(nextFD, &stepStat) == 0, (stepStat.st_mode & S_IFMT) == S_IFDIR else {
                    close(currentFD)
                    close(nextFD)
                    throw WorkspaceError.projectRootChanged(childProject.name)
                }
                let stepID = FileSystemIdentity(
                    device: UInt64(bitPattern: Int64(stepStat.st_dev)),
                    inode: UInt64(stepStat.st_ino)
                )
                if let expected = childProject.identity, expected != stepID {
                    close(currentFD)
                    close(nextFD)
                    throw WorkspaceError.projectRootChanged(childProject.name)
                }
            }
            close(currentFD)
            currentFD = nextFD
            currentURL = nextURL
            currentCanonicalURL = nextCanonicalURL
        }
        return (currentFD, currentURL.standardizedFileURL)
    }

    /// 解析项目书签（移动端持久化文件夹授权）或相对应用本机根目录的可迁移路径（兼容 iOS 容器 UUID 变化）。
    public func resolveProjectURL(_ project: WorkspaceProject) -> URL {
        if let bookmark = project.bookmark, let resolved = Self.resolveBookmark(bookmark) {
            return resolved
        }
        if let rel = project.relativeToLocalRoot, !rel.isEmpty {
            return localRootURL.appendingPathComponent(rel, isDirectory: true).standardizedFileURL
        }
        return project.url
    }

    /// 按路径或名字查找已登记的项目：绝对路径按原样保留首尾空格（如 `"Notes "`），只对显示名查询去掉首尾空白。
    public func resolveProject(_ query: String) throws -> WorkspaceProject {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceError.projectNotFound(query)
        }
        let projects = snapshot.projects
        let rawExpanded = (query as NSString).expandingTildeInPath
        if rawExpanded.hasPrefix("/") {
            let rawURL = URL(fileURLWithPath: rawExpanded).standardizedFileURL
            let rawTarget = Self.canonicalPath(of: rawURL)
            if let exact = projects.first(where: {
                let resolved = resolveProjectURL($0).standardizedFileURL
                return $0.path == rawURL.path
                    || resolved.path == rawURL.path
                    || Self.canonicalPath(of: resolved) == rawTarget
                    || Self.canonicalPath(of: $0.url) == rawTarget
            }) {
                return exact
            }
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let byName = projects.filter { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }
        if byName.count == 1 { return byName[0] }
        if let byID = projects.first(where: { $0.id.uuidString.caseInsensitiveCompare(trimmed) == .orderedSame }) { return byID }
        throw WorkspaceError.projectNotFound(query)
    }

    /// 查找路径（含通过 `/tmp` 等父级软链、大小写不敏感卷变体或被掉包项目根目录遍历到的路径）落入的最深已登记项目，无论其根目录当前是否有效。
    public func registeredProjectCovering(_ url: URL) -> WorkspaceProject? {
        let standardized = url.standardizedFileURL
        let canonicalTarget = Self.canonicalPathForExistingOrNew(standardized)
        let urlCaseSensitive = Self.volumeIsCaseSensitive(for: standardized)
        var ancestorPaths: [String] = [standardized.path]
        var seenAncestors: Set<String> = [standardized.path]
        var cursor = standardized
        while !cursor.path.isEmpty {
            if seenAncestors.insert(cursor.path).inserted { ancestorPaths.append(cursor.path) }
            if cursor.path != "/" {
                let parentCanonical = Self.canonicalPath(of: cursor.deletingLastPathComponent())
                let joined = URL(fileURLWithPath: parentCanonical)
                    .appendingPathComponent(cursor.lastPathComponent)
                    .standardizedFileURL.path
                if seenAncestors.insert(joined).inserted { ancestorPaths.append(joined) }
            }
            if cursor.path == "/" { break }
            let parent = cursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return snapshot.projects
            .filter { project in
                let resolvedURL = resolveProjectURL(project).standardizedFileURL
                let caseSensitive = urlCaseSensitive && Self.volumeIsCaseSensitive(for: resolvedURL)
                // 经旧登记路径或其父级软链遍历进项目路径时（遵循卷大小写规则），无论根目录当前是否失效都要命中，交由上层核验并拦截。
                if ancestorPaths.contains(where: {
                    Self.pathEquals($0, project.path, caseSensitive: caseSensitive)
                        || Self.pathEquals($0, resolvedURL.path, caseSensitive: caseSensitive)
                })
                    || Self.isPath(standardized.path, inside: project.path, caseSensitive: caseSensitive)
                    || Self.isPath(standardized.path, inside: resolvedURL.path, caseSensitive: caseSensitive) {
                    return true
                }
                // 仅在项目根目录身份核验通过后，才按其真实规范路径做归属匹配；
                // 绝不把失效项目的符号链接目标文件夹误判成已登记项目而拒绝用户的正常外部路径访问。
                guard let verifiedRoot = try? verifyProjectRoot(project) else { return false }
                let accessed = verifiedRoot.startAccessingSecurityScopedResource()
                defer { if accessed { verifiedRoot.stopAccessingSecurityScopedResource() } }
                let canonicalRoot = Self.canonicalPath(of: verifiedRoot)
                return ancestorPaths.contains(where: { Self.pathEquals($0, canonicalRoot, caseSensitive: caseSensitive) })
                    || Self.isPath(canonicalTarget, inside: canonicalRoot, caseSensitive: caseSensitive)
            }
            .max { resolveProjectURL($0).path.count < resolveProjectURL($1).path.count }
    }

    /// 查找某个目录本身是否对应另一个单独登记的嵌套子项目（按所在卷的大小写规则匹配）。
    private func registeredChildProject(at directory: URL, excluding parentID: UUID) -> WorkspaceProject? {
        let standardized = directory.standardizedFileURL
        let canonicalParent = Self.canonicalPath(of: standardized.deletingLastPathComponent())
        let joined = URL(fileURLWithPath: canonicalParent)
            .appendingPathComponent(standardized.lastPathComponent)
            .standardizedFileURL.path
        let dirCaseSensitive = Self.volumeIsCaseSensitive(for: standardized)
        return snapshot.projects.first { other in
            guard other.id != parentID else { return false }
            let resolvedURL = resolveProjectURL(other).standardizedFileURL
            let sensitive = dirCaseSensitive && Self.volumeIsCaseSensitive(for: resolvedURL)
            return Self.pathEquals(standardized.path, other.path, caseSensitive: sensitive)
                || Self.pathEquals(standardized.path, resolvedURL.path, caseSensitive: sensitive)
                || Self.pathEquals(joined, other.path, caseSensitive: sensitive)
                || Self.pathEquals(joined, resolvedURL.path, caseSensitive: sensitive)
        }
    }

    /// 查找某个文件归属的已登记且根目录身份仍然有效的项目（按路径最深匹配，支持嵌套目录）。
    /// 若最深匹配的嵌套子项目本身已经失效，直接返回 nil，绝不回退到外层父项目授权。
    public func owningProject(for url: URL) -> WorkspaceProject? {
        guard let deepest = registeredProjectCovering(url) else { return nil }
        guard isURL(url, inside: deepest) else { return nil }
        return deepest
    }

    // MARK: - 最近打开与置顶

    public func recordOpen(url: URL, bookmark: Data? = nil, now: Date = Date()) {
        guard url.isFileURL else { return }
        let standardized = url.standardizedFileURL.path
        let storage = classifyStorage(for: url)
        let fileID = Self.lstatIdentity(atPath: standardized)?.id
        // 显式打开新位置后按当前路径重算项目归属：移出项目到独立目录的文件保留置顶但清除旧 projectID；
        // 仍留在已失效项目路径里的文件保留对应 projectID，不降级成独立文件。
        let updatedProjectID = owningProject(for: url)?.id ?? registeredProjectCovering(url)?.id
        _ = try? mutate { catalog in
            let existingIndex = Self.findRecentIndex(in: catalog.recents, path: standardized,
                                                     identity: fileID, bookmark: bookmark)
            let existing = existingIndex.map { catalog.recents[$0] }
            let wasPinned = existing?.pinned ?? false
            let keptBookmark = bookmark ?? existing?.bookmark
            let keptIdentity = fileID ?? existing?.identity
            if let existingIndex { catalog.recents.remove(at: existingIndex) }
            catalog.recents.removeAll { $0.path == standardized }
            catalog.recents.insert(
                WorkspaceRecentItem(path: standardized, storage: storage, pinned: wasPinned,
                                    lastOpened: now, bookmark: keptBookmark, identity: keptIdentity,
                                    projectID: updatedProjectID),
                at: 0
            )
            let pinned = catalog.recents.filter(\.pinned)
            let unpinned = catalog.recents.filter { !$0.pinned }.prefix(max(0, Self.maxRecents - pinned.count))
            catalog.recents = (pinned + unpinned).sorted { $0.lastOpened > $1.lastOpened }
        }
    }

    @discardableResult
    public func togglePin(url: URL, bookmark: Data? = nil, now: Date = Date()) -> Bool {
        let standardized = url.standardizedFileURL.path
        let storage = classifyStorage(for: url)
        let fileID = Self.lstatIdentity(atPath: standardized)?.id
        let updatedProjectID = owningProject(for: url)?.id ?? registeredProjectCovering(url)?.id
        return (try? mutate { catalog in
            if let index = Self.findRecentIndex(in: catalog.recents, path: standardized,
                                                identity: fileID, bookmark: bookmark) {
                catalog.recents[index].path = standardized
                catalog.recents[index].storage = storage
                catalog.recents[index].pinned.toggle()
                if let bookmark { catalog.recents[index].bookmark = bookmark }
                if let fileID { catalog.recents[index].identity = fileID }
                catalog.recents[index].projectID = updatedProjectID
                return catalog.recents[index].pinned
            }
            catalog.recents.insert(
                WorkspaceRecentItem(path: standardized, storage: storage, pinned: true,
                                    lastOpened: now, bookmark: bookmark, identity: fileID,
                                    projectID: updatedProjectID),
                at: 0
            )
            return true
        }) ?? false
    }

    /// 先按路径匹配，再按文件 inode 身份或书签解析结果匹配，确保文件改名/移动后仍命中原置顶记录而不产生重复项。
    private static func findRecentIndex(in items: [WorkspaceRecentItem], path: String,
                                        identity: FileSystemIdentity?, bookmark: Data?) -> Int? {
        if let idx = items.firstIndex(where: { $0.path == path }) { return idx }
        if let identity, let idx = items.firstIndex(where: { $0.identity == identity }) { return idx }
        if let bookmark, let idx = items.firstIndex(where: { $0.bookmark == bookmark }) { return idx }
        for (idx, item) in items.enumerated() {
            guard let existingBookmark = item.bookmark, let resolved = Self.resolveBookmark(existingBookmark) else { continue }
            let accessed = resolved.startAccessingSecurityScopedResource()
            defer { if accessed { resolved.stopAccessingSecurityScopedResource() } }
            let resolvedPath = resolved.standardizedFileURL.path
            if resolvedPath == path { return idx }
            if let identity, Self.lstatIdentity(atPath: resolvedPath)?.id == identity { return idx }
        }
        return nil
    }

    public func forgetFile(url: URL) {
        let canonical = Self.canonicalPathForExistingOrNew(url)
        let standardized = url.standardizedFileURL.path
        _ = try? mutate { catalog in
            catalog.recents.removeAll { item in
                item.path == standardized || Self.canonicalPathForExistingOrNew(item.url) == canonical
            }
        }
    }

    // MARK: - 扫描与查询

    /// 列出项目文件夹下的子目录和支持的文件，并返回是否因上限截断。
    public func scanEntries(in project: WorkspaceProject, subfolder: String? = nil,
                            recursive: Bool = false) throws -> WorkspaceScanResult {
        let rootURL = try verifyProjectRoot(project)
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }

        let rootCanonical = Self.canonicalPath(of: rootURL)
        let directory: URL
        if let subfolder, !subfolder.isEmpty {
            directory = try resolveSafeSubpath(subfolder, inside: project)
        } else {
            directory = rootURL
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            throw WorkspaceError.folderNotFound(directory.path)
        }
        let pinnedSet = Set(snapshot.recents.filter(\.pinned).map(\.path))
        var entries: [WorkspaceFileEntry] = []
        var visited = 0
        var truncated = false
        try scan(directory: directory, project: project, rootCanonical: rootCanonical, relativePrefix: subfolder ?? "",
                 recursive: recursive, depth: 0, pinned: pinnedSet, visited: &visited,
                 into: &entries, truncated: &truncated)
        let sorted = entries.sorted { lhs, rhs in
            if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return WorkspaceScanResult(entries: sorted, truncated: truncated)
    }

    public func listEntries(in project: WorkspaceProject, subfolder: String? = nil,
                            recursive: Bool = false) throws -> [WorkspaceFileEntry] {
        try scanEntries(in: project, subfolder: subfolder, recursive: recursive).entries
    }

    /// 列出所有最近文件（可只取置顶）；先恢复带书签的项目目录作用域，再恢复单文件书签，确保移动端直接置顶的项目文件重启后可见。
    public func listRecents(pinnedOnly: Bool = false) -> [WorkspaceFileEntry] {
        let snap = snapshot
        var scopedProjectURLs: [URL] = []
        for project in snap.projects where project.bookmark != nil {
            let resolved = resolveProjectURL(project)
            if resolved.startAccessingSecurityScopedResource() {
                scopedProjectURLs.append(resolved)
            }
        }
        defer {
            for url in scopedProjectURLs { url.stopAccessingSecurityScopedResource() }
        }

        let items = pinnedOnly ? snap.recents.filter(\.pinned) : snap.recents
        return items.compactMap { item in
            let url = item.bookmark.flatMap(Self.resolveBookmark) ?? item.url
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
            guard let category = WorkspaceFileCategory.category(for: url) else { return nil }
            // 若记录源自已登记项目（按记录的 projectID 或登记路径判断），项目根目录身份失效时绝不降级成独立文件返回。
            let associatedProject: WorkspaceProject? = {
                if let pid = item.projectID, let matched = snap.projects.first(where: { $0.id == pid }) {
                    return matched
                }
                return registeredProjectCovering(url)
            }()
            if let associatedProject {
                guard (try? verifyProjectRoot(associatedProject)) != nil, isURL(url, inside: associatedProject) else {
                    return nil
                }
            }
            let project = associatedProject ?? owningProject(for: url)
            let label = folderLabel(for: url, project: project)
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return WorkspaceFileEntry(
                url: url,
                name: url.lastPathComponent,
                fileExtension: url.pathExtension.lowercased(),
                category: category,
                documentKind: DocumentKind(url: url),
                isFolder: false,
                projectID: project?.id,
                folderLabel: label,
                storage: project?.storage ?? item.storage,
                modifiedAt: values?.contentModificationDate ?? item.lastOpened,
                fileSize: values?.fileSize.map(Int64.init),
                pinned: item.pinned,
                bookmark: item.bookmark
            )
        }
    }

    /// 合并最近记录、项目文件与默认目录中的支持文件，同时回传扫描是否被上限截断。
    public func scanAllKnownFiles(includeDefaultFolders: Bool = true) -> WorkspaceScanResult {
        var byPath: [String: WorkspaceFileEntry] = [:]
        var truncated = false
        for entry in listRecents() {
            byPath[entry.id] = entry
        }
        let snap = snapshot
        for project in snap.projects {
            if let scan = try? scanEntries(in: project, recursive: true) {
                if scan.truncated { truncated = true }
                for entry in scan.entries where !entry.isFolder {
                    if byPath[entry.id] == nil { byPath[entry.id] = entry }
                }
            }
        }
        if includeDefaultFolders {
            var defaultRoots: [(WorkspaceStorageKind, URL)] = [(.local, localRootURL)]
            if let iCloudRootURL { defaultRoots.append((.iCloud, iCloudRootURL)) }
            let resourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
            for (storage, root) in defaultRoots {
                let items = (try? FileManager.default.contentsOfDirectory(
                    at: root, includingPropertiesForKeys: Array(resourceKeys),
                    options: [.skipsHiddenFiles])) ?? []
                let pinnedSet = Set(snap.recents.filter(\.pinned).map(\.path))
                for url in items {
                    let values = try? url.resourceValues(forKeys: resourceKeys)
                    guard values?.isDirectory != true, let category = WorkspaceFileCategory.category(for: url) else { continue }
                    let standardized = url.standardizedFileURL
                    if byPath[standardized.path] == nil {
                        byPath[standardized.path] = WorkspaceFileEntry(
                            url: standardized,
                            name: standardized.lastPathComponent,
                            fileExtension: standardized.pathExtension.lowercased(),
                            category: category,
                            documentKind: DocumentKind(url: standardized),
                            isFolder: false,
                            projectID: nil,
                            folderLabel: storage.label,
                            storage: storage,
                            modifiedAt: values?.contentModificationDate,
                            fileSize: values?.fileSize.map(Int64.init),
                            pinned: pinnedSet.contains(standardized.path)
                        )
                    }
                }
            }
        }
        let sorted = byPath.values.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            let leftDate = lhs.modifiedAt ?? .distantPast
            let rightDate = rhs.modifiedAt ?? .distantPast
            if leftDate != rightDate { return leftDate > rightDate }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return WorkspaceScanResult(entries: sorted, truncated: truncated)
    }

    /// 仅读取应用本机默认根目录第一层的支持文件（不解析外部书签或云盘），供移动端首帧即时展示并随后由后台全量刷新补齐。
    public func listLocalRootFiles() -> [WorkspaceFileEntry] {
        let resourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
        let pinnedSet = Set(snapshot.recents.filter(\.pinned).map(\.path))
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: localRootURL, includingPropertiesForKeys: Array(resourceKeys), options: [.skipsHiddenFiles]
        ) else { return [] }
        var entries: [WorkspaceFileEntry] = []
        for file in items {
            let values = try? file.resourceValues(forKeys: resourceKeys)
            if values?.isDirectory == true { continue }
            guard let category = WorkspaceFileCategory.category(for: file) else { continue }
            let standardized = file.standardizedFileURL
            entries.append(WorkspaceFileEntry(
                url: standardized,
                name: standardized.lastPathComponent,
                fileExtension: standardized.pathExtension.lowercased(),
                category: category,
                documentKind: DocumentKind(url: standardized),
                isFolder: false,
                projectID: nil,
                folderLabel: WorkspaceStorageKind.local.label,
                storage: .local,
                modifiedAt: values?.contentModificationDate,
                fileSize: values?.fileSize.map(Int64.init),
                pinned: pinnedSet.contains(standardized.path)
            ))
        }
        return entries.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            let leftDate = lhs.modifiedAt ?? .distantPast
            let rightDate = rhs.modifiedAt ?? .distantPast
            if leftDate != rightDate { return leftDate > rightDate }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    public func listAllKnownFiles(includeDefaultFolders: Bool = true) -> [WorkspaceFileEntry] {
        scanAllKnownFiles(includeDefaultFolders: includeDefaultFolders).entries
    }

    // MARK: - 路径边界安全

    /// 验证目标路径是否严格位于已登记且根目录身份未变的项目中，且路径上不存在悬空符号链接。
    public func isURL(_ url: URL, inside project: WorkspaceProject) -> Bool {
        guard let rootURL = try? verifyProjectRoot(project) else { return false }
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
        if Self.containsDanglingSymlink(url) { return false }
        let rootCanonical = Self.canonicalPath(of: rootURL)
        let targetCanonical = Self.canonicalPathForExistingOrNew(url)
        return Self.isPath(targetCanonical, inside: rootCanonical)
    }

    /// 校验并返回项目内相对子路径的安全绝对 URL。禁止 `..`、绝对路径、符号链接逃逸（含悬空软链）及已掉包的项目根目录。
    /// 保留磁盘上已有路径组件的首尾空格，不把 `" Reports"` 改写成 `"Reports"`。
    public func resolveSafeSubpath(_ relative: String, inside project: WorkspaceProject) throws -> URL {
        let rootURL = try verifyProjectRoot(project)
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
        guard !relative.isEmpty else { return rootURL }
        guard !relative.hasPrefix("/"), !relative.hasPrefix("~"), !relative.contains("\0") else {
            throw WorkspaceError.outsideProject
        }
        let rootCanonical = Self.canonicalPath(of: rootURL)
        let parts = relative.split(separator: "/").map(String.init)
        var current = rootURL
        for part in parts {
            guard part != ".", part != ".." else { throw WorkspaceError.outsideProject }
            let validated = try Self.validateExistingPathComponent(part)
            current = current.appendingPathComponent(validated)
            if let info = Self.lstatIdentity(atPath: current.path), info.isSymlink {
                let target = Self.canonicalPathForExistingOrNew(current)
                guard FileManager.default.fileExists(atPath: current.path),
                      Self.isPath(target, inside: rootCanonical) else {
                    throw WorkspaceError.outsideProject
                }
            }
            if let childProject = registeredChildProject(at: current, excluding: project.id) {
                _ = try verifyProjectRoot(childProject)
            }
        }
        guard isURL(current, inside: project) else { throw WorkspaceError.outsideProject }
        return current.standardizedFileURL
    }

    /// 校验已有路径中的单级目录/文件名：拒绝非法字符与纯空白，但保留真实存在的首尾空格。
    public static func validateExistingPathComponent(_ raw: String) throws -> String {
        guard !raw.isEmpty,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              raw != ".", raw != "..", !raw.hasPrefix("."),
              !raw.contains("/"), !raw.contains(":"), !raw.contains("\0") else {
            throw WorkspaceError.invalidName(raw)
        }
        return raw
    }

    /// 校验用户输入的新建文件或项目名：去掉首尾空白后不许为空、`.`、`..`、包含 `/`、`:`、空字符或以 `.` 开头。
    public static func validateSingleComponent(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.hasPrefix("."),
              !trimmed.contains("/"), !trimmed.contains(":"), !trimmed.contains("\0") else {
            throw WorkspaceError.invalidName(raw)
        }
        return trimmed
    }

    public static func lstatIdentity(atPath path: String) -> (id: FileSystemIdentity, isDirectory: Bool, isSymlink: Bool)? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let mode = info.st_mode & S_IFMT
        return (
            FileSystemIdentity(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino)),
            mode == S_IFDIR,
            mode == S_IFLNK
        )
    }

    public static func canonicalPath(of url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// 检查路径及其祖先中是否存在悬空符号链接（`lstat` 为软链但目标不存在）。
    public static func containsDanglingSymlink(_ url: URL) -> Bool {
        var cursor = url.standardizedFileURL
        while !cursor.path.isEmpty {
            if let info = lstatIdentity(atPath: cursor.path), info.isSymlink,
               !FileManager.default.fileExists(atPath: cursor.path) {
                return true
            }
            if cursor.path == "/" { break }
            let parent = cursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return false
    }

    public static func canonicalPathForExistingOrNew(_ url: URL) -> String {
        var current = url.standardizedFileURL
        for _ in 0..<16 {
            if FileManager.default.fileExists(atPath: current.path) {
                return canonicalPath(of: current)
            }
            var pending: [String] = []
            var cursor = current
            var followedDanglingLink = false
            while !FileManager.default.fileExists(atPath: cursor.path) {
                // 区分悬空符号链接与尚未创建的普通目录项：展开悬空链接的目标再继续判断，绝不把它留在项目路径里。
                if let info = lstatIdentity(atPath: cursor.path), info.isSymlink,
                   let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: cursor.path) {
                    let base = destination.hasPrefix("/")
                        ? URL(fileURLWithPath: destination)
                        : cursor.deletingLastPathComponent().appendingPathComponent(destination)
                    var rebuilt = base.standardizedFileURL
                    for component in pending.reversed() {
                        rebuilt = rebuilt.appendingPathComponent(component)
                    }
                    current = rebuilt.standardizedFileURL
                    followedDanglingLink = true
                    break
                }
                if cursor.path == "/" { break }
                let parent = cursor.deletingLastPathComponent().standardizedFileURL
                if parent.path == cursor.path { break }
                pending.append(cursor.lastPathComponent)
                cursor = parent
            }
            if followedDanglingLink { continue }
            var resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
            for component in pending.reversed() {
                resolved = resolved.appendingPathComponent(component)
            }
            return resolved.standardizedFileURL.path
        }
        return current.standardizedFileURL.path
    }

    private static func volumeIsCaseSensitive(for url: URL) -> Bool {
        var cursor = url.standardizedFileURL
        while !cursor.path.isEmpty {
            if let values = try? cursor.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
               let sensitive = values.volumeSupportsCaseSensitiveNames {
                return sensitive
            }
            if cursor.path == "/" { break }
            let parent = cursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return false
    }

    public static func pathEquals(_ lhs: String, _ rhs: String, caseSensitive: Bool = true) -> Bool {
        if caseSensitive { return lhs == rhs }
        return lhs.compare(rhs, options: .caseInsensitive) == .orderedSame
    }

    /// 按目录边界判断包含关系，避免 `/tmp/proj` 误匹配 `/tmp/proj2`。
    public static func isPath(_ candidate: String, inside root: String, caseSensitive: Bool = true) -> Bool {
        if pathEquals(candidate, root, caseSensitive: caseSensitive) { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        if caseSensitive { return candidate.hasPrefix(prefix) }
        return candidate.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
    }

    public static func makeBookmark(for url: URL) -> Data? {
        #if os(iOS)
        return try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        return try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    public static func resolveBookmark(_ data: Data) -> URL? {
        var stale = false
        #if os(iOS)
        return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        #else
        return try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        #endif
    }

    // MARK: - 内部实现

    private func scan(directory: URL, project: WorkspaceProject, rootCanonical: String, relativePrefix: String,
                      recursive: Bool, depth: Int, pinned: Set<String>, visited: inout Int,
                      into entries: inout [WorkspaceFileEntry], truncated: inout Bool) throws {
        if depth > Self.maxScanDepth {
            truncated = true
            return
        }
        if entries.count >= Self.maxScanEntries || visited >= Self.maxVisitedItems {
            truncated = true
            return
        }
        // 使用 POSIX opendir/readdir 惰性逐项枚举并在读取单项元数据前消耗预算，避免大目录一次性载入全部条目。
        guard let dirStream = opendir(directory.path) else {
            let err = errno
            if depth == 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(err)) }
            truncated = true
            return
        }
        defer { closedir(dirStream) }

        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        while let entryPtr = readdir(dirStream) {
            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if entries.count >= Self.maxScanEntries || visited >= Self.maxVisitedItems {
                truncated = true
                break
            }
            visited += 1
            if name.hasPrefix(".") { continue }

            let standardized = directory.appendingPathComponent(name).standardizedFileURL
            let resolved = Self.canonicalPath(of: standardized)
            guard Self.isPath(resolved, inside: rootCanonical) else { continue }
            let values = try? standardized.resourceValues(forKeys: keys)
            let isSymlink = values?.isSymbolicLink == true
            if isSymlink {
                var targetIsDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: resolved, isDirectory: &targetIsDir),
                      !targetIsDir.boolValue else { continue }
            }
            let isDirectory = !isSymlink && values?.isDirectory == true
            if isDirectory {
                // 扫描父项目遇到单独登记的子项目目录时，必须核验子项目自身根目录身份；若子项目已掉包失效，跳过该目录不把替代文件冒充为父项目文件。
                if let childProject = registeredChildProject(at: standardized, excluding: project.id),
                   (try? verifyProjectRoot(childProject)) == nil {
                    truncated = true
                    continue
                }
                let label = relativePrefix.isEmpty ? project.name : "\(project.name) / \(relativePrefix)"
                if !recursive {
                    entries.append(WorkspaceFileEntry(
                        url: standardized,
                        name: standardized.lastPathComponent,
                        fileExtension: "",
                        category: nil,
                        documentKind: nil,
                        isFolder: true,
                        projectID: project.id,
                        folderLabel: label,
                        storage: project.storage,
                        modifiedAt: values?.contentModificationDate,
                        fileSize: nil,
                        pinned: false
                    ))
                } else {
                    let nextPrefix = relativePrefix.isEmpty ? standardized.lastPathComponent
                        : "\(relativePrefix)/\(standardized.lastPathComponent)"
                    try scan(directory: standardized, project: project, rootCanonical: rootCanonical,
                             relativePrefix: nextPrefix, recursive: true, depth: depth + 1, pinned: pinned,
                             visited: &visited, into: &entries, truncated: &truncated)
                }
            } else if let category = WorkspaceFileCategory.category(for: standardized) {
                let label = relativePrefix.isEmpty ? project.name : "\(project.name) / \(relativePrefix)"
                entries.append(WorkspaceFileEntry(
                    url: standardized,
                    name: standardized.lastPathComponent,
                    fileExtension: standardized.pathExtension.lowercased(),
                    category: category,
                    documentKind: DocumentKind(url: standardized),
                    isFolder: false,
                    projectID: project.id,
                    folderLabel: label,
                    storage: project.storage,
                    modifiedAt: values?.contentModificationDate,
                    fileSize: values?.fileSize.map(Int64.init),
                    pinned: pinned.contains(standardized.path)
                ))
            }
        }
    }

    private func folderLabel(for url: URL, project: WorkspaceProject?) -> String {
        if let project {
            let root = Self.canonicalPath(of: resolveProjectURL(project))
            let parent = Self.canonicalPath(of: url.deletingLastPathComponent())
            if parent == root { return project.name }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if parent.hasPrefix(prefix) {
                let rel = String(parent.dropFirst(prefix.count))
                return "\(project.name) / \(rel)"
            }
            return project.name
        }
        let parentName = url.deletingLastPathComponent().lastPathComponent
        return parentName.isEmpty ? classifyStorage(for: url).label : parentName
    }

    @discardableResult
    private func mutate<T>(_ body: (inout WorkspaceCatalog) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        // 若启动时已有目录文件存在但读取失败，先重试读取；仍不可读时绝不用空目录覆盖原配置。
        if catalogLoadFailed {
            let retried = Self.loadCatalog(from: catalogURL, fallbackStorage: fallbackStorage)
            guard !retried.loadFailed else {
                throw WorkspaceError.catalogUnreadable(catalogURL.path)
            }
            catalog = retried.catalog
            catalogLoadFailed = false
        }
        var draft = catalog
        let result = try body(&draft)
        try saveCatalog(draft)
        catalog = draft
        return result
    }

    private func saveCatalog(_ value: WorkspaceCatalog) throws {
        let directory = catalogURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        try data.write(to: catalogURL, options: .atomic)
    }

    private static func loadCatalog(from url: URL, fallbackStorage: WorkspaceStorageKind) -> (catalog: WorkspaceCatalog, loadFailed: Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return (WorkspaceCatalog(defaultStorage: fallbackStorage), false)
        }
        guard let data = try? Data(contentsOf: url) else {
            // 文件存在但无法读取（权限不足或瞬时 I/O 错误）：标记失败，禁止写回空目录覆盖原配置。
            return (WorkspaceCatalog(defaultStorage: fallbackStorage), true)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(WorkspaceCatalog.self, from: data) {
            return (decoded, false)
        }
        let backup = url.appendingPathExtension("corrupt")
        if !FileManager.default.fileExists(atPath: backup.path) {
            do {
                try FileManager.default.copyItem(at: url, to: backup)
            } catch {
                return (WorkspaceCatalog(defaultStorage: fallbackStorage), true)
            }
        }
        return (WorkspaceCatalog(defaultStorage: fallbackStorage), false)
    }

    public static func defaultCatalogURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        #if os(iOS)
        return base.appendingPathComponent("ai.skylu.skyfolio/workspace.json")
        #else
        if Bundle.main.bundleURL.pathExtension == "app", let identifier = Bundle.main.bundleIdentifier {
            return base.appendingPathComponent("\(identifier)/workspace.json")
        }
        return base.appendingPathComponent("ai.skylu.skyfolio/workspace.json")
        #endif
    }

    public static func defaultLocalRootURL() -> URL {
        #if os(iOS)
        return URL.documentsDirectory
        #else
        // 放在主目录 ~/SkyFolio，而不是 ~/Documents/SkyFolio：避免 macOS 开启「桌面与文稿文件夹」iCloud 同步后，
        // 用户明确选择「On This Mac」的新建文件仍被静默上传到 iCloud。
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("SkyFolio", isDirectory: true)
        #endif
    }

    /// Mac 与 iOS/iPadOS 共用同一个 `iCloud.ai.skylu.skyfolio` 容器的 Documents 目录；
    /// 若 Developer ID Mac 版机器上尚未出现专用容器，退回到 `iCloud Drive/SkyFolio` 并明确标为非专用容器。
    public static func detectICloudRootURL() -> URL? {
        detectICloudLocation()?.url
    }

    private static func detectICloudLocation() -> (url: URL, isSharedContainer: Bool)? {
        if let container = FileManager.default.url(forUbiquityContainerIdentifier: iCloudContainerID)
            ?? FileManager.default.url(forUbiquityContainerIdentifier: nil) {
            return (container.appendingPathComponent("Documents", isDirectory: true), true)
        }
        #if os(macOS)
        let mobileDocs = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Mobile Documents", isDirectory: true)
        let appContainerRoot = mobileDocs.appendingPathComponent("iCloud~ai~skylu~skyfolio", isDirectory: true)
        let appContainer = appContainerRoot.appendingPathComponent("Documents", isDirectory: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: appContainerRoot.path, isDirectory: &isDir), isDir.boolValue {
            return (appContainer, true)
        }
        let cloudDocs = mobileDocs.appendingPathComponent("com~apple~CloudDocs", isDirectory: true)
        if FileManager.default.fileExists(atPath: cloudDocs.path, isDirectory: &isDir), isDir.boolValue {
            return (cloudDocs.appendingPathComponent("SkyFolio", isDirectory: true), false)
        }
        #endif
        return nil
    }
}
