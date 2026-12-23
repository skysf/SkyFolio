import AppKit
import SkyDocs
import SkyFolioTheme
import SwiftUI

/// 方案 B 左侧栏：品牌头 + Recent/Pinned + 可展开项目文件树 + 底部 AI Connections 实时状态卡。
struct WorkspaceSidebarView: View {
    let tabState: WorkspaceTabState
    private var controller: WorkspaceController { WorkspaceController.shared }
    private var aiDirectory: AIClientDirectory { AIClientDirectory.shared }

    var body: some View {
        VStack(spacing: 0) {
            brandHeader

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    sidebarRow(
                        title: String(localized: "Recent"),
                        icon: "clock",
                        count: controller.recents.count,
                        isSelected: tabState.activeTabID == nil && controller.section == .recent
                    ) {
                        controller.selectSection(.recent)
                    }

                    sidebarRow(
                        title: String(localized: "Pinned"),
                        icon: "star",
                        count: controller.pinnedCount,
                        isSelected: tabState.activeTabID == nil && controller.section == .pinned
                    ) {
                        controller.selectSection(.pinned)
                    }

                    HStack {
                        Text(String(localized: "PROJECTS"))
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.75))
                            .tracking(0.6)
                        Spacer()
                        Button {
                            controller.showingAddProject = true
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(FolioTheme.secondaryInk.color)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "New Project or Link Folder"))
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 14)
                    .padding(.bottom, 4)

                    if controller.projects.isEmpty {
                        Button {
                            controller.showingAddProject = true
                        } label: {
                            Label(String(localized: "Add Project Folder…"), systemImage: "folder.badge.plus")
                                .font(.system(size: 12))
                                .foregroundStyle(FolioTheme.secondaryInk.color)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    } else {
                        ForEach(controller.projects) { project in
                            projectTreeItem(project)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }

            Divider()
            aiConnectionsCard
                .padding(9)
        }
        .background(FolioTheme.header.color)
    }

    private var brandHeader: some View {
        HStack(spacing: 9) {
            if let appIcon = NSApp.applicationIconImage {
                Image(nsImage: appIcon)
                    .resizable()
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("SkyFolio")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(FolioTheme.ink.color)
                Text(String(localized: "Sheets · Docs · Projects"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.8))
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private func sidebarRow(title: String, icon: String, count: Int, isSelected: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12.5))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
                Spacer()
                Text("\(count)")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.75))
            }
            .foregroundStyle(isSelected ? FolioTheme.ink.color : FolioTheme.secondaryInk.color)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? FolioTheme.peach.color : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    private func projectTreeItem(_ project: WorkspaceProject) -> some View {
        let isExpanded = controller.expandedProjects.contains(project.id)
        let isSelected = tabState.activeTabID == nil && controller.section == .project(project.id)
        let files = controller.projectFiles[project.id] ?? []

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Button {
                    if isExpanded { controller.expandedProjects.remove(project.id) }
                    else { controller.expandedProjects.insert(project.id) }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.8))
                        .frame(width: 14, height: 18)
                }
                .buttonStyle(.plain)

                Button {
                    controller.selectSection(.project(project.id))
                } label: {
                    HStack(spacing: 6) {
                        Text(project.name)
                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: project.storage == .iCloud ? "icloud" : "macbook")
                            .font(.system(size: 10))
                            .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.75))
                            .help(project.storage.label)
                        Text("\(files.count)")
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.7))
                    }
                    .foregroundStyle(isSelected ? FolioTheme.ink.color : FolioTheme.secondaryInk.color)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? FolioTheme.peach.color : Color.clear)
            )
            .contextMenu {
                Button(String(localized: "New Spreadsheet in Project…")) {
                    controller.selectSection(.project(project.id))
                    controller.presentNewFile(kind: .xlsx)
                }
                Button(String(localized: "New Markdown in Project…")) {
                    controller.selectSection(.project(project.id))
                    controller.presentNewFile(kind: .markdown)
                }
                Divider()
                Button(String(localized: "Rename Project…")) { controller.renamingProject = project }
                Button(String(localized: "Reveal in Finder")) { controller.revealInFinder(project.url) }
                Divider()
                Button(String(localized: "Remove from SkyFolio")) { controller.unlinkProject(project) }
            }

            if isExpanded, !files.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(files.prefix(24)) { file in
                        let isActiveFile = tabState.activeTab?.filePath == file.url.standardizedFileURL.path
                        Button {
                            controller.openEntry(file)
                        } label: {
                            HStack(spacing: 6) {
                                FileTypeBadge(ext: file.fileExtension, compact: true)
                                Text(file.name)
                                    .font(.system(size: 11.5, weight: isActiveFile ? .semibold : .regular))
                                    .foregroundStyle(isActiveFile ? FolioTheme.ink.color : FolioTheme.secondaryInk.color)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isActiveFile ? FolioTheme.paper.color : Color.clear)
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(String(localized: "Open")) { controller.openEntry(file) }
                            Button(String(localized: "Open in Split View")) { controller.openEntry(file, inSplit: true) }
                            Divider()
                            Button(file.pinned ? String(localized: "Unpin") : String(localized: "Pin")) {
                                controller.togglePin(file.url)
                            }
                            Button(String(localized: "Reveal in Finder")) { controller.revealInFinder(file.url) }
                        }
                    }
                }
                .padding(.leading, 18)
                .padding(.vertical, 2)
            }
        }
    }

    private var aiConnectionsCard: some View {
        let connected = aiDirectory.connectedKinds
        return Button {
            aiDirectory.refresh()
            controller.showingAIConnections = true
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(connected.isEmpty ? FolioTheme.rule.color : Color.green)
                        .frame(width: 7, height: 7)
                    Text(String(localized: "AI Connections"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(FolioTheme.ink.color)
                    Spacer()
                    Text("\(controller.mcpAccessLevel.rawValue) ›")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(FolioTheme.secondaryInk.color)
                }

                if connected.isEmpty {
                    Text(String(localized: "Not connected · Copy setup prompt"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(FolioTheme.accent.color)
                        .lineLimit(1)
                } else {
                    HStack(spacing: 4) {
                        ForEach(connected.prefix(2)) { kind in
                            HStack(spacing: 4) {
                                AIClientIconView(kind: kind, size: 13)
                                Text(kind.title)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(FolioTheme.ink.color)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(FolioTheme.paper.color)
                            )
                        }
                        if connected.count > 2 {
                            Text("+\(connected.count - 2)")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(FolioTheme.secondaryInk.color)
                        }
                    }
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(FolioTheme.paper.color.opacity(0.75))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(FolioTheme.rule.color.opacity(0.7), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .help(String(localized: "View connected AI clients, copy setup prompts, and configure MCP access"))
    }
}

/// 统一文件类型微标（Excel / CSV / Markdown / Word / PDF / Slides / Folder），配色协调于暖纸背景。
struct FileTypeBadge: View {
    let ext: String
    var compact: Bool = false

    private var label: String {
        ext.isEmpty ? "DIR" : ext.uppercased()
    }

    private var tint: Color {
        switch ext.lowercased() {
        case "xlsx", "csv", "tsv": return Color(red: 0.12, green: 0.42, blue: 0.25)
        case "md", "markdown": return FolioTheme.ink.color
        case "docx", "dotx", "docm": return Color(red: 0.14, green: 0.33, blue: 0.64)
        case "pdf": return Color(red: 0.68, green: 0.13, blue: 0.13)
        case "pptx", "potx", "ppsx": return Color(red: 0.75, green: 0.26, blue: 0.09)
        default: return FolioTheme.secondaryInk.color
        }
    }

    var body: some View {
        Text(label)
            .font(.system(size: compact ? 8.5 : 9.5, weight: .heavy, design: .rounded))
            .foregroundStyle(tint)
            .padding(.horizontal, compact ? 4 : 6)
            .padding(.vertical, compact ? 1.5 : 2.5)
            .frame(minWidth: compact ? 28 : 38)
            .background(
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(tint.opacity(0.13))
            )
    }
}
