import Darwin
import SwiftUI
import UniformTypeIdentifiers
import SkyFolioTheme
import SkyDocs
import SkyMarkdown
import SkyDocumentPreview
import SkyWord
import SkySheetFiles
import QuickLook
import WebKit

@main
struct SkyFolioApp: App {
    var body: some Scene {
        WindowGroup { DocumentLibrary().tint(FolioTheme.accent.color).preferredColorScheme(Self.testScheme) }
    }

    /// 正式版不指定，跟着系统。UI 测试用它看深色：CI 的模拟器上 XCUIDevice.appearance 不起作用（iPadOS 26.5，2026-12-24）。
    private static var testScheme: ColorScheme? {
        #if DEBUG
        if ProcessInfo.processInfo.environment["SKYFOLIO_TEST_APPEARANCE"] == "dark" { return .dark }
        #endif
        return nil
    }
}

private enum MobileSection: Hashable {
    case all
    case pinned
    case project(UUID)
}

private struct MobileSessionItem: Identifiable, Equatable {
    var id: String { url.standardizedFileURL.path }
    let url: URL
    let bookmark: Data?
    let projectID: UUID?
}

private struct PendingProjectReauthorize {
    let project: WorkspaceProject
    let url: URL
    let bookmark: Data?
}

private struct MobileFolderKey: Equatable {
    let projectID: UUID
    let subfolder: String?
}

private enum MobileActiveSheet: Identifiable {
    case newFile
    case newProject
    case about

    var id: Int {
        switch self {
        case .newFile: 1
        case .newProject: 2
        case .about: 3
        }
    }
}

struct DocumentLibrary: View {
    @Environment(\.scenePhase) private var phase
    @State private var store: WorkspaceStore
    @State private var section: MobileSection = .all
    @State private var subfolder: String?
    @State private var category: WorkspaceFileCategory = .all
    @State private var searchText = ""
    @State private var projects: [WorkspaceProject] = []
    @State private var allKnownEntries: [WorkspaceFileEntry]
    @State private var pinnedEntries: [WorkspaceFileEntry] = []
    @State private var projectFolderEntries: [WorkspaceFileEntry] = []
    @State private var projectFolderKey: MobileFolderKey?
    @State private var projectRecursiveEntries: [UUID: [WorkspaceFileEntry]] = [:]
    @State private var activeProjectError: String?
    @State private var defaultStorage: WorkspaceStorageKind = .local
    @State private var iCloudAvailable = false
    @State private var scanGeneration = 0

    @State private var book: MobileWorkbook?
    @State private var document: MobileDocument?
    @State private var markdownRecoveries: [RecoveryStore.Entry] = []
    @State private var showMarkdownRecoveries = false
    @State private var recentSessionItems: [MobileSessionItem] = []
    /// 按路径缓存当前会话中已打开的工作簿实例，切换标签再切回时保留各自的撤销栈与活动工作表。
    @State private var openWorkbooks: [String: MobileWorkbook] = [:]

    @State private var picker = false
    @State private var folderPicker = false
    @State private var pendingFolderPicker = false
    @State private var relinkingProjectID: UUID?
    @State private var pendingReauthorize: PendingProjectReauthorize?
    @State private var activeSheet: MobileActiveSheet?
    @State private var opening: UUID?
    @State private var problem: String?

    init() {
        let initialStore = WorkspaceStore()
        _store = State(initialValue: initialStore)
        // 首帧直接列出应用本机 Documents 里的文件（零外部书签/网络 I/O），确保启动后立即可见可点；
        // 项目文件夹、置顶与 iCloud 条目随后由 onAppear 的后台刷新补齐。
        _allKnownEntries = State(initialValue: initialStore.listLocalRootFiles())
    }

