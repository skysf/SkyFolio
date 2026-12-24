import AppKit
import SkyDocs
import SkySheetMCPKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// skyfolio-mcp 在后台把 App 拉起来的（设计 9.1 节）：没人看着，不弹「打开」面板，恢复副本的提示等用户自己切过来再问。
    private let launchedByAI = CommandLine.arguments.contains(MCPBridge.launchedByAIArgument)

    func applicationWillFinishLaunching(_ notification: Notification) {
        // 截图、测速只在后台画进位图：不进 Dock、不抢前台（OffscreenWindow 的说明）。
        if runsDeveloperTool { NSApp.setActivationPolicy(.prohibited) }
        // 文档控制器要在启动完成前就有：从 Finder 双击打开的文件，系统在这之后马上交给它。
        // 第一个建出来的就是 shared；用子类是为了退出前先提交编辑框里的字（WorkbookDocumentController）。
        _ = WorkbookDocumentController()
        NSApp.mainMenu = MainMenu.build()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let request = SnapshotRequest(arguments: CommandLine.arguments) {
            SnapshotRenderer.run(request)
            return
        }
        if let request = WorkspaceSnapshotRequest(arguments: CommandLine.arguments) {
            WorkspaceSnapshotRenderer.run(request)
            return
        }
        if let request = BenchmarkRequest(arguments: CommandLine.arguments) {
            BenchmarkRunner.start(request)
            return
        }
        // AI 的通道：Claude Code 启动的 skyfolio-mcp 连这个 socket（设计第三节）。
        AIBridgeServer.shared.start()
        // 第五道保险：上次没正常退出留下的恢复副本，先问要不要恢复；然后每 30 秒写一次。
        RecoveryCoordinator.shared.start(askNow: !launchedByAI)
    }

    func applicationWillTerminate(_ notification: Notification) {
        AIBridgeServer.shared.stop()
        RecoveryCoordinator.shared.drain()
    }

    /// 截图模式（单表、整窗）、测速模式：只做那一件事，不开文档、不连 AI、不写恢复副本。
    private var runsDeveloperTool: Bool {
        SnapshotRequest(arguments: CommandLine.arguments) != nil || WorkspaceSnapshotRequest(arguments: CommandLine.arguments) != nil
            || BenchmarkRequest(arguments: CommandLine.arguments) != nil
    }

    /// 从访达打开、拖到 Dock 图标上的文件都走这里，交给文档控制器。截图模式、测速模式下一律不开（见 SnapshotRequest）。
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !runsDeveloperTool else { return }
        for url in urls {
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                if let error {
                    NSApp.presentError(error)
                } else {
                    Task { @MainActor in WorkspaceController.shared.recordOpen(url) }
                }
            }
        }
    }

    /// 关掉最后一个窗口不退出（设计 8.3 节：M4 起 AI 下一次调用还要用）。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// 系统只在「没带文件启动」和「点 Dock 图标时没有窗口」这两种时候问要不要开空文档。
    /// 打开统一工作区主页（方案 B）：展示项目、最近文件、新建与 AI 连接，而不是直接弹访达选择框。
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        !runsDeveloperTool && !launchedByAI
    }

    /// 系统的关于窗口，「鸣谢」那一块放开源说明和第三方许可（设计第 7 条：分发时要带上）。
    @objc func showAbout(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(options: [.credits: Self.credits])
    }

    static var credits: NSAttributedString {
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let text = NSMutableAttributedString()
        func add(_ string: String, _ font: NSFont) {
            text.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        }
        add(String(localized: "SkyFolio is open source under the AGPL-3.0 license: github.com/skysf/SkyFolio") + "\n\n", small)
        add(String(localized: "Third-Party Licenses") + "\n\n", .boldSystemFont(ofSize: NSFont.smallSystemFontSize))
        for notice in ThirdPartyNotice.all {
            add("\(notice.name) — \(notice.use)\n", .boldSystemFont(ofSize: NSFont.smallSystemFontSize))
            add(notice.license + "\n\n", small)
        }
        return text
    }

    @objc func showSettings(_ sender: Any?) {
        SettingsWindowController.shared.present()
    }

    @objc func showHome(_ sender: Any?) {
        WorkspaceWindowController.shared.showHome()
    }

    @objc func newSpreadsheet(_ sender: Any?) {
        WorkspaceController.shared.presentNewFile(kind: .xlsx)
    }

    @objc func newMarkdown(_ sender: Any?) {
        WorkspaceController.shared.presentNewFile(kind: .markdown)
    }

    @objc func toggleWorkspaceSidebar(_ sender: Any?) {
        WorkspaceWindowController.shared.toggleSidebar()
    }

    @objc func toggleWorkspaceSplitView(_ sender: Any?) {
        WorkspaceWindowController.shared.toggleSplitView()
    }

    @objc func closeCurrentTabOrWindow(_ sender: Any?) {
        if let key = NSApp.keyWindow, key === WorkspaceWindowController.shared.window {
            WorkspaceWindowController.shared.closeActiveTabOrWindow()
        } else {
            NSApp.keyWindow?.performClose(sender)
        }
    }

    @objc func showAIConnections(_ sender: Any?) {
        WorkspaceWindowController.shared.ensureWindowVisible()
        AIClientDirectory.shared.refresh()
        WorkspaceController.shared.showingAIConnections = true
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        WorkspaceWindowController.shared.showHome()
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !runsDeveloperTool, !flag else { return true }
        WorkspaceWindowController.shared.showHome()
        return true
    }
}

extension AppDelegate {
    @objc func setMarkdownView(_ sender: NSMenuItem) {
        let document = WorkspaceWindowController.shared.activeDocument ?? NSDocumentController.shared.currentDocument
        guard let editor = (document as? MarkdownDocument)?.editor,
              let mode = MarkdownEditorController.Mode(rawValue: sender.tag) else { return }
        editor.setMode(mode)
    }
}
