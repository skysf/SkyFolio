import AppKit
import Foundation
import Observation
import SkySheetCore
import SkySheetMCPKit

/// 首页与设置共用的 AI 客户端目录。覆盖常用客户端（含 WorkBuddy 国际/中国版、Antigravity、Codex、DeepSeek、Doubao）。
enum AIClientKind: String, CaseIterable, Identifiable, Sendable {
    case claudeCode
    case codex
    case claudeDesktop
    case antigravity
    case workBuddyGlobal
    case workBuddyChina
    case deepSeek
    case doubao
    case otherMCP

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claudeCode: String(localized: "Claude Code")
        case .codex: String(localized: "Codex")
        case .claudeDesktop: String(localized: "Claude Desktop")
        case .antigravity: String(localized: "Antigravity (Gemini)")
        case .workBuddyGlobal: String(localized: "WorkBuddy (Global)")
        case .workBuddyChina: String(localized: "WorkBuddy (China)")
        case .deepSeek: String(localized: "DeepSeek")
        case .doubao: String(localized: "Doubao")
        case .otherMCP: String(localized: "Other AI (MCP)")
        }
    }

    var subtitle: String {
        switch self {
        case .claudeCode: String(localized: "Terminal & Claude Desktop Code tab")
        case .codex: String(localized: "OpenAI Codex CLI & App")
        case .claudeDesktop: String(localized: "Claude macOS chat app")
        case .antigravity: String(localized: "Google Antigravity IDE & CLI")
        case .workBuddyGlobal: String(localized: "WorkBuddy International Edition")
        case .workBuddyChina: String(localized: "WorkBuddy China Edition")
        case .deepSeek: String(localized: "DeepSeek client / MCP bridge")
        case .doubao: String(localized: "Doubao desktop client / MCP")
        case .otherMCP: String(localized: "Cursor, Windsurf, or any stdio MCP client")
        }
    }

    var regionBadge: String? {
        switch self {
        case .workBuddyGlobal: "Global"
        case .workBuddyChina: "CN"
        default: nil
        }
    }

    var fallbackSymbol: String {
        switch self {
        case .claudeCode: "terminal"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .claudeDesktop: "sparkles"
        case .antigravity: "sparkle"
        case .workBuddyGlobal: "globe"
        case .workBuddyChina: "bubble.left.and.bubble.right"
        case .deepSeek: "waveform"
        case .doubao: "bubble.left"
        case .otherMCP: "point.3.connected.trianglepath.dotted"
        }
    }

    var bundleIdentifiers: [String] {
        switch self {
        case .claudeCode, .claudeDesktop:
            ["com.anthropic.claudefordesktop"]
        case .codex:
            ["com.openai.codex", "com.openai.chat"]
        case .antigravity:
            ["com.google.antigravity", "com.google.Antigravity", "com.google.Gemini"]
        case .workBuddyGlobal:
            ["com.tencent.workbuddy.global", "com.tencent.workbuddy", "com.tencent.codebuddy"]
        case .workBuddyChina:
            ["com.tencent.workbuddy.mac", "com.tencent.workbuddy.cn", "com.tencent.workbuddy", "com.tencent.codebuddy"]
        case .deepSeek:
            ["com.deepseek.chat", "com.deepseek.desktop"]
        case .doubao:
            ["com.bytedance.doubao", "com.larus.nova"]
        case .otherMCP:
            []
        }
    }

    var applicationNames: [String] {
        switch self {
        case .claudeCode, .claudeDesktop:
            ["Claude.app"]
        case .codex:
            ["Codex.app", "ChatGPT.app"]
        case .antigravity:
            ["Antigravity.app", "Google Antigravity.app", "Gemini.app"]
        case .workBuddyGlobal:
            ["WorkBuddy Global.app", "WorkBuddy.app", "CodeBuddy.app"]
        case .workBuddyChina:
            ["WorkBuddy.app", "WorkBuddy China.app", "CodeBuddy.app"]
        case .deepSeek:
            ["DeepSeek.app"]
        case .doubao:
            ["Doubao.app", "豆包.app"]
        case .otherMCP:
            []
        }
    }

    func setupPrompt(helper: String) -> String {
        let server = AIClientConfig.serverName
        switch self {
        case .claudeCode:
            return ClaudeCodeConfig.setupPrompt(helper: helper)
        case .claudeDesktop:
            return """
                Please connect SkyFolio to Claude Desktop by adding the stdio MCP server "\(server)" with command \
                "\(helper)" to ~/Library/Application Support/Claude/claude_desktop_config.json, then restart Claude Desktop \
                and call get_status to verify.
                """
        case .codex:
            return """
                Please connect SkyFolio to Codex: add a stdio MCP server named "\(server)" in ~/.codex/config.toml \
                pointing to command = "\(helper)", then restart Codex or reload MCP servers and call get_status.
                """
        case .antigravity:
            return """
                Please connect the SkyFolio local MCP server in Antigravity (Gemini) MCP settings:
                - Server name: \(server)
                - Transport: stdio
                - Command: \(helper)
                After adding it, call get_status to verify access to my SkyFolio projects and open files.
                """
        case .workBuddyGlobal:
            return """
                Please add SkyFolio as a local stdio MCP server in WorkBuddy (Global / International Edition):
                - Server name: \(server)
                - Command: \(helper)

                After saving the config, stop and ask me to restart WorkBuddy if needed and click Trust on "\(server)" \
                in Connectors → Custom Connectors. Do not click Trust yourself. Once I confirm in a new chat, call \
                get_status and list_workspace to verify access to my SkyFolio files.
                """
        case .workBuddyChina:
            return """
                Please add SkyFolio as a local stdio MCP server in WorkBuddy (China Edition):
                - Server name: \(server)
                - Command: \(helper)

                After saving ~/.workbuddy/mcp.json, stop and ask me to restart WorkBuddy and click Trust on "\(server)" \
                in Connectors → Custom Connectors. Do not click Trust yourself. Once I confirm in a new chat, call \
                get_status and list_workspace to verify access to my SkyFolio files.
                """
        case .deepSeek:
            return """
                Please configure a local stdio MCP server named "\(server)" for DeepSeek using this command:
                \(helper)
                Once connected, call get_status to inspect my open SkyFolio spreadsheets and documents.
                """
        case .doubao:
            return """
                Please configure a local stdio MCP server named "\(server)" for Doubao using this command:
                \(helper)
                Once connected, call get_status to inspect my open SkyFolio spreadsheets and documents.
                """
        case .otherMCP:
            return """
                Please add a local stdio MCP server named "\(server)" with this command:
                \(helper)
                Once connected, call get_status and list_workspace to browse my SkyFolio projects and open files.
                """
        }
    }
}