    var body: some View {
        NavigationStack {
            Group {
                if let book {
                    VStack(spacing: 0) {
                        sessionTabStrip(currentURL: book.url)
                        WorkbookEditor(book: book, close: {
                            if book.finish() {
                                let closedKey = book.url.standardizedFileURL.path
                                openWorkbooks.removeValue(forKey: closedKey)
                                self.book = nil
                                refresh()
                            }
                        }, openDocument: { targetURL in
                            // 重载同一文件时丢弃旧缓存实例并复用其文件与父目录安全作用域，避免旧实例释放后失去写回权限。
                            if targetURL.standardizedFileURL == book.url.standardizedFileURL {
                                openWorkbooks.removeValue(forKey: targetURL.standardizedFileURL.path)
                                open(targetURL, reusingAccess: book.access, replacingEditor: true)
                            } else {
                                open(targetURL, parentScope: resolvedParentScope(forURL: targetURL), replacingEditor: true)
                            }
                        })
                        .id(ObjectIdentifier(book))
                    }
                } else if let document {
                    VStack(spacing: 0) {
                        sessionTabStrip(currentURL: document.access.url)
                        documentPreview(document).id(ObjectIdentifier(document.access))
                    }
                } else {
                    libraryHome
                }
            }
            .disabled(opening != nil)
            .overlay {
                if opening != nil {
                    ProgressView(String(localized: "Opening…"))
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            // SwiftUI 在同一视图上叠加两个 .fileImporter / .alert 时后者会覆盖前者；
            // 文件夹选择器与项目重授权提示独立挂在内层 Group，确保外层文件选择器始终正常弹出。
            .fileImporter(isPresented: $folderPicker, allowedContentTypes: [.folder]) { result in
                let relinkTarget = relinkingProjectID
                relinkingProjectID = nil
                switch result {
                case .success(let url): linkProjectFolder(url, relinkingID: relinkTarget)
                case .failure(let error) where (error as? CocoaError)?.code == .userCancelled: break
                case .failure(let error): problem = error.localizedDescription
                }
            }
            .alert(
                String(localized: "Re-authorize Project?"),
                isPresented: Binding(get: { pendingReauthorize != nil }, set: { if !$0 { pendingReauthorize = nil } })
            ) {
                Button(String(localized: "Cancel"), role: .cancel) { pendingReauthorize = nil }
                Button(String(localized: "Re-link")) {
                    guard let pending = pendingReauthorize else { return }
                    pendingReauthorize = nil
                    do {
                        let updated = try store.reauthorizeProject(id: pending.project.id, url: pending.url, bookmark: pending.bookmark)
                        section = .project(updated.id)
                        subfolder = nil
                        refresh()
                    } catch {
                        problem = error.localizedDescription
                    }
                }
            } message: {
                if let pending = pendingReauthorize {
                    Text(String(localized: "The folder for project \"\(pending.project.name)\" changed since it was linked. Re-link it to authorize the selected folder?"))
                }
            }
        }
        // 部分文件提供方只报 public.data，能否读由所选文件的扩展名和实际解析共同确定。
        .fileImporter(isPresented: $picker, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): open(url)
            case .failure(let error) where (error as? CocoaError)?.code == .userCancelled: break
            case .failure(let error): problem = error.localizedDescription
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            if pendingFolderPicker {
                pendingFolderPicker = false
                folderPicker = true
            }
        }) { sheet in
            switch sheet {
            case .newFile:
                MobileNewFileSheet(
                    projects: projects,
                    activeProjectID: activeProject?.id,
                    defaultStorage: defaultStorage,
                    iCloudAvailable: iCloudAvailable
                ) { kind, name, projectID, storage in
                    createNewFile(kind: kind, name: name, projectID: projectID, storage: storage)
                }
            case .newProject:
                MobileNewProjectSheet(
                    defaultStorage: defaultStorage,
                    iCloudAvailable: iCloudAvailable,
                    onCreate: { name, storage in
                        createProject(name: name, storage: storage)
                    },
                    onLinkExisting: {
                        relinkingProjectID = nil
                        pendingFolderPicker = true
                    }
                )
            case .about:
                MobileAbout()
            }
        }
        .onAppear {
            refresh()
            Task {
                _ = await store.probeICloudRoot()
                iCloudAvailable = store.isICloudAvailable
                refresh()
            }
        }
        .onOpenURL { url in if url.isFileURL { open(url) } }
        .onChange(of: phase) { _, next in
            if next == .background { book?.finishInBackground() }
            if next == .active, book == nil, document == nil { refresh() }
        }
        .alert(String(localized: "Couldn't Open File"), isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button(String(localized: "OK")) {}
        } message: { Text(problem ?? "") }
    }

    private var activeProject: WorkspaceProject? {
        guard case .project(let id) = section else { return nil }
        return projects.first { $0.id == id }
    }

    /// 搜索文字和类型筛选完全基于内存缓存过滤，避免每次按键同步扫盘卡住界面。
    private var visibleEntries: [WorkspaceFileEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isSearchingOrFiltering = !query.isEmpty || category != .all
        var list: [WorkspaceFileEntry]
        switch section {
        case .all:
            list = allKnownEntries
        case .pinned:
            list = pinnedEntries
        case .project(let id):
            if isSearchingOrFiltering {
                list = projectRecursiveEntries[id] ?? []
            } else if projectFolderKey == MobileFolderKey(projectID: id, subfolder: subfolder) {
                list = projectFolderEntries
            } else {
                list = []
            }
        }
        if category != .all {
            list = list.filter { !$0.isFolder && $0.category == category }
        }
        if !query.isEmpty {
            list = list.filter { $0.name.lowercased().contains(query) || $0.folderLabel.lowercased().contains(query) }
        }
        return list
    }

