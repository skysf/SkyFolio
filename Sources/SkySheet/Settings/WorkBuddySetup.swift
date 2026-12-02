import AppKit
import CryptoKit
import Foundation
import Observation
import SkySheetMCPKit

/// 「连接 WorkBuddy（中国版）」：往 `~/.workbuddy/mcp.json` 增删 `mcpServers.skyfolio`，
/// 并只读核对 `~/.workbuddy/mcp-approvals.json` 判断用户是否已在 WorkBuddy 里点击「信任」。
///
/// WorkBuddy 5.11.x 的两点行为决定了这里的交互：
/// 1. 它的 `UserMcpProvider` 不监听 `mcp.json` 的外部改动，只在启动时读一次；若点连接/断开时它正开着，
///    必须重启 WorkBuddy（提供显式的 `Restart WorkBuddy` 按钮走优雅退出，不静默强杀），列表与会话才会同步。
///    为了防止用户重开 SkyFolio 后丢失待重启状态，这里把「尚未退出的 WorkBuddy 进程快照」持久化到 UserDefaults。
/// 2. 它把首次授信存在 `mcp-approvals.json`，这是 WorkBuddy 的安全边界：SkyFolio 只读不写，
///    通过状态与引导文案提醒用户到「连接器 → 自定义连接器」点击「信任」；切回 SkyFolio 时自动刷新变绿。
@MainActor
@Observable
final class WorkBuddySetup {
    static let shared = WorkBuddySetup()

    private struct PendingRestart: Codable, Equatable {
        struct ProcessSnapshot: Codable, Equatable {
            var pid: Int32
            var launchTimestamp: TimeInterval?
        }

        var connecting: Bool
        var processes: [ProcessSnapshot]
        var approvalTimestamp: Double?
    }

    private static let pendingDefaultsKey = "WorkBuddySetup.pendingRestart"

    private(set) var status: AIClientStatus = .notInstalled
    private(set) var restarting = false
    var message: String?

    /// 改过 `mcp.json` 时 WorkBuddy 正开着且那些进程还没退出：跨 SkyFolio 重启保留，直到对应进程退出或磁盘配置被改回。
    private var pendingRestart: PendingRestart?
    /// 用户主动点了 `Restart WorkBuddy`：监听到 WorkBuddy 退出后自动重新拉起。
    private var reopenOnQuit = false
    /// 退出前记下被优雅退出的那个 `.app` 路径，确保装在非默认位置时重启也能拉起同一份 WorkBuddy。
    private var reopenAppURL: URL?
    @ObservationIgnored private var restartTimeoutTask: Task<Void, Never>?

    private let home = MCPBridge.realHomeDirectory()
    private var configPath: String { WorkBuddyConfig.configPath(home: home) }
    private var approvalsPath: String { WorkBuddyConfig.approvalsPath(home: home) }

