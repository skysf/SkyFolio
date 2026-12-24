import AppKit
import SkyDocs
import SkyFolioTheme
import SwiftUI

/// 新建空白文件弹窗（`.xlsx` / `.docx` / `.pptx` / `.md`），项目内新建默认落当前项目，全局新建可自由选 iCloud 或本机。
struct NewFileSheet: View {
    @Environment(\.dismiss) private var dismiss
    private var controller: WorkspaceController { WorkspaceController.shared }

    @State private var kind: CreatableFileKind = WorkspaceController.shared.newFilePresetKind
    @State private var fileName = ""
    @State private var selectedProjectID: UUID? = WorkspaceController.shared.activeProject?.id
    @State private var storage: WorkspaceStorageKind = {
        let ctrl = WorkspaceController.shared
        let preferred = ctrl.activeProject?.storage ?? ctrl.defaultStorage
        return (preferred == .iCloud && !ctrl.isICloudAvailable) ? .local : preferred
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "New File"))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(FolioTheme.ink.color)

            HStack(spacing: 10) {
                kindCard(.xlsx, subtitle: String(localized: "Excel workbook with formulas & AI sheets"))
                kindCard(.word, subtitle: String(localized: "Word document with styles, lists & tables"))
                kindCard(.slides, subtitle: String(localized: "PowerPoint presentation with layouts & notes"))
                kindCard(.markdown, subtitle: String(localized: "Markdown note with live preview"))
            }

            Text(String(localized: "Open existing PDFs to add text and images."))
                .font(.caption)
                .foregroundStyle(FolioTheme.secondaryInk.color)

            VStack(alignment: .leading, spacing: 5) {
                Text(String(localized: "File Name"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
                TextField(kind.defaultBaseName, text: $fileName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { create() }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(String(localized: "Save In"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
                Picker("", selection: $selectedProjectID) {
                    Text(String(localized: "Standalone (SkyFolio default folder)")).tag(UUID?.none)
                    ForEach(controller.projects) { project in
                        Text("\(project.name) (\(project.storage.shortLabel))").tag(Optional(project.id))
                    }
                }
                .labelsHidden()
            }

            if selectedProjectID == nil {
                storagePicker
            }

            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Create & Open")) { create() }
                    .buttonStyle(.borderedProminent)
                    .tint(FolioTheme.accent.color)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 660)
        .background(FolioTheme.paper.color)
    }

    private func kindCard(_ item: CreatableFileKind, subtitle: String) -> some View {
        let selected = kind == item
        return Button {
            kind = item
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                FileTypeBadge(ext: item.fileExtension)
                Text(item.title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(FolioTheme.ink.color)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? FolioTheme.peach.color.opacity(0.55) : FolioTheme.header.color.opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? FolioTheme.accent.color : FolioTheme.rule.color.opacity(0.6),
                                  lineWidth: selected ? 1.5 : 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    private var storagePicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(String(localized: "Storage Location"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(FolioTheme.secondaryInk.color)
            Picker("", selection: $storage) {
                Label(WorkspaceStorageKind.local.label, systemImage: "macbook").tag(WorkspaceStorageKind.local)
                if controller.isICloudAvailable {
                    Label(controller.iCloudStorageLabel, systemImage: "icloud").tag(WorkspaceStorageKind.iCloud)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private func create() {
        controller.createFile(kind: kind, name: fileName, projectID: selectedProjectID, storage: storage)
        dismiss()
    }
}

/// 新建或挂载已有文件夹为项目弹窗。
struct AddProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    private var controller: WorkspaceController { WorkspaceController.shared }

    @State private var name = ""
    @State private var storage: WorkspaceStorageKind = WorkspaceController.shared.isICloudAvailable
        ? WorkspaceController.shared.defaultStorage : .local

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Add Project"))
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(FolioTheme.ink.color)

            Text(String(localized: "Each project is a real folder containing your spreadsheets, Word, PowerPoint, Markdown and PDF files."))
                .font(.caption)
                .foregroundStyle(FolioTheme.secondaryInk.color)

            VStack(alignment: .leading, spacing: 5) {
                Text(String(localized: "New Project Folder Name"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
                TextField(String(localized: "e.g. Home Purchase 2026"), text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { create() }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(String(localized: "Location"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
                Picker("", selection: $storage) {
                    Label(WorkspaceStorageKind.local.label, systemImage: "macbook").tag(WorkspaceStorageKind.local)
                    if controller.isICloudAvailable {
                        Label(controller.iCloudStorageLabel, systemImage: "icloud").tag(WorkspaceStorageKind.iCloud)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Divider()

            HStack {
                Button(String(localized: "Link Existing Folder…")) {
                    dismiss()
                    controller.linkExistingFolderPanel()
                }
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Create Project")) { create() }
                    .buttonStyle(.borderedProminent)
                    .tint(FolioTheme.accent.color)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 450)
        .background(FolioTheme.paper.color)
    }

    private func create() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        controller.createProject(name: trimmed, storage: storage)
        dismiss()
    }
}

struct RenameProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    let project: WorkspaceProject
    @State private var name: String

    init(project: WorkspaceProject) {
        self.project = project
        _name = State(initialValue: project.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Rename Project"))
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(FolioTheme.ink.color)
            TextField(String(localized: "Project Name"), text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commit() }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Rename")) { commit() }
                    .buttonStyle(.borderedProminent)
                    .tint(FolioTheme.accent.color)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(FolioTheme.paper.color)
    }

    private func commit() {
        WorkspaceController.shared.renameProject(project, to: name)
        dismiss()
    }
}

/// Mac 首页「AI Connections & MCP」弹窗：显示各客户端真实图标、连接状态、一键复制提示词与 L2/L3 权限开关。
struct AIConnectionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    private var directory: AIClientDirectory { AIClientDirectory.shared }
    private var controller: WorkspaceController { WorkspaceController.shared }
    private var claudeCode: ClaudeCodeSetup { ClaudeCodeSetup.shared }
    private var claudeDesktop: ClaudeDesktopSetup { ClaudeDesktopSetup.shared }
    private var workBuddy: WorkBuddySetup { WorkBuddySetup.shared }

    @State private var tab: PanelTab = .clients

    private enum PanelTab: Hashable {
        case clients
        case permissions
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "AI Connections & MCP"))
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(FolioTheme.ink.color)
                    Text(connectedSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(FolioTheme.secondaryInk.color)
                }
                Spacer()
                Picker("", selection: $tab) {
                    Text(String(localized: "Clients")).tag(PanelTab.clients)
                    Text("MCP (\(controller.mcpAccessLevel.rawValue))").tag(PanelTab.permissions)
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(FolioTheme.header.color)

            Divider()

            ScrollView {
                if tab == .clients {
                    clientsContent
                } else {
                    permissionsContent
                }
            }
            .padding(16)

            Divider()

            HStack {
                Button(String(localized: "Refresh")) { directory.refresh() }
                Spacer()
                Button(String(localized: "Done")) { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(FolioTheme.accent.color)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(FolioTheme.header.color.opacity(0.6))
        }
        .frame(width: 620, height: 560)
        .background(FolioTheme.paper.color)
        .onAppear { directory.refresh() }
    }

    private var connectedSummary: String {
        let names = directory.connectedKinds.map(\.title)
        if names.isEmpty { return String(localized: "No AI client connected yet") }
        return String(localized: "Connected: \(names.joined(separator: " · "))")
    }

    private var clientsContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Click Connect for supported apps, or copy a setup prompt to paste into any AI client."))
                .font(.system(size: 12))
                .foregroundStyle(FolioTheme.secondaryInk.color)

            // 截图模式的调试版不在 App 包里，本来就没有小程序：这句话不该出现在商店截图上。
            if let reason = AIHelper.unavailableReason, AIClientDirectory.snapshotClients == nil {
                Text(verbatim: reason)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let copiedKind = directory.lastCopiedKind, let prompt = directory.lastCopiedPrompt {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(directory.lastCopiedIsVerification
                             ? String(localized: "Copied prompt for \(copiedKind.title) — paste into chat:")
                             : String(localized: "Copied setup prompt for \(copiedKind.title) — paste into chat:"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.green)
                        Spacer()
                        Button(String(localized: "Hide")) {
                            directory.lastCopiedKind = nil
                            directory.lastCopiedPrompt = nil
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(FolioTheme.secondaryInk.color)
                    }
                    Text(prompt)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(FolioTheme.ink.color)
                        .textSelection(.enabled)
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(FolioTheme.header.color.opacity(0.7))
                        )
                }
            }

            ForEach(AIClientKind.allCases) { kind in
                clientRow(kind)
            }
        }
    }

    private func clientRow(_ kind: AIClientKind) -> some View {
        let connected = directory.isConnected(kind)
        let restartConnecting = (kind == .claudeDesktop && claudeDesktop.status == .restartNeeded(connecting: true))
            || (kind == .workBuddyChina && workBuddy.status == .restartNeeded(connecting: true))
        let trustNeeded = (kind == .workBuddyChina && workBuddy.status == .trustNeeded)
        let restartDisconnecting = (kind == .claudeDesktop && claudeDesktop.status == .restartNeeded(connecting: false))
            || (kind == .workBuddyChina && workBuddy.status == .restartNeeded(connecting: false))
        let attentionNeeded = !connected && (restartConnecting || trustNeeded)
        let noteMessage: String? = switch kind {
        case .claudeCode: claudeCode.message
        case .claudeDesktop: claudeDesktop.message
        case .workBuddyChina: connected ? workBuddy.message : workBuddy.guidanceMessage
        default: nil
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 11) {
                ZStack(alignment: .bottomTrailing) {
                    AIClientIconView(kind: kind, size: 32)
                    Circle()
                        .fill(connected ? Color.green : (attentionNeeded ? Color.orange : FolioTheme.rule.color))
                        .frame(width: 9, height: 9)
                        .overlay(Circle().strokeBorder(FolioTheme.paper.color, lineWidth: 1.5))
                        .offset(x: 2, y: 2)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(kind.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(FolioTheme.ink.color)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        if let region = kind.regionBadge {
                            Text(region)
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(FolioTheme.secondaryInk.color)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(FolioTheme.header.color))
                        }
                        if connected {
                            Text(String(localized: "Connected"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.green)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.green.opacity(0.14)))
                        } else if restartConnecting {
                            Text(String(localized: "Restart Needed"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.orange)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.orange.opacity(0.16)))
                        } else if trustNeeded {
                            Text(String(localized: "Trust Needed"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.orange)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.orange.opacity(0.16)))
                        } else if restartDisconnecting {
                            Text(String(localized: "Restart Needed"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(FolioTheme.secondaryInk.color)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(FolioTheme.header.color))
                        }
                    }
                    Text(kind.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(FolioTheme.secondaryInk.color.opacity(0.85))
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                clientActions(kind, connected: connected)
                    .fixedSize()
            }

            if let noteMessage, !noteMessage.isEmpty {
                Text(verbatim: noteMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(attentionNeeded ? Color.orange : FolioTheme.secondaryInk.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.leading, 43)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    connected ? Color.green.opacity(0.32)
                        : (attentionNeeded ? Color.orange.opacity(0.42) : FolioTheme.rule.color.opacity(0.45)),
                    lineWidth: 0.75
                )
        )
    }

    @ViewBuilder
    private func clientActions(_ kind: AIClientKind, connected: Bool) -> some View {
        HStack(spacing: 6) {
            switch kind {
            case .claudeCode:
                let configured = directory.isClientConfigured(.claudeCode)
                if configured {
                    Button(String(localized: "Copy Prompt")) { _ = directory.copySetupPrompt(for: kind) }
                        .controlSize(.small)
                    if claudeCode.cli != nil {
                        Button(String(localized: "Disconnect")) {
                            Task {
                                await claudeCode.disconnect()
                                directory.noteDisconnected(.claudeCode)
                            }
                        }
                        .controlSize(.small)
                        .disabled(claudeCode.busy)
                    }
                } else {
                    if AIHelper.url != nil, claudeCode.cli != nil {
                        Button(String(localized: "Connect")) {
                            Task {
                                await claudeCode.connect()
                                directory.refresh()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(FolioTheme.accent.color)
                        .controlSize(.small)
                        .disabled(claudeCode.busy)
                    }
                    Button(String(localized: "Copy Setup Prompt")) { _ = directory.copySetupPrompt(for: kind) }
                        .controlSize(.small)
                }

            case .claudeDesktop:
                let showDisconnect = directory.isClientConfigured(.claudeDesktop)
                    || claudeDesktop.status == .restartNeeded(connecting: true)
                if showDisconnect {
                    Button(String(localized: "Copy Prompt")) { _ = directory.copySetupPrompt(for: kind) }
                        .controlSize(.small)
                    Button(String(localized: "Disconnect")) {
                        claudeDesktop.disconnect()
                        directory.noteDisconnected(.claudeDesktop)
                    }
                    .controlSize(.small)
                } else {
                    if AIHelper.url != nil, claudeDesktop.status != .notInstalled {
                        Button(String(localized: "Connect")) {
                            claudeDesktop.connect()
                            directory.refresh()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(FolioTheme.accent.color)
                        .controlSize(.small)
                    }
                    Button(String(localized: "Copy Setup Prompt")) { _ = directory.copySetupPrompt(for: kind) }
                        .controlSize(.small)
                }

            case .workBuddyChina:
                if connected, workBuddy.status == .connected || workBuddy.status == .trustNeeded {
                    Button(String(localized: "Copy Prompt")) { _ = directory.copyVerificationPrompt(for: kind) }
                        .controlSize(.small)
                    Button(String(localized: "Disconnect")) {
                        workBuddy.disconnect()
                        directory.noteDisconnected(.workBuddyChina)
                    }
                    .controlSize(.small)
                } else {
                    switch workBuddy.status {
                    case .connected:
                        Button(String(localized: "Copy Prompt")) { _ = directory.copyVerificationPrompt(for: kind) }
                            .controlSize(.small)
                        Button(String(localized: "Disconnect")) {
                            workBuddy.disconnect()
                            directory.noteDisconnected(.workBuddyChina)
                        }
                        .controlSize(.small)

                    case .restartNeeded(connecting: true):
                        Button(workBuddy.restarting
                               ? String(localized: "Restarting…")
                               : String(localized: "Restart WorkBuddy")) {
                            workBuddy.restartWorkBuddy()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(FolioTheme.accent.color)
                        .controlSize(.small)
                        .disabled(workBuddy.restarting)
                        Button(String(localized: "Disconnect")) {
                            workBuddy.disconnect()
                            directory.noteDisconnected(.workBuddyChina)
                        }
                        .controlSize(.small)
                        .disabled(workBuddy.restarting)

                    case .trustNeeded:
                        if workBuddy.appURL != nil {
                            Button(String(localized: "Open WorkBuddy")) {
                                workBuddy.openWorkBuddy()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(FolioTheme.accent.color)
                            .controlSize(.small)
                        }
                        Button(String(localized: "Disconnect")) {
                            workBuddy.disconnect()
                            directory.noteDisconnected(.workBuddyChina)
                        }
                        .controlSize(.small)

                    case .restartNeeded(connecting: false):
                        if workBuddy.appURL != nil {
                            Button(workBuddy.restarting
                                   ? String(localized: "Restarting…")
                                   : String(localized: "Restart WorkBuddy")) {
                                workBuddy.restartWorkBuddy()
                            }
                            .controlSize(.small)
                            .disabled(workBuddy.restarting)
                        }
                        if AIHelper.url != nil {
                            Button(String(localized: "Connect")) {
                                workBuddy.connect()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(FolioTheme.accent.color)
                            .controlSize(.small)
                            .disabled(workBuddy.restarting)
                        }

                    case .notConnected, .connectedElsewhere, .connectedAsking:
                        if AIHelper.url != nil, workBuddy.isInstalled {
                            Button(String(localized: "Connect")) {
                                workBuddy.connect()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(FolioTheme.accent.color)
                            .controlSize(.small)
                        }
                        Button(String(localized: "Copy Setup Prompt")) { _ = directory.copySetupPrompt(for: kind) }
                            .controlSize(.small)

                    case .notInstalled:
                        Button(String(localized: "Copy Setup Prompt")) { _ = directory.copySetupPrompt(for: kind) }
                            .controlSize(.small)
                    }
                }

            default:
                Button(connected ? String(localized: "Copy Prompt") : String(localized: "Copy Setup Prompt")) {
                    _ = directory.copySetupPrompt(for: kind)
                }
                .controlSize(.small)
            }
        }
    }

    private var permissionsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "Control how connected AI clients interact with your SkyFolio projects via MCP. Original spreadsheet tabs always remain read-only to AI."))
                .font(.system(size: 12.5))
                .foregroundStyle(FolioTheme.secondaryInk.color)

            accessCard(
                level: .l2,
                title: String(localized: "L2 · Browse Projects & Create New Files (Default)"),
                detail: String(localized: "AI can list registered projects and recent files, open files inside them, and create new .xlsx or .md files inside a project without overwriting existing files.")
            )

            accessCard(
                level: .l3,
                title: String(localized: "L3 · Full Project Management (Confirm Before Delete)"),
                detail: String(localized: "Includes everything in L2, plus AI can create, rename or unlink projects and request deleting project files. Every deletion asks your confirmation first and moves the item to the Trash.")
            )
        }
    }

    private func accessCard(level: MCPProjectAccessLevel, title: String, detail: String) -> some View {
        let selected = controller.mcpAccessLevel == level
        return Button {
            controller.setMCPAccessLevel(level)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? FolioTheme.accent.color : FolioTheme.secondaryInk.color)
                    Text(title)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(FolioTheme.ink.color)
                }
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(FolioTheme.secondaryInk.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? FolioTheme.peach.color.opacity(0.55) : Color(nsColor: .controlBackgroundColor).opacity(0.5))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? FolioTheme.accent.color : FolioTheme.rule.color.opacity(0.5),
                                  lineWidth: selected ? 1.5 : 0.75)
            )
        }
        .buttonStyle(.plain)
    }
}