    private var libraryHome: some View {
        List {
            Section {
                Button { picker = true } label: {
                    Label(String(localized: "Open File…"), systemImage: "folder")
                }
                .accessibilityIdentifier("open-workbook")

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        projectChip(title: String(localized: "All Files"), icon: "clock", isSelected: section == .all) {
                            section = .all
                            subfolder = nil
                            refresh()
                        }
                        projectChip(title: String(localized: "Pinned"), icon: "star", isSelected: section == .pinned) {
                            section = .pinned
                            subfolder = nil
                            refresh()
                        }
                        ForEach(projects) { project in
                            projectChip(
                                title: project.name,
                                icon: project.storage == .iCloud ? "icloud" : "folder",
                                isSelected: section == .project(project.id)
                            ) {
                                section = .project(project.id)
                                subfolder = nil
                                refresh()
                            }
                            .contextMenu {
                                Button {
                                    relinkingProjectID = project.id
                                    folderPicker = true
                                } label: {
                                    Label(String(localized: "Re-link Folder…"), systemImage: "folder.badge.gearshape")
                                }
                                Button(role: .destructive) {
                                    unlinkProject(project)
                                } label: {
                                    Label(String(localized: "Remove from SkyFolio"), systemImage: "trash")
                                }
                            }
                        }
                        Button {
                            activeSheet = .newProject
                        } label: {
                            Label(String(localized: "Project"), systemImage: "plus")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Capsule().strokeBorder(FolioTheme.rule.color, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(WorkspaceFileCategory.allCases, id: \.self) { item in
                            Button {
                                category = item
                            } label: {
                                Text(item.label)
                                    .font(.caption.weight(category == item ? .semibold : .regular))
                                    .foregroundStyle(category == item ? FolioTheme.ink.color : FolioTheme.secondaryInk.color)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Capsule().fill(category == item ? FolioTheme.peach.color : FolioTheme.header.color))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
            }

            if let project = activeProject, let projectError = activeProjectError {
                Section(project.name) {
                    Text(projectError)
                        .font(.callout)
                        .foregroundStyle(FolioTheme.secondaryInk.color)
                    Button {
                        relinkingProjectID = project.id
                        folderPicker = true
                    } label: {
                        Label(String(localized: "Re-link Folder…"), systemImage: "folder.badge.gearshape")
                    }
                    Button(role: .destructive) {
                        unlinkProject(project)
                    } label: {
                        Label(String(localized: "Remove from SkyFolio"), systemImage: "trash")
                    }
                }
            } else if let project = activeProject,
                      searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      category == .all,
                      projectFolderKey != MobileFolderKey(projectID: project.id, subfolder: subfolder) {
                Section(sectionTitle) {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                }
            } else if !visibleEntries.isEmpty || (activeProject != nil && subfolder != nil) {
                Section(sectionTitle) {
                    if let currentSub = subfolder, !currentSub.isEmpty, activeProject != nil,
                       searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, category == .all {
                        Button {
                            navigateUpSubfolder()
                        } label: {
                            Label(String(localized: "Back"), systemImage: "chevron.left")
                                .font(.body.weight(.medium))
                                .foregroundStyle(FolioTheme.accent.color)
                        }
                    }
                    ForEach(visibleEntries) { entry in
                        Button { openEntry(entry) } label: {
                            HStack(spacing: 10) {
                                MobileFileBadge(ext: entry.isFolder ? "" : entry.fileExtension)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(FolioTheme.ink.color)
                                        .lineLimit(1)
                                    HStack(spacing: 5) {
                                        Image(systemName: entry.storage == .iCloud ? "icloud" : "internaldrive")
                                            .font(.caption2)
                                        Text(entry.folderLabel)
                                            .lineLimit(1)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(FolioTheme.secondaryInk.color)
                                }
                                Spacer()
                                if entry.isFolder {
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(FolioTheme.secondaryInk.color)
                                } else if entry.pinned {
                                    Image(systemName: "star.fill")
                                        .font(.caption)
                                        .foregroundStyle(FolioTheme.accent.color)
                                }
                            }
                        }
                        .accessibilityIdentifier("file-\(entry.name)")
                        .swipeActions(edge: .leading) {
                            if !entry.isFolder {
                                Button {
                                    _ = store.togglePin(url: entry.url, bookmark: entry.bookmark)
                                    refresh()
                                } label: {
                                    Label(entry.pinned ? String(localized: "Unpin") : String(localized: "Pin"),
                                          systemImage: entry.pinned ? "star.slash" : "star.fill")
                                }
                                .tint(FolioTheme.accent.color)
                            }
                        }
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: String(localized: "Search files…"))
        .scrollContentBackground(.hidden)
        .background(FolioTheme.paper.color)
        .navigationTitle(String(localized: "SkyFolio"))
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "About SkyFolio"), systemImage: "info.circle") { activeSheet = .about }
                    .accessibilityIdentifier("about")
            }
            ToolbarItem(placement: .primaryAction) {
                if !markdownRecoveries.isEmpty {
                    Button(String(localized: "Recovered Markdown"), systemImage: "clock.arrow.circlepath") { showMarkdownRecoveries = true }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { activeSheet = .newFile } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(String(localized: "New File"))
                .accessibilityIdentifier("new-file")
            }
        }
        .sheet(isPresented: $showMarkdownRecoveries) {
            NavigationStack {
                List(markdownRecoveries, id: \.id) { entry in
                    Button(entry.displayName) {
                        Task {
                            do {
                                let restored = try await MobileMarkdown.restoreRecovery(entry)
                                showMarkdownRecoveries = false
                                open(restored)
                            } catch { problem = error.localizedDescription }
                        }
                    }
                }
                .navigationTitle(String(localized: "Recovered Markdown"))
                .toolbar { Button(String(localized: "Done")) { showMarkdownRecoveries = false } }
            }
        }
    }

    private var sectionTitle: String {
        switch section {
        case .all:
            return String(localized: "On This Device & Projects")
        case .pinned:
            return String(localized: "Pinned")
        case .project:
            let base = activeProject?.name ?? String(localized: "Project")
            if let subfolder, !subfolder.isEmpty { return "\(base) / \(subfolder)" }
            return base
        }
    }

    private func projectChip(title: String, icon: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? FolioTheme.ink.color : FolioTheme.secondaryInk.color)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(isSelected ? FolioTheme.peach.color : FolioTheme.header.color))
        }
        .buttonStyle(.plain)
    }