/// 汇总本机配置文件检测与实时 MCP 握手状态，供首页侧边栏卡片和 AI Connections 面板共用。
/// 历史调用只作短时活跃记录，与本机配置状态分开，避免断开或移除配置后一直假显示已连接。
@MainActor
@Observable
final class AIClientDirectory {
    static let shared = AIClientDirectory()

    /// 非配置型客户端最近一次工具调用后维持活跃显示的时长（秒）。
    static var liveActivityTTL: TimeInterval = 300

    /// 整窗截图模式（WorkspaceSnapshot）：侧栏卡片只显示命令行点名的客户端。不读本机 AI 客户端的配置，
    /// 也不碰 WorkBuddySetup（它把待重启状态存在 UserDefaults 里，截图不许读写作者的设置）。正常使用永远是 nil。
    static var snapshotClients: Set<AIClientKind>?

    private(set) var liveClients: [AIClientKind: Date] = [:]
    private(set) var liveOtherNames: [String] = []
    private(set) var configuredClients: Set<AIClientKind> = []
    var lastCopiedKind: AIClientKind?
    var lastCopiedPrompt: String?
    var lastCopiedIsVerification = false

    private let home = MCPBridge.realHomeDirectory()
    @ObservationIgnored private var expiryTask: Task<Void, Never>?