    private init() {
        pendingRestart = Self.loadPendingRestart()
        _ = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let app, WorkBuddySetup.shared.matchesWorkBuddy(app) else { return }
                WorkBuddySetup.shared.workBuddyQuit(excluding: app)
            }
        }
    }

    var appURL: URL? {
        for bundleID in WorkBuddyConfig.bundleIdentifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return url
            }
        }
        // 按路径回退时也核验 CFBundleIdentifier，避免把同路径的 WorkBuddy 国际版错认成中国版并误退它的会话。
        let candidates = [
            "/Applications/WorkBuddy.app",
            home + "/Applications/WorkBuddy.app",
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            if Self.isChinaEditionBundle(at: url) {
                return url
            }
        }
        return nil
    }

    var isInstalled: Bool {
        appURL != nil || FileManager.default.fileExists(atPath: WorkBuddyConfig.configDirectory(home: home))
    }

    private var runningApplications: [NSRunningApplication] {
        // didTerminateApplicationNotification 触发瞬间，runningApplications 里可能还留着刚退出的实例，
        // 过滤掉 isTerminated == true，避免误判为「仍在运行」而吞掉退出结算。
        NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && matchesWorkBuddy($0) }
    }

    var isRunning: Bool {
        !runningApplications.isEmpty
    }

    /// 给界面展示的引导文案：显式错误/状态消息优先，其次按待重启/待信任状态自动给出指引，重开 SkyFolio 后也能看到。
    var guidanceMessage: String? {
        if let message, !message.isEmpty { return message }
        switch status {
        case .restartNeeded(connecting: true):
            return Self.restartToConnectGuidance
        case .restartNeeded(connecting: false):
            return Self.restartToDisconnectGuidance
        case .trustNeeded:
            return Self.trustGuidance
        default:
            return nil
        }
    }

    func refresh() {
        guard isInstalled else {
            status = .notInstalled
            setPendingRestart(nil)
            return
        }

        let mcpData = FileManager.default.contents(atPath: configPath)
        let approvalsData = FileManager.default.contents(atPath: approvalsPath)
        let command = WorkBuddyConfig.enabledCommand(in: mcpData)
        let helper = AIHelper.url?.path
        let currentApproval = WorkBuddyConfig.approvalTimestamp(
            in: mcpData,
            approvals: approvalsData,
            sha256Hex: Self.sha256Hex
        )

        if let pending = pendingRestart {
            // 若当时记录的 WorkBuddy 进程都已退出（哪怕是在 SkyFolio 关闭期间重启的），或配置文件已被外部改回，清掉待重启标记。
            let staleRunning = matchesAnyRecordedProcess(pending.processes)
            let externallyChanged = pending.connecting ? (helper == nil || command != helper) : (command != nil)
            if !staleRunning || externallyChanged {
                setPendingRestart(nil)
                clearRoutineGuidance()
            } else if pending.connecting, let helper, command == helper,
                      let currentApproval, currentApproval != pending.approvalTimestamp
            {
                // 用户未重启，而是在 WorkBuddy 弹窗里保存并点了新的「信任」：直接结算为已连接。
                setPendingRestart(nil)
                clearRoutineGuidance()
                status = .connected
                return
            } else {
                status = .restartNeeded(connecting: pending.connecting)
                return
            }
        }

        guard let command else {
            status = .notConnected
            return
        }
        guard let helper, command == helper else {
            status = .connectedElsewhere
            return
        }
        if currentApproval != nil {
            status = .connected
            clearRoutineGuidance()
        } else {
            status = .trustNeeded
        }
    }

    func connect() {
        defer {
            refresh()
            AIClientDirectory.shared.refresh()
        }
        guard write(connecting: true) else { return }
        let mcpData = FileManager.default.contents(atPath: configPath)
        let approvalsData = FileManager.default.contents(atPath: approvalsPath)
        let approvalTimestamp = WorkBuddyConfig.approvalTimestamp(
            in: mcpData,
            approvals: approvalsData,
            sha256Hex: Self.sha256Hex
        )

        let running = currentProcessSnapshots()
        if !running.isEmpty {
            setPendingRestart(PendingRestart(connecting: true, processes: running, approvalTimestamp: approvalTimestamp))
            message = Self.restartToConnectGuidance
        } else {
            setPendingRestart(nil)
            message = approvalTimestamp == nil ? Self.trustGuidance : nil
        }
    }

    func disconnect() {
        defer {
            refresh()
            AIClientDirectory.shared.refresh()
        }
        guard write(connecting: false) else { return }
        let running = currentProcessSnapshots()
        if !running.isEmpty {
            setPendingRestart(PendingRestart(connecting: false, processes: running, approvalTimestamp: nil))
            message = Self.restartToDisconnectGuidance
        } else {
            setPendingRestart(nil)
            message = String(localized: "Disconnected.")
        }
    }

    /// 仅由用户显式点击 `Restart WorkBuddy` 按钮触发：走 `terminate()` 优雅退出，退出后自动重开；超时不强杀。
    func restartWorkBuddy() {
        guard !restarting else { return }
        let apps = runningApplications
        guard !apps.isEmpty else {
            let wasConnecting = pendingRestart?.connecting
            setPendingRestart(nil)
            refresh()
            if wasConnecting == true {
                message = status == .connected ? nil : Self.trustGuidance
            } else if wasConnecting == false {
                message = String(localized: "Disconnected.")
            }
            AIClientDirectory.shared.refresh()
            openWorkBuddy()
            return
        }
        restarting = true
        reopenOnQuit = true
        reopenAppURL = apps.first?.bundleURL ?? appURL
        for app in apps {
            _ = app.terminate()
        }
        restartTimeoutTask?.cancel()
        // WorkBuddy 的 SandboxCenter 优雅退出宽限期为 6 秒，整机退完通常需 2~8 秒；
        // 用 250ms 轻量轮询配合 didTerminate 通知，既不等死也不漏掉退出，15 秒仍未退出再回退手动提示。
        restartTimeoutTask = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(15)
            while !Task.isCancelled {
                guard let self, self.restarting else { return }
                if apps.allSatisfy(\.isTerminated), !self.isRunning {
                    self.workBuddyQuit()
                    return
                }
                if ContinuousClock.now >= deadline { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled, let self, self.restarting else { return }
            let disconnecting = (self.pendingRestart?.connecting == false)
            self.restarting = false
            self.reopenOnQuit = false
            self.reopenAppURL = nil
            self.message = disconnecting
                ? String(localized: "WorkBuddy stayed open. Quit it with ⌘Q to finish disconnecting.")
                : String(localized: """
                    WorkBuddy stayed open. Quit it with ⌘Q and reopen it, then open Connectors → Custom Connectors \
                    and click Trust on "skyfolio".
                    """)
            self.refresh()
        }
    }

    /// 打开 WorkBuddy（未运行时拉起，已运行时切到前台）。
    func openWorkBuddy(preferredURL: URL? = nil) {
        if let app = runningApplications.first {
            app.activate(options: [.activateAllWindows])
            return
        }
        let candidateURL = preferredURL.flatMap { Self.isChinaEditionBundle(at: $0) ? $0 : nil } ?? appURL
        guard let url = candidateURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
            Task { @MainActor in
                WorkBuddySetup.shared.refresh()
                AIClientDirectory.shared.refresh()
            }
        }
    }

    // MARK: 内部处理

    private static func isChinaEditionBundle(at url: URL) -> Bool {
        guard let id = Bundle(url: url)?.bundleIdentifier else { return false }
        return WorkBuddyConfig.bundleIdentifiers.contains(id)
    }

    private func matchesWorkBuddy(_ app: NSRunningApplication) -> Bool {
        if let id = app.bundleIdentifier {
            return WorkBuddyConfig.bundleIdentifiers.contains(id)
        }
        if let url = app.bundleURL {
            return Self.isChinaEditionBundle(at: url)
        }
        return false
    }

    private func currentProcessSnapshots() -> [PendingRestart.ProcessSnapshot] {
        runningApplications.map {
            PendingRestart.ProcessSnapshot(
                pid: $0.processIdentifier,
                launchTimestamp: $0.launchDate?.timeIntervalSince1970
            )
        }
    }

    private func matchesAnyRecordedProcess(_ records: [PendingRestart.ProcessSnapshot]) -> Bool {
        guard !records.isEmpty else { return false }
        let live = runningApplications
        return live.contains { app in
            records.contains { record in
                guard app.processIdentifier == record.pid else { return false }
                if let liveLaunch = app.launchDate?.timeIntervalSince1970,
                   let recordedLaunch = record.launchTimestamp
                {
                    return abs(liveLaunch - recordedLaunch) < 2.0
                }
                return true
            }
        }
    }

    private func setPendingRestart(_ value: PendingRestart?) {
        pendingRestart = value
        if let value, let encoded = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(encoded, forKey: Self.pendingDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.pendingDefaultsKey)
        }
    }

    private static func loadPendingRestart() -> PendingRestart? {
        guard let data = UserDefaults.standard.data(forKey: pendingDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(PendingRestart.self, from: data)
    }

    private func workBuddyQuit(excluding terminatedApp: NSRunningApplication? = nil) {
        // 等同一批所有实例都退出后再结算，避免双进程残留。
        let stillRunning = runningApplications.contains { app in
            if let terminatedApp, app.processIdentifier == terminatedApp.processIdentifier {
                return false
            }
            return true
        }
        guard !stillRunning else { return }
        let shouldReopen = reopenOnQuit
        let launchURL = reopenAppURL
        let wasConnecting = pendingRestart?.connecting
        restartTimeoutTask?.cancel()
        restartTimeoutTask = nil
        restarting = false
        reopenOnQuit = false
        reopenAppURL = nil
        setPendingRestart(nil)

        refresh()
        if wasConnecting == true {
            message = status == .connected ? nil : Self.trustGuidance
        } else if wasConnecting == false {
            message = String(localized: "Disconnected.")
        }
        AIClientDirectory.shared.refresh()

        if shouldReopen {
            // 留 400ms 让 Electron 释放单实例锁与守护套接字，避免刚退出立刻拉起撞锁。
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                self?.openWorkBuddy(preferredURL: launchURL)
            }
        }
    }

    private func write(connecting: Bool) -> Bool {
        do {
            if connecting {
                guard let helper = AIHelper.url?.path else { return false }
                try AIClientConfig.update(at: configPath) { data throws(AIClientConfig.FormatError) in
                    try WorkBuddyConfig.connecting(helper: helper, in: data)
                }
            } else {
                try AIClientConfig.update(at: configPath, WorkBuddyConfig.disconnecting(in:))
            }
            return true
        } catch let error as AIClientConfig.FormatError {
            message = String(localized: "Could not update WorkBuddy's settings: \(error.message)")
        } catch {
            message = String(localized: "Could not update WorkBuddy's settings: \(error.localizedDescription)")
        }
        return false
    }

    private func clearRoutineGuidance() {
        if message == Self.trustGuidance
            || message == Self.restartToConnectGuidance
            || message == Self.restartToDisconnectGuidance
        {
            message = nil
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static var restartToConnectGuidance: String {
        String(localized: """
            Added to WorkBuddy. Click Restart WorkBuddy (or quit with ⌘Q and reopen), then open Connectors → Custom \
            Connectors and click Trust on "skyfolio".
            """)
    }

    static var trustGuidance: String {
        String(localized: """
            Added to WorkBuddy. Open Connectors → Custom Connectors in WorkBuddy, click Trust on "skyfolio", \
            then start a new chat.
            """)
    }

    static var restartToDisconnectGuidance: String {
        String(localized: "Removed from WorkBuddy's settings. Restart WorkBuddy to unload SkyFolio from active sessions.")
    }
}