    /// 同一会话里打开过多份文稿时，顶部提供一键切换条，对应方案 B 的多标签体验。
    @ViewBuilder
    private func sessionTabStrip(currentURL: URL) -> some View {
        if recentSessionItems.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(recentSessionItems) { item in
                        let active = item.url.standardizedFileURL == currentURL.standardizedFileURL
                        Button {
                            if !active { openSessionItem(item) }
                        } label: {
                            HStack(spacing: 5) {
                                MobileFileBadge(ext: item.url.pathExtension.lowercased(), compact: true)
                                Text(item.url.lastPathComponent)
                                    .font(.caption.weight(active ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(active ? FolioTheme.ink.color : FolioTheme.secondaryInk.color)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(active ? FolioTheme.peach.color : FolioTheme.paper.color))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .background(FolioTheme.header.color)
        }
    }

    private func documentPreview(_ document: MobileDocument) -> some View {
        Group {
            switch document.content {
            case .markdown(let content):
                MobileMarkdownEditor(document: content, open: { targetURL in
                    // 打开已登记外部项目内的 Markdown 相对链接时，先核验目标仍在同一项目内并延续目录安全作用域。
                    var inheritedScope: URL?
                    var inheritedProjectID: UUID?
                    if let pid = document.projectID,
                       let project = projects.first(where: { $0.id == pid }),
                       (try? store.verifyProjectRoot(project)) != nil,
                       store.isURL(targetURL, inside: project) {
                        inheritedProjectID = pid
                        inheritedScope = document.access.parentURL ?? resolvedParentScope(for: pid)
                    } else if let fallback = resolvedParentScope(forURL: targetURL) {
                        inheritedScope = fallback
                    }
                    open(targetURL, projectID: inheritedProjectID, parentScope: inheritedScope)
                }, close: { self.document = nil; refresh() })
            case .pdf(let pdf):
                MobilePDFEditor(pdf: pdf, close: { self.document = nil; refresh() })
            case .word:
                WordSystemPreview(access: document.access).accessibilityIdentifier("word-preview")
            }
        }
        .navigationTitle(document.access.url.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if case .word = document.content {
                    Button(String(localized: "Close")) { self.document = nil; refresh() }
                        .accessibilityIdentifier("close-document")
                }
            }
        }
    }

    /// 异步刷新目录快照：把文件系统递归扫描放到后台线程，界面搜索与筛选只过滤内存缓存。
    private func refresh() {
        markdownRecoveries = RecoveryStore().entries().filter { $0.textFormat != nil }
        let snap = store.snapshot
        projects = snap.projects
        defaultStorage = snap.defaultStorage
        iCloudAvailable = store.isICloudAvailable
        if case .project(let id) = section, !projects.contains(where: { $0.id == id }) {
            section = .all
            subfolder = nil
            activeProjectError = nil
        }

        scanGeneration += 1
        let generation = scanGeneration
        let targetStore = store
        let targetSection = section
        let targetSubfolder = subfolder
        let targetProjects = projects

        Task.detached(priority: .userInitiated) {
            let allEntries: [WorkspaceFileEntry]
            let pinned: [WorkspaceFileEntry]
            var folderEntries: [WorkspaceFileEntry] = []
            var recursiveForProject: (UUID, [WorkspaceFileEntry])?
            var projectError: String?

            switch targetSection {
            case .all:
                allEntries = targetStore.listAllKnownFiles(includeDefaultFolders: true)
                pinned = allEntries.filter(\.pinned)
            case .pinned:
                pinned = targetStore.listRecents(pinnedOnly: true)
                allEntries = []
            case .project(let id):
                allEntries = []
                pinned = []
                if let project = targetProjects.first(where: { $0.id == id }) {
                    do {
                        _ = try targetStore.verifyProjectRoot(project)
                        folderEntries = try targetStore.listEntries(in: project, subfolder: targetSubfolder, recursive: false)
                        let recursive = try targetStore.listEntries(in: project, recursive: true).filter { !$0.isFolder }
                        recursiveForProject = (id, recursive)
                    } catch {
                        projectError = error.localizedDescription
                    }
                }
            }

            await MainActor.run {
                guard scanGeneration == generation else { return }
                switch targetSection {
                case .all:
                    allKnownEntries = allEntries
                    pinnedEntries = pinned
                    activeProjectError = nil
                case .pinned:
                    pinnedEntries = pinned
                    activeProjectError = nil
                case .project(let id):
                    projectFolderEntries = folderEntries
                    projectFolderKey = MobileFolderKey(projectID: id, subfolder: targetSubfolder)
                    if let (recID, list) = recursiveForProject {
                        projectRecursiveEntries[recID] = list
                    }
                    activeProjectError = projectError
                }
            }
        }
    }

    private func navigateUpSubfolder() {
        guard let current = subfolder, !current.isEmpty else { return }
        var parts = current.split(separator: "/").map(String.init)
        _ = parts.popLast()
        subfolder = parts.isEmpty ? nil : parts.joined(separator: "/")
        refresh()
    }

    private func unlinkProject(_ project: WorkspaceProject) {
        do {
            try store.removeProject(id: project.id)
            if section == .project(project.id) {
                section = .all
                subfolder = nil
                activeProjectError = nil
                projectFolderKey = nil
            }
            projectRecursiveEntries.removeValue(forKey: project.id)
            refresh()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func openEntry(_ entry: WorkspaceFileEntry) {
        if let projectID = entry.projectID, let project = projects.first(where: { $0.id == projectID }) {
            do {
                _ = try store.verifyProjectRoot(project)
                guard store.isURL(entry.url, inside: project) else { throw WorkspaceError.outsideProject }
            } catch {
                problem = error.localizedDescription
                refresh()
                return
            }
        }
        if entry.isFolder {
            if let current = subfolder, !current.isEmpty {
                subfolder = current + "/" + entry.name
            } else {
                subfolder = entry.name
            }
            refresh()
            return
        }
        if entry.isPlannedFormat {
            problem = String(localized: "Built-in Slides preview is planned for a future release.")
            return
        }
        let targetURL = entry.bookmark.flatMap(WorkspaceStore.resolveBookmark) ?? entry.url
        let parentScope = resolvedParentScope(for: entry.projectID) ?? resolvedParentScope(forURL: targetURL)
        open(targetURL, bookmark: entry.bookmark, projectID: entry.projectID, parentScope: parentScope)
    }

    private static let unsavedPDF = String(localized: "Your latest PDF markups aren’t saved. Retry the save or close the PDF before opening another file.")

    private func openSessionItem(_ item: MobileSessionItem, pdfSaved: Bool = false) {
        let targetURL = item.bookmark.flatMap(WorkspaceStore.resolveBookmark) ?? item.url
        if let projectID = item.projectID, let project = projects.first(where: { $0.id == projectID }) {
            do {
                _ = try store.verifyProjectRoot(project)
                guard store.isURL(targetURL, inside: project) else { throw WorkspaceError.outsideProject }
            } catch {
                problem = error.localizedDescription
                recentSessionItems.removeAll { $0.id == item.id }
                openWorkbooks.removeValue(forKey: item.id)
                refresh()
                return
            }
        }
        // 若该工作簿仍在当前会话缓存中，先核对磁盘是否被其他设备修改：未变则直接恢复原实例（保留撤销栈与活动工作表），
        // 已变化则失效缓存并从磁盘重新加载，避免展示旧值。
        let cacheKey = targetURL.standardizedFileURL.path
        // PDF 先存好最后的标注，再照常往下走：切回工作簿要沿用原来的实例，撤销栈和活动工作表都在。
        if !pdfSaved, case .pdf(let pdf) = document?.content, openWorkbooks[cacheKey] != nil {
            let request = UUID()
            opening = request
            Task {
                let saved = await pdf.finish()
                guard opening == request else { return }
                opening = nil
                if saved { openSessionItem(item, pdfSaved: true) } else { problem = Self.unsavedPDF }
            }
            return
        }
        // 文档切换都走 open 的 Markdown、PDF 保存门槛，不能直接用工作簿缓存替换未保存的编辑器。
        if !pdfSaved, document?.content.needsSaving == true {
            let parent = resolvedParentScope(for: item.projectID) ?? resolvedParentScope(forURL: targetURL)
            open(targetURL, bookmark: item.bookmark, projectID: item.projectID, parentScope: parent)
            return
        }
        if let cached = openWorkbooks[cacheKey] {
            if cached === book { return }
            guard book?.finish() != false else { return }
            if cached.externalConflict {
                book = cached
                document = nil
                recordSessionOpen(cached.url, bookmark: item.bookmark, projectID: item.projectID)
                return
            }
            let request = UUID()
            opening = request
            let parentScope = resolvedParentScope(for: item.projectID) ?? resolvedParentScope(forURL: targetURL)
            Task {
                _ = cached.finish()
                let changed = await cached.hasExternalDiskChange()
                guard opening == request else { return }
                opening = nil
                if !changed {
                    book = cached
                    document = nil
                    recordSessionOpen(cached.url, bookmark: item.bookmark, projectID: item.projectID)
                } else {
                    openWorkbooks.removeValue(forKey: cacheKey)
                    open(targetURL, bookmark: item.bookmark, projectID: item.projectID, parentScope: parentScope)
                }
            }
            return
        }
        let parentScope = resolvedParentScope(for: item.projectID) ?? resolvedParentScope(forURL: targetURL)
        open(targetURL, bookmark: item.bookmark, projectID: item.projectID, parentScope: parentScope)
    }

    private func resolvedParentScope(for projectID: UUID?) -> URL? {
        guard let projectID, let project = projects.first(where: { $0.id == projectID }), project.bookmark != nil else {
            return nil
        }
        return store.resolveProjectURL(project)
    }

    private func resolvedParentScope(forURL url: URL) -> URL? {
        guard let project = store.owningProject(for: url), project.bookmark != nil else { return nil }
        return store.resolveProjectURL(project)
    }

    private func createNewFile(kind: CreatableFileKind, name: String, projectID: UUID?, storage: WorkspaceStorageKind) {
        do {
            let directory: URL
            var parentScope: URL?
            var scopedParent = false
            defer { if scopedParent { parentScope?.stopAccessingSecurityScopedResource() } }

            if let projectID {
                guard let project = projects.first(where: { $0.id == projectID }) else {
                    problem = WorkspaceError.projectNotFound(projectID.uuidString).localizedDescription
                    refresh()
                    return
                }
                if project.bookmark != nil {
                    let resolved = store.resolveProjectURL(project)
                    scopedParent = resolved.startAccessingSecurityScopedResource()
                    parentScope = resolved
                }
                let targetSubfolder = (projectID == activeProject?.id) ? subfolder : nil
                let (dirFD, verifiedURL) = try store.openVerifiedDirectoryFD(
                    in: project,
                    subfolder: targetSubfolder,
                    createMissingSubfolders: false
                )
                defer { close(dirFD) }
                let fileName: String
                if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let first = try BlankFileCreator.normalizedFileName(kind.defaultBaseName, kind: kind)
                    let stem = (first as NSString).deletingPathExtension
                    let ext = (first as NSString).pathExtension
                    var attempt = first
                    var index = 2
                    while FileManager.default.fileExists(atPath: verifiedURL.appendingPathComponent(attempt).path) {
                        attempt = "\(stem) \(index).\(ext)"
                        index += 1
                    }
                    fileName = attempt
                } else {
                    fileName = name
                }
                let created = try BlankFileCreator.create(kind: kind, named: fileName, inDirectoryFD: dirFD, directoryURL: verifiedURL)
                let bookmark = WorkspaceStore.makeBookmark(for: created)
                refresh()
                open(created, bookmark: bookmark, projectID: projectID, parentScope: parentScope)
                return
            } else if let root = store.defaultFolder(for: storage) {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                directory = root
                try? store.setDefaultStorage(storage)
            } else {
                problem = WorkspaceError.icloudUnavailable.localizedDescription
                return
            }

            let created: URL
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                created = try BlankFileCreator.createUnique(kind: kind, baseName: kind.defaultBaseName, in: directory)
            } else {
                created = try BlankFileCreator.create(kind: kind, named: name, in: directory)
            }
            let bookmark = WorkspaceStore.makeBookmark(for: created)
            refresh()
            open(created, bookmark: bookmark, projectID: nil, parentScope: nil)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func createProject(name: String, storage: WorkspaceStorageKind) {
        do {
            let project = try store.createProjectFolder(name: name, storage: storage)
            section = .project(project.id)
            subfolder = nil
            refresh()
        } catch {
            problem = error.localizedDescription
        }
    }

    private func linkProjectFolder(_ url: URL, relinkingID: UUID? = nil) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let bookmark = WorkspaceStore.makeBookmark(for: url)
        do {
            let project: WorkspaceProject
            if let relinkingID {
                project = try store.reauthorizeProject(id: relinkingID, url: url, bookmark: bookmark)
            } else {
                project = try store.linkProjectFolder(url: url, bookmark: bookmark)
            }
            section = .project(project.id)
            subfolder = nil
            activeProjectError = nil
            refresh()
        } catch WorkspaceError.duplicateProject {
            // 若同路径上的旧项目因 inode 变更已失效，弹确认框由用户显式同意重新授权，绝不自动转移权限。
            let canonical = WorkspaceStore.canonicalPath(of: url)
            if let stale = store.snapshot.projects.first(where: {
                WorkspaceStore.canonicalPath(of: $0.url) == canonical && (try? store.verifyProjectRoot($0)) == nil
            }) {
                pendingReauthorize = PendingProjectReauthorize(project: stale, url: url, bookmark: bookmark)
            } else {
                problem = WorkspaceError.duplicateProject(url.lastPathComponent).localizedDescription
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func open(_ url: URL, bookmark: Data? = nil, projectID: UUID? = nil,
                      parentScope: URL? = nil, reusingAccess: DocumentFileAccess? = nil,
                      replacingEditor: Bool = false) {
        guard let kind = DocumentKind(url: url) else {
            problem = String(localized: "Choose an Excel, CSV, TSV, Markdown, Word Open XML or PDF file.")
            return
        }
        guard replacingEditor || book?.finish() != false else { return }
        let request = UUID()
        let access = reusingAccess ?? DocumentFileAccess(url, parentScope: parentScope)
        let persistedBookmark = bookmark ?? WorkspaceStore.makeBookmark(for: access.url)
        let resolvedProjectID = projectID ?? store.owningProject(for: access.url)?.id
        opening = request
        Task {
            defer { if opening == request { opening = nil } }
            do {
                if case .markdown(let markdown) = document?.content, !(await markdown.finish()) {
                    problem = String(localized: "Finish or resolve the current Markdown edits before opening another file.")
                    return
                }
                if case .pdf(let pdf) = document?.content, !(await pdf.finish()) {
                    problem = Self.unsavedPDF
                    return
                }
                if kind.isWorkbook {
                    let loaded = try await MobileWorkbook.open(access)
                    if opening == request {
                        book = loaded
                        document = nil
                        openWorkbooks[access.url.standardizedFileURL.path] = loaded
                        recordSessionOpen(access.url, bookmark: persistedBookmark, projectID: resolvedProjectID)
                    }
                } else {
                    let loaded = try await MobileDocument.open(access, kind: kind, previousURL: store.previousURL(of: access.url))
                    if opening == request {
                        document = MobileDocument(access: loaded.access, content: loaded.content, projectID: resolvedProjectID)
                        book = nil
                        recordSessionOpen(access.url, bookmark: persistedBookmark, projectID: resolvedProjectID)
                    }
                }
            } catch { if opening == request { problem = error.localizedDescription } }
        }
    }

    private func recordSessionOpen(_ url: URL, bookmark: Data?, projectID: UUID?) {
        store.recordOpen(url: url, bookmark: bookmark)
        let standardized = url.standardizedFileURL
        recentSessionItems.removeAll { $0.url.standardizedFileURL == standardized }
        recentSessionItems.insert(MobileSessionItem(url: standardized, bookmark: bookmark, projectID: projectID), at: 0)
        if recentSessionItems.count > 6 {
            let kept = Array(recentSessionItems.prefix(6))
            recentSessionItems = kept
            let keptIDs = Set(kept.map(\.id))
            openWorkbooks = openWorkbooks.filter { keptIDs.contains($0.key) }
        }
    }
}

private struct MobileFileBadge: View {
    let ext: String
    var compact = false

    private var tint: Color {
        switch ext.lowercased() {
        case "xlsx", "csv", "tsv": Color(red: 0.12, green: 0.42, blue: 0.25)
        case "md", "markdown": FolioTheme.ink.color
        case "docx", "dotx", "docm": Color(red: 0.14, green: 0.33, blue: 0.64)
        case "pptx", "potx", "ppsx": Color(red: 0.75, green: 0.26, blue: 0.09)
        case "pdf": FolioTheme.accent.color
        default: FolioTheme.secondaryInk.color
        }
    }

    var body: some View {
        Text(ext.isEmpty ? "DIR" : ext.uppercased())
            .font(.system(size: compact ? 8.5 : 10, weight: .heavy, design: .rounded))
            .foregroundStyle(tint)
            .padding(.horizontal, compact ? 5 : 6)
            .padding(.vertical, compact ? 2 : 3)
            .frame(minWidth: compact ? 28 : 40)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(tint.opacity(0.13)))
    }
}

private struct MobileNewFileSheet: View {
    @Environment(\.dismiss) private var dismiss
    let projects: [WorkspaceProject]
    let activeProjectID: UUID?
    let defaultStorage: WorkspaceStorageKind
    let iCloudAvailable: Bool
    let onCreate: (CreatableFileKind, String, UUID?, WorkspaceStorageKind) -> Void

    @State private var kind: CreatableFileKind = .xlsx
    @State private var name = ""
    @State private var projectID: UUID?
    @State private var storage: WorkspaceStorageKind = .local

    var body: some View {
        NavigationStack {
            Form {
                Picker(String(localized: "Type"), selection: $kind) {
                    ForEach(CreatableFileKind.allCases, id: \.self) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)

                TextField(kind.defaultBaseName, text: $name)

                Picker(String(localized: "Save In"), selection: $projectID) {
                    Text(String(localized: "Standalone")).tag(UUID?.none)
                    ForEach(projects) { project in
                        Text("\(project.name) (\(project.storage.shortLabel))").tag(Optional(project.id))
                    }
                }

                if projectID == nil {
                    Picker(String(localized: "Location"), selection: $storage) {
                        Text(WorkspaceStorageKind.local.label).tag(WorkspaceStorageKind.local)
                        if iCloudAvailable {
                            Text(WorkspaceStorageKind.iCloud.label).tag(WorkspaceStorageKind.iCloud)
                        }
                    }
                }
            }
            .navigationTitle(String(localized: "New File"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Create")) {
                        let effectiveStorage = (storage == .iCloud && !iCloudAvailable) ? .local : storage
                        onCreate(kind, name, projectID, effectiveStorage)
                        dismiss()
                    }
                    .disabled(projectID == nil && storage == .iCloud && !iCloudAvailable)
                }
            }
            .onAppear {
                projectID = activeProjectID
                storage = iCloudAvailable ? defaultStorage : .local
            }
            .onChange(of: iCloudAvailable) { _, available in
                if !available && storage == .iCloud { storage = .local }
            }
        }
    }
}

private struct MobileNewProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    let defaultStorage: WorkspaceStorageKind
    let iCloudAvailable: Bool
    let onCreate: (String, WorkspaceStorageKind) -> Void
    let onLinkExisting: () -> Void

    @State private var name = ""
    @State private var storage: WorkspaceStorageKind = .local

    var body: some View {
        NavigationStack {
            Form {
                Section(String(localized: "Create New Project Folder")) {
                    TextField(String(localized: "Project Name"), text: $name)
                    Picker(String(localized: "Location"), selection: $storage) {
                        Text(WorkspaceStorageKind.local.label).tag(WorkspaceStorageKind.local)
                        if iCloudAvailable {
                            Text(WorkspaceStorageKind.iCloud.label).tag(WorkspaceStorageKind.iCloud)
                        }
                    }
                }

                Section {
                    Button {
                        onLinkExisting()
                        dismiss()
                    } label: {
                        Label(String(localized: "Link Existing Folder…"), systemImage: "folder.badge.plus")
                    }
                    .accessibilityIdentifier("link-project-folder")
                } footer: {
                    Text(String(localized: "Add an existing folder from iCloud Drive or On This Device as a project without moving its files."))
                }
            }
            .navigationTitle(String(localized: "Add Project"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Create")) {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        let effectiveStorage = (storage == .iCloud && !iCloudAvailable) ? .local : storage
                        onCreate(trimmed, effectiveStorage)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (storage == .iCloud && !iCloudAvailable))
                }
            }
            .onAppear { storage = iCloudAvailable ? defaultStorage : .local }
            .onChange(of: iCloudAvailable) { _, available in
                if !available && storage == .iCloud { storage = .local }
            }
        }
    }
}

private struct MobileDocument: Sendable {
    enum Content: Sendable {
        case markdown(MobileMarkdown)
        case pdf(MobilePDF)
        case word

        /// 切到别的文件之前要先把最后的改动存好。
        var needsSaving: Bool { if case .word = self { false } else { true } }
    }

    let access: DocumentFileAccess
    let content: Content
    let projectID: UUID?

    static func open(_ access: DocumentFileAccess, kind: DocumentKind, previousURL: URL?, projectID: UUID? = nil) async throws -> MobileDocument {
        if kind == .markdown {
            let content = try await MobileMarkdown.open(access)
            return MobileDocument(access: access, content: .markdown(content), projectID: projectID)
        }
        if kind == .pdf {
            let content = try await MobilePDF.open(access, previousURL: previousURL)
            // 已经开着的那份直接沿用，画面、撤销和滚动位置都不动。
            return MobileDocument(access: content.access, content: .pdf(content), projectID: projectID)
        }
        try await Task.detached(priority: .userInitiated) {
            let bytes = try access.read { try DocumentBytes.read($0, limit: DocxReader.byteLimit) }
            _ = try DocxReader.read(bytes)
        }.value
        return MobileDocument(access: access, content: .word, projectID: projectID)
    }
}

private struct WordSystemPreview: UIViewControllerRepresentable {
    let access: DocumentFileAccess

    func makeCoordinator() -> Coordinator { Coordinator(access: access) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        // 系统视图在更新正文页时也需要访问授权路径。
        let access: DocumentFileAccess
        init(access: DocumentFileAccess) { self.access = access }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            access.url as NSURL
        }
        nonisolated func previewController(_ controller: QLPreviewController,
                                          editingModeFor previewItem: any QLPreviewItem) -> QLPreviewItemEditingMode {
            .disabled
        }
    }
}