    private init() {
        guard Self.snapshotClients == nil else { return }
        refresh()
        // 应用级监听切回前台：哪怕用户先关了连接弹窗再去 WorkBuddy 点击「信任」或停用，回 SkyFolio 时首页侧栏也能立即刷新。
        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { AIClientDirectory.shared.refresh() }
        }
    }

    var helperPath: String {
        AIHelper.url?.path ?? "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp"
    }

    func refresh(now: Date = Date()) {
        guard Self.snapshotClients == nil else { return }
        let previouslyConfigured = configuredClients
        ClaudeCodeSetup.shared.refresh()
        ClaudeDesktopSetup.shared.refresh()
        WorkBuddySetup.shared.refresh()
        var detected: Set<AIClientKind> = []
        if isConfigured(ClaudeCodeSetup.shared.status) { detected.insert(.claudeCode) }
        if isConfigured(ClaudeDesktopSetup.shared.status) { detected.insert(.claudeDesktop) }
        if isConfigured(WorkBuddySetup.shared.status) { detected.insert(.workBuddyChina) }
        if codexConfigHasSkyFolio() { detected.insert(.codex) }
        if antigravityConfigHasSkyFolio() { detected.insert(.antigravity) }
        configuredClients = detected

        // 移除过期活跃记录；仅在客户端先前已在本机配置中、现在配置被移走时清掉对应活跃记录，
        // 保留通过项目级配置或临时 --mcp-config 实际连通的实时会话。
        liveClients = liveClients.filter { now.timeIntervalSince($0.value) <= Self.liveActivityTTL }
        for removed in previouslyConfigured.subtracting(detected) {
            liveClients.removeValue(forKey: removed)
        }
        if liveClients[.otherMCP] == nil { liveOtherNames = [] }
        scheduleNextExpiry()
    }

    /// 用户点击「Disconnect」后立即清掉该客户端的活跃和配置标记，并刷新按钮状态。
    func noteDisconnected(_ kind: AIClientKind) {
        liveClients.removeValue(forKey: kind)
        configuredClients.remove(kind)
        if kind == .otherMCP { liveOtherNames = [] }
        refresh()
    }

    /// 归一化 MCP 握手报上来的客户端名：WorkBuddy CLI 会把 MCP 服务名 `"skyfolio"` 当成 `clientInfo.name`，
    /// 若本机 WorkBuddy（中国版）已连接并信任则归属为 `"workbuddy-cn"`，否则返回 nil 让调用方回退为中性 `"AI"`，
    /// 避免首页冒出 `Other AI: skyfolio` 或把页签署名成 App 自己的名字。
    func resolvedClientName(_ rawName: String?) -> String? {
        if let rawName {
            let lowered = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if (lowered == MCPServerCore.serverName || lowered == "skysheet"),
               !isClientConfigured(.workBuddyChina) {
                // 用户刚在 WorkBuddy 点完「信任」就直接发消息时，可能还没切回过 SkyFolio，
                // 这里只刷新一次 WorkBuddy 磁盘状态，让首条工具调用就能正确归属为 WorkBuddy。
                WorkBuddySetup.shared.refresh()
                if isConfigured(WorkBuddySetup.shared.status) {
                    configuredClients.insert(.workBuddyChina)
                }
            }
        }
        return Self.resolveAmbiguousClientName(rawName, workBuddyChinaConnected: isClientConfigured(.workBuddyChina))
    }

    static func resolveAmbiguousClientName(_ rawName: String?, workBuddyChinaConnected: Bool) -> String? {
        guard let rawName else { return nil }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        if lowered == MCPServerCore.serverName || lowered == "skysheet" {
            return workBuddyChinaConnected ? "workbuddy-cn" : nil
        }
        return trimmed
    }

    /// 每次收到 MCP 工具调用时记录对端客户端名：即便没有公开本地配置文件的客户端，连上后也会在首页显示已连接。
    func noteConnectedClient(_ rawName: String?, at now: Date = Date()) {
        guard let resolved = resolvedClientName(rawName) else { return }
        let lowered = resolved.lowercased()
        if lowered.contains("claude-code") || lowered.contains("claude code") {
            liveClients[.claudeCode] = now
        } else if lowered.contains("claude") {
            liveClients[.claudeDesktop] = now
        } else if lowered.contains("codex") {
            liveClients[.codex] = now
        } else if lowered.contains("antigravity") || lowered.contains("gemini") {
            liveClients[.antigravity] = now
        } else if lowered.contains("workbuddy") || lowered.contains("codebuddy") {
            if lowered.contains("cn") || lowered.contains("china") {
                liveClients[.workBuddyChina] = now
            } else if lowered.contains("global") || lowered.contains("intl") || lowered.contains("international") {
                liveClients[.workBuddyGlobal] = now
            } else if WorkBuddySetup.shared.isInstalled {
                liveClients[.workBuddyChina] = now
            } else {
                liveClients[.workBuddyGlobal] = now
            }
        } else if lowered.contains("deepseek") {
            liveClients[.deepSeek] = now
        } else if lowered.contains("doubao") || lowered.contains("豆包") {
            liveClients[.doubao] = now
        } else {
            liveClients[.otherMCP] = now
            let brand = AIAuthorship.brand(ofClient: resolved)
            if !liveOtherNames.contains(brand) { liveOtherNames.append(brand) }
        }
        scheduleNextExpiry()
    }

    /// 仅反映本机配置文件是否已经接好（用来决定 Claude Code / Desktop / WorkBuddy 显示 Connect 还是 Disconnect）。
    func isClientConfigured(_ kind: AIClientKind) -> Bool {
        if let fixed = Self.snapshotClients { return fixed.contains(kind) }
        switch kind {
        case .claudeCode: return isConfigured(ClaudeCodeSetup.shared.status)
        case .claudeDesktop: return isConfigured(ClaudeDesktopSetup.shared.status)
        case .workBuddyChina: return isConfigured(WorkBuddySetup.shared.status)
        default: return configuredClients.contains(kind)
        }
    }

    func isConnected(_ kind: AIClientKind, now: Date = Date()) -> Bool {
        if isClientConfigured(kind) { return true }
        if let seen = liveClients[kind], now.timeIntervalSince(seen) <= Self.liveActivityTTL {
            return true
        }
        return false
    }

    var connectedKinds: [AIClientKind] {
        let now = Date()
        return AIClientKind.allCases.filter { isConnected($0, now: now) }
    }

    /// 复制完整的连接设置提示词（始终包含配置步骤，供 `Copy Setup Prompt` 按钮使用）。
    @discardableResult
    func copySetupPrompt(for kind: AIClientKind) -> String {
        let prompt = kind.setupPrompt(helper: helperPath)
        storeCopiedPrompt(prompt, for: kind, isVerification: false)
        return prompt
    }

    /// 复制已连接后的精简验证提示词（供已连接状态的 `Copy Prompt` 按钮使用）。
    @discardableResult
    func copyVerificationPrompt(for kind: AIClientKind) -> String {
        let prompt = "Call SkyFolio's get_status and list_workspace tools to verify access to my open spreadsheets and projects."
        storeCopiedPrompt(prompt, for: kind, isVerification: true)
        return prompt
    }

    private func storeCopiedPrompt(_ prompt: String, for kind: AIClientKind, isVerification: Bool) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        lastCopiedKind = kind
        lastCopiedPrompt = prompt
        lastCopiedIsVerification = isVerification
    }

    /// 自检或切换环境时重置实时握手缓存。
    func resetLiveClientsForTesting() {
        expiryTask?.cancel()
        expiryTask = nil
        liveClients = [:]
        liveOtherNames = []
    }

    /// 在最近一条活跃记录到期时自动清理并触发 `@Observable` 刷新，避免侧栏闲置时一直停在绿色已连接状态。
    private func scheduleNextExpiry() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let earliest = liveClients.values.min() else { return }
        let delay = max(0.05, earliest.addingTimeInterval(Self.liveActivityTTL).timeIntervalSinceNow + 0.05)
        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            let now = Date()
            let updated = self.liveClients.filter { now.timeIntervalSince($0.value) <= Self.liveActivityTTL }
            if updated.count != self.liveClients.count {
                self.liveClients = updated
                if updated[.otherMCP] == nil { self.liveOtherNames = [] }
            }
            self.scheduleNextExpiry()
        }
    }

    private func isConfigured(_ status: AIClientStatus) -> Bool {
        switch status {
        case .connected, .connectedAsking: return true
        default: return false
        }
    }

    private func codexConfigHasSkyFolio() -> Bool {
        let path = home + "/.codex/config.toml"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return Self.codexConfigHasSkyFolio(text: text, expectedHelperPath: AIHelper.url?.path)
    }

    /// 解析 Codex `config.toml` 的 `[mcp_servers.*]` 区块：忽略注释、禁用项（`enabled = false`）以及指向其他副本的路径。
    static func codexConfigHasSkyFolio(text: String, expectedHelperPath: String?) -> Bool {
        var inMCPServerSection = false
        var currentEnabled = true
        var currentCommand: String?

        func matchesCurrentSection() -> Bool {
            guard inMCPServerSection, currentEnabled, let cmd = currentCommand else { return false }
            if let expectedHelperPath {
                return URL(fileURLWithPath: cmd).standardizedFileURL.path == URL(fileURLWithPath: expectedHelperPath).standardizedFileURL.path
            }
            return URL(fileURLWithPath: cmd).lastPathComponent == "skyfolio-mcp"
        }

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = stripTOMLComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                if matchesCurrentSection() { return true }
                let header = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                let rest = header.hasPrefix("mcp_servers.") ? header.dropFirst("mcp_servers.".count) : Substring()
                let isSubtable = !(rest.hasPrefix("\"") && rest.hasSuffix("\"")) && rest.contains(".")
                inMCPServerSection = header.hasPrefix("mcp_servers.") && !isSubtable
                currentEnabled = true
                currentCommand = nil
                continue
            }
            guard inMCPServerSection, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if key == "enabled" {
                if value == "false" { currentEnabled = false }
                else if value == "true" { currentEnabled = true }
            } else if key == "command" {
                currentCommand = unquoteTOMLString(value)
            }
        }
        return matchesCurrentSection()
    }

    private static func stripTOMLComment(_ line: String) -> String {
        var inDouble = false
        var inSingle = false
        var escaped = false
        var out = ""
        for ch in line {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if inDouble && ch == "\\" {
                out.append(ch)
                escaped = true
                continue
            }
            if !inSingle && ch == "\"" {
                inDouble.toggle()
            } else if !inDouble && ch == "'" {
                inSingle.toggle()
            } else if !inDouble && !inSingle && ch == "#" {
                break
            }
            out.append(ch)
        }
        return out
    }

    private static func unquoteTOMLString(_ raw: String) -> String? {
        if raw.hasPrefix("\""), raw.hasSuffix("\""), raw.count >= 2 {
            let inner = String(raw.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        if raw.hasPrefix("'"), raw.hasSuffix("'"), raw.count >= 2 {
            return String(raw.dropFirst().dropLast())
        }
        return nil
    }

    private func antigravityConfigHasSkyFolio() -> Bool {
        let candidates = [
            home + "/.gemini/antigravity/mcp_config.json",
            home + "/.gemini/antigravity-cli/mcp_config.json",
            home + "/.gemini/settings.json",
        ]
        for path in candidates {
            if let data = FileManager.default.contents(atPath: path),
               let command = AIClientConfig.command(in: data) {
                if let expected = AIHelper.url?.path {
                    if URL(fileURLWithPath: command).standardizedFileURL.path == URL(fileURLWithPath: expected).standardizedFileURL.path {
                        return true
                    }
                } else if URL(fileURLWithPath: command).lastPathComponent == "skyfolio-mcp" {
                    return true
                }
            }
        }
        return false
    }
}
