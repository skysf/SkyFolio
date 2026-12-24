import AppKit
import Observation
import SkySheetMCPKit

/// 「连接 Claude Code」（设计 9.5 节，照 SrtFlow 的 AIClientSetup；Claude 桌面版是另一家，见 ClaudeDesktopSetup）：
/// 跑 `claude mcp add --scope user skyfolio -- <包里的 skyfolio-mcp>`，再往 ~/.claude/settings.json 的 permissions.allow 里加
/// `mcp__skyfolio`（按原文只插这一条，第一次改之前备份；`AIClientConfig.update`）。找不到 claude 命令行就给「复制一段话」。
/// 状态有五种：没装 Claude Code / 没连接 / 已连接 / 连着但每次都会问（没放行）/ 连着另一份 SkyFolio（App 挪过位置）。
@MainActor
@Observable
final class ClaudeCodeSetup {
    static let shared = ClaudeCodeSetup()

    private(set) var status: AIClientStatus = .notInstalled
    private(set) var busy = false
    var message: String?

    private let home = MCPBridge.realHomeDirectory()
    private var configPath: String { home + "/.claude.json" }
    private var settingsPath: String { home + "/.claude/settings.json" }

    private init() {}

    /// Claude Code 的命令行装在哪（官方安装器、npm、Homebrew 几个常见位置）。
    var cli: URL? {
        [home + "/.local/bin/claude", home + "/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
         home + "/.npm-global/bin/claude", home + "/.bun/bin/claude"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    func refresh() {
        guard FileManager.default.fileExists(atPath: configPath) || cli != nil else {
            status = .notInstalled
            return
        }
        guard let command = AIClientConfig.command(in: FileManager.default.contents(atPath: configPath)) else {
            status = .notConnected
            return
        }
        guard command == AIHelper.url?.path else {
            status = .connectedElsewhere
            return
        }
        status = ClaudeCodeConfig.allows(in: FileManager.default.contents(atPath: settingsPath)) ? .connected : .connectedAsking
    }

    func connect() async {
        guard let helper = AIHelper.url, let cli else { return }
        busy = true
        defer {
            busy = false
            refresh()
        }
        // 已经有一条的话 add 会失败：先删再加（删不掉 = 本来就没有，不算错）。
        _ = await ChildProcess.exitStatus(cli, ["mcp", "remove", "--scope", "user", AIClientConfig.serverName])
        let status = await ChildProcess.exitStatus(cli, ["mcp", "add", "--scope", "user", AIClientConfig.serverName,
                                                         "--", helper.path])
        guard status == 0 else {
            message = String(localized: "Could not connect: claude mcp add exited with \(status).")
            return
        }
        do {
            try AIClientConfig.update(at: settingsPath, ClaudeCodeConfig.allowing(in:))
            message = String(localized: """
                Connected. Start a new Claude Code session so it picks up SkyFolio; it will use SkyFolio's tools without asking.
                """)
        } catch let error as AIClientConfig.FormatError {
            message = String(localized: "Connected, but SkyFolio could not update Claude Code's settings: \(error.message)")
        } catch {
            message = String(localized: "Connected, but SkyFolio could not update Claude Code's settings: \(error.localizedDescription)")
        }
    }

    func disconnect() async {
        guard let cli else { return }
        busy = true
        defer {
            busy = false
            refresh()
        }
        let status = await ChildProcess.exitStatus(cli, ["mcp", "remove", "--scope", "user", AIClientConfig.serverName])
        if let failure = Self.disconnectFailure(exit: status, configAfter: FileManager.default.contents(atPath: configPath)) {
            message = failure
            return
        }
        try? AIClientConfig.update(at: settingsPath, ClaudeCodeConfig.disallowing(in:))
        message = String(localized: "Disconnected. Restart Claude Code to finish.")
    }

    /// 断开没成的话说明原因。以配置文件为准，不看退出码：本来就没有这一条时 `claude mcp remove` 也报非零，那不算失败。
    static func disconnectFailure(exit status: Int32, configAfter: Data?) -> String? {
        guard AIClientConfig.command(in: configAfter) != nil else { return nil }
        return String(localized: """
            Could not disconnect: claude mcp remove exited with \(status), and SkyFolio is still in Claude Code's settings.
            """)
    }

    func copyPrompt() {
        guard let helper = AIHelper.url?.path else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ClaudeCodeConfig.setupPrompt(helper: helper), forType: .string)
        message = String(localized: "Copied. Paste it into Claude Code.")
    }
}

/// 跑一个外部命令、等它结束，只拿退出码（照 SrtFlow 的 ChildProcess）。用结束回调接 continuation，不占着线程等。
enum ChildProcess {
    static func exitStatus(_ executable: URL, _ arguments: [String]) async -> Int32 {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: -1)
            }
        }
    }
}
