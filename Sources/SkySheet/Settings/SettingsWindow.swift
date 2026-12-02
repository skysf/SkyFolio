import AppKit
import SkyDocs
import SkyFolioTheme
import SkySheetFiles
import SwiftUI

/// 设置窗口（⌘,）：连接 Claude Code 和 Claude 桌面版（设计 9.5 节）、打开备份文件夹（第十节第 4 条）。
@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    private init() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
        window.title = String(localized: "SkyFolio Settings")
        window.styleMask = [.titled, .closable]
        window.titlebarAppearsTransparent = true
        window.backgroundColor = FolioTheme.paper.native
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func present() {
        ClaudeCodeSetup.shared.refresh()
        ClaudeDesktopSetup.shared.refresh()
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    @AppStorage(WorkbookDocument.aiConfirmationKey) private var confirmAIWrites = false
    private var code: ClaudeCodeSetup { ClaudeCodeSetup.shared }
    private var desktop: ClaudeDesktopSetup { ClaudeDesktopSetup.shared }

    var body: some View {
        Form {
            Section("AI") {
                Text(String(localized: "Let Claude read your workbooks and write results into new sheets. Your original sheets are read-only to Claude. Review edits in File > Version History. For the Code tab in Claude Desktop, use the Claude Code connection."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(String(localized: "Require ⌘S to apply AI edits to the file"), isOn: $confirmAIWrites)
                if AIHelper.url == nil {
                    Text("This copy of SkyFolio has no AI helper inside, so AI apps cannot connect to it.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    LabeledContent("Claude Code") {
                        HStack(spacing: 8) {
                            statusLabel(code.status)
                            codeAction
                        }
                        .controlSize(.small)
                        .disabled(code.busy)
                    }
                    note(code.message)
                    LabeledContent("Claude Desktop") {
                        HStack(spacing: 8) {
                            statusLabel(desktop.status)
                            desktopAction
                        }
                        .controlSize(.small)
                    }
                    note(desktop.message)
                }
            }
            Section(String(localized: "Workspace")) {
                Picker(String(localized: "Default Location for New Files"), selection: Binding(
                    get: { WorkspaceController.shared.defaultStorage },
                    set: { WorkspaceController.shared.setDefaultStorage($0) }
                )) {
                    Text(WorkspaceStorageKind.local.label).tag(WorkspaceStorageKind.local)
                    if WorkspaceController.shared.isICloudAvailable {
                        Text(WorkspaceController.shared.iCloudStorageLabel).tag(WorkspaceStorageKind.iCloud)
                    }
                }
                Picker(String(localized: "MCP Project Access"), selection: Binding(
                    get: { WorkspaceController.shared.mcpAccessLevel },
                    set: { WorkspaceController.shared.setMCPAccessLevel($0) }
                )) {
                    Text(String(localized: "L2 · Browse & Create (Default)")).tag(MCPProjectAccessLevel.l2)
                    Text(String(localized: "L3 · Manage & Confirm Delete")).tag(MCPProjectAccessLevel.l3)
                }
                Button(String(localized: "Manage All AI Connections…")) {
                    WorkspaceWindowController.shared.ensureWindowVisible()
                    AIClientDirectory.shared.refresh()
                    WorkspaceController.shared.showingAIConnections = true
                }
            }
            Section("Backups") {
                Text("Before SkyFolio first overwrites a file, it keeps a copy of the original (the last 10 per file).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Backups Folder") {
                    try? FileManager.default.createDirectory(at: SafetyFolders.backups, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(SafetyFolders.backups)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(FolioTheme.paper.color)
        .tint(FolioTheme.accent.color)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func note(_ message: String?) -> some View {
        if let message {
            Text(verbatim: message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func statusLabel(_ status: AIClientStatus) -> some View {
        switch status {
        case .connected: Text("Connected").foregroundStyle(.green)
        case .connectedAsking: Text("Connected · asks before each tool").foregroundStyle(.orange)
        case .connectedElsewhere: Text("Connected to another copy of SkyFolio").foregroundStyle(.orange)
        case .restartNeeded: Text("Restart Claude to finish").foregroundStyle(.orange)
        case .trustNeeded: Text("Trust in WorkBuddy").foregroundStyle(.orange)
        case .notConnected: Text("Not connected").foregroundStyle(.secondary)
        case .notInstalled: Text("Not installed").foregroundStyle(.tertiary)
        }
    }

    /// 一行只放一个按钮（SrtFlow 的经验）：连上了是「断开」，没连上是「连接」，没有命令行时是「复制一段话」。
    @ViewBuilder
    private var codeAction: some View {
        switch code.status {
        case .connected:
            Button("Disconnect") {
                Task {
                    await code.disconnect()
                    AIClientDirectory.shared.noteDisconnected(.claudeCode)
                }
            }
        case .notConnected, .connectedAsking, .connectedElsewhere, .notInstalled, .restartNeeded, .trustNeeded:
            if code.cli != nil {
                Button("Connect") {
                    Task {
                        await code.connect()
                        AIClientDirectory.shared.refresh()
                    }
                }
            } else {
                Button("Copy Setup Prompt") { code.copyPrompt() }
                    .help("Copy a message you can paste into Claude Code so it connects SkyFolio itself")
            }
        }
    }

    /// 等着 Claude 重启的时候也只放一个按钮：要连上的那一次给「断开」（反悔），要断开的给「连接」。没装就不放。
    @ViewBuilder
    private var desktopAction: some View {
        switch desktop.status {
        case .connected, .restartNeeded(connecting: true):
            Button("Disconnect") {
                desktop.disconnect()
                AIClientDirectory.shared.noteDisconnected(.claudeDesktop)
            }
        case .notConnected, .connectedElsewhere, .connectedAsking, .restartNeeded(connecting: false), .trustNeeded:
            Button("Connect") {
                desktop.connect()
                AIClientDirectory.shared.refresh()
            }
                .help("Add SkyFolio to the Claude app's settings so its chats can use SkyFolio")
        case .notInstalled:
            EmptyView()
        }
    }
}
