import SkyDocs
import SkyFolioTheme
import SwiftUI

/// 工作区主页内容视图：顶栏搜索/切换视图/打开/新建 + 类型筛选条 + 文件列表与网格 + 各类弹窗挂点。
struct WorkspaceHomeView: View {
    @Bindable private var controller = WorkspaceController.shared

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            filterBar
            Divider()
            if let notice = controller.statusNotice {
                noticeBanner(notice)
            }
            contentBody
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FolioTheme.paper.color)
    }

    private var titleText: String {
        switch controller.section {
        case .recent: String(localized: "Recent")
        case .pinned: String(localized: "Pinned")
        case .project: controller.activeProject?.name ?? String(localized: "Projects")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(titleText)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(FolioTheme.ink.color)
                    .lineLimit(1)

                if let project = controller.activeProject {
                    locationPill(storage: project.storage, prefix: nil)
                } else {
                    Button {
                        let next: WorkspaceStorageKind = controller.defaultStorage == .iCloud ? .local : .iCloud
                        controller.setDefaultStorage(next)
                    } label: {
                        locationPill(storage: controller.defaultStorage, prefix: String(localized: "New files →"))
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Click to toggle default save location between iCloud Drive and On This Mac"))
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.7))
                TextField(String(localized: "Search files…"), text: $controller.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .onChange(of: controller.searchText) { _, _ in controller.updateFilter() }
                if !controller.searchText.isEmpty {
                    Button {
                        controller.searchText = ""
                        controller.updateFilter()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(width: 196)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(FolioTheme.rule.color.opacity(0.8), lineWidth: 0.75)
            )

            Picker("", selection: $controller.viewMode) {
                Image(systemName: "list.bullet").tag(WorkspaceController.ViewMode.list)
                Image(systemName: "square.grid.2x2").tag(WorkspaceController.ViewMode.grid)
            }
            .pickerStyle(.segmented)
            .frame(width: 68)

            Button(String(localized: "Open…")) {
                controller.openSystemFilePanel()
            }
            .controlSize(.regular)

            Button {
                controller.presentNewFile()
            } label: {
                Label(String(localized: "New"), systemImage: "plus")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(FolioTheme.accent.color)
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private func locationPill(storage: WorkspaceStorageKind, prefix: String?) -> some View {
        HStack(spacing: 4) {
            if let prefix { Text(prefix) }
            Image(systemName: storage == .iCloud ? "icloud" : "macbook")
                .font(.system(size: 10.5))
            Text(storage == .iCloud ? controller.iCloudStorageLabel : storage.label)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(FolioTheme.secondaryInk.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(FolioTheme.header.color))
        .overlay(Capsule().strokeBorder(FolioTheme.rule.color.opacity(0.55), lineWidth: 0.75))
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            ForEach(WorkspaceFileCategory.allCases, id: \.self) { category in
                let isSelected = controller.category == category
                Button {
                    controller.category = category
                    controller.updateFilter()
                } label: {
                    HStack(spacing: 4) {
                        Text(category.label)
                        Text("\(controller.count(for: category))")
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .opacity(0.75)
                    }
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? FolioTheme.ink.color : FolioTheme.secondaryInk.color)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(isSelected ? FolioTheme.peach.color : Color.clear))
                }
                .buttonStyle(.plain)
            }

            Spacer()

            if let project = controller.activeProject, let subfolder = controller.subfolder, !subfolder.isEmpty {
                HStack(spacing: 4) {
                    Button(project.name) { controller.openSubfolder(nil) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(FolioTheme.ink.color)
                    Text("/")
                        .foregroundStyle(FolioTheme.secondaryInk.color)
                    Text(subfolder)
                        .font(.system(size: 11.5))
                        .foregroundStyle(FolioTheme.secondaryInk.color)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 9)
    }

    private func noticeBanner(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(FolioTheme.ink.color)
            Spacer()
            Button {
                controller.statusNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(FolioTheme.peach.color.opacity(0.6))
    }

    @ViewBuilder
    private var contentBody: some View {
        if case .project = controller.section,
           let folderError = controller.activeFolderError,
           controller.currentEntries.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 30))
                    .foregroundStyle(.orange)
                Text(String(localized: "Project Folder Unavailable"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(FolioTheme.ink.color)
                Text(folderError)
                    .font(.system(size: 12.5))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                HStack(spacing: 10) {
                    if controller.subfolder != nil {
                        Button(String(localized: "Back to Project Root")) { controller.openSubfolder(nil) }
                            .buttonStyle(.borderedProminent)
                            .tint(FolioTheme.accent.color)
                    } else if let project = controller.activeProject {
                        Button(String(localized: "Re-link Folder…")) { controller.relinkProjectPanel(project) }
                            .buttonStyle(.borderedProminent)
                            .tint(FolioTheme.accent.color)
                        Button(String(localized: "Remove from SkyFolio")) { controller.unlinkProject(project) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(32)
        } else if controller.currentEntries.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "folder")
                    .font(.system(size: 32))
                    .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.5))
                Text(emptyMessage)
                    .font(.system(size: 13.5))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
                HStack(spacing: 10) {
                    Button(String(localized: "New File…")) { controller.presentNewFile() }
                        .buttonStyle(.borderedProminent)
                        .tint(FolioTheme.accent.color)
                    Button(String(localized: "Open File…")) { controller.openSystemFilePanel() }
                    if controller.projects.isEmpty {
                        Button(String(localized: "Add Project…")) { controller.showingAddProject = true }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(32)
        } else {
            ScrollView {
                if controller.viewMode == .list {
                    LazyVStack(spacing: 4) {
                        ForEach(controller.currentEntries) { entry in
                            fileListRow(entry)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 195, maximum: 260), spacing: 12)], spacing: 12) {
                        ForEach(controller.currentEntries) { entry in
                            fileGridCard(entry)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                }
            }
        }
    }

    private var emptyMessage: String {
        if !controller.searchText.isEmpty { return String(localized: "No files match your search.") }
        switch controller.section {
        case .recent: return String(localized: "No recent files yet. Create a new file, open one, or add a project folder.")
        case .pinned: return String(localized: "No pinned files yet. Click the star on any file to keep it here.")
        case .project: return String(localized: "This project folder has no supported files yet.")
        }
    }

    private func fileListRow(_ entry: WorkspaceFileEntry) -> some View {
        HStack(spacing: 10) {
            FileTypeBadge(ext: entry.isFolder ? "" : entry.fileExtension)

            HStack(spacing: 6) {
                Text(entry.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FolioTheme.ink.color)
                    .lineLimit(1)
                if entry.documentKind == .word {
                    tagBadge(String(localized: "Read-Only"))
                } else if entry.isPlannedFormat {
                    tagBadge(String(localized: "System App"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                Image(systemName: entry.storage == .iCloud ? "icloud" : "macbook")
                    .font(.system(size: 10.5))
                Text(entry.folderLabel)
                    .lineLimit(1)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(FolioTheme.secondaryInk.color)
            .frame(width: 170, alignment: .leading)

            Text(entry.modifiedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.8))
                .frame(width: 128, alignment: .trailing)

            if !entry.isFolder {
                Button {
                    controller.togglePin(entry.url)
                } label: {
                    Image(systemName: entry.pinned ? "star.fill" : "star")
                        .font(.system(size: 12))
                        .foregroundStyle(entry.pinned ? FolioTheme.accent.color : FolioTheme.secondaryInk.color.opacity(0.45))
                }
                .buttonStyle(.plain)
                .frame(width: 24)
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11))
                    .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.6))
                    .frame(width: 24)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.42))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(FolioTheme.rule.color.opacity(0.32), lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .onTapGesture { controller.openEntry(entry) }
        .contextMenu { entryContextMenu(entry) }
    }

    private func fileGridCard(_ entry: WorkspaceFileEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                FileTypeBadge(ext: entry.isFolder ? "" : entry.fileExtension)
                Spacer()
                if !entry.isFolder {
                    Button {
                        controller.togglePin(entry.url)
                    } label: {
                        Image(systemName: entry.pinned ? "star.fill" : "star")
                            .font(.system(size: 11.5))
                            .foregroundStyle(entry.pinned ? FolioTheme.accent.color : FolioTheme.secondaryInk.color.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                }
            }

            Text(entry.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(FolioTheme.ink.color)
                .lineLimit(2)
                .frame(minHeight: 34, alignment: .topLeading)

            HStack(spacing: 4) {
                Image(systemName: entry.storage == .iCloud ? "icloud" : "macbook")
                    .font(.system(size: 10))
                Text(entry.folderLabel)
                    .lineLimit(1)
                Spacer()
            }
            .font(.system(size: 11))
            .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.85))
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.58))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(FolioTheme.rule.color.opacity(0.5), lineWidth: 0.75)
        )
        .contentShape(Rectangle())
        .onTapGesture { controller.openEntry(entry) }
        .contextMenu { entryContextMenu(entry) }
    }

    @ViewBuilder
    private func entryContextMenu(_ entry: WorkspaceFileEntry) -> some View {
        Button(String(localized: "Open")) { controller.openEntry(entry) }
        if !entry.isFolder, !entry.isPlannedFormat {
            Button(String(localized: "Open in Split View")) { controller.openEntry(entry, inSplit: true) }
            Divider()
            Button(entry.pinned ? String(localized: "Unpin") : String(localized: "Pin")) {
                controller.togglePin(entry.url)
            }
        }
        Button(String(localized: "Reveal in Finder")) { controller.revealInFinder(entry.url) }
    }

    private func tagBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(FolioTheme.secondaryInk.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(FolioTheme.header.color))
    }
}
