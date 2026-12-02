import Foundation

// MARK: - WorkBuddy（中国版）的 MCP 配置与只读信任校验
//
// WorkBuddy 5.11.x 把用户自定义 MCP 存在 `~/.workbuddy/mcp.json`，并把用户的信任确认存在
// `~/.workbuddy/mcp-approvals.json`（键为 `<sha256(trustMaterial)>::<serverName>`）。
//
// 职责边界：
// - `mcp.json`：按原文只增删 `mcpServers.skyfolio`（复用 AIClientConfig + JSONText，保留 skycut 等其他条目与用户自定义字段），
//   如果该条目之前被停用（`"disabled": true`）则一并恢复启用；遇到同名远程 MCP 条目则报错不覆盖。
// - `mcp-approvals.json`：**只读不写**。它是 WorkBuddy 面向用户的安全授信边界，SkyFolio 只读取它判断用户是否已在
//   WorkBuddy 内点击「信任」，绝不代写或绕过。
// - 依赖约束：SkySheetMCPKit 与 `skyfolio-mcp` 小程序共用，保持只依赖 Foundation，具体 SHA-256 由 App 侧注入。

public enum WorkBuddyConfig {
    /// 本机 WorkBuddy（中国版）的真实 Bundle ID（主用 `com.tencent.workbuddy.mac`）。
    public static let bundleIdentifiers = [
        "com.tencent.workbuddy.mac",
        "com.tencent.workbuddy.cn",
    ]

    public static func configDirectory(home: String) -> String {
        home + "/.workbuddy"
    }

    public static func configPath(home: String) -> String {
        configDirectory(home: home) + "/mcp.json"
    }

    public static func approvalsPath(home: String) -> String {
        configDirectory(home: home) + "/mcp-approvals.json"
    }

    private static let notJSON = AIClientConfig.FormatError(
        message: "WorkBuddy's MCP config file is not valid JSON, so SkyFolio left it alone.")
    private static let serversNotObject = AIClientConfig.FormatError(
        message: "\"mcpServers\" in WorkBuddy's MCP config file is not an object, so SkyFolio left it alone.")
    private static let remoteEntryConflict = AIClientConfig.FormatError(
        message: "An existing \"skyfolio\" server in WorkBuddy's MCP config is a remote MCP entry, so SkyFolio left it alone.")
    private static let writeFailure = AIClientConfig.FormatError(
        message: "SkyFolio could not write WorkBuddy's MCP config file.")

    /// 让 `mcpServers.skyfolio` 启动 `helper` 并处于启用状态。已经是目标状态返回 nil：不碰文件。
    public static func connecting(helper: String, in data: Data?) throws(AIClientConfig.FormatError) -> Data? {
        try AIClientConfig.connectingServer(
            helper: helper,
            in: data,
            clearDisabled: true,
            trailingNewline: true,
            notJSON: notJSON,
            serversNotObject: serversNotObject,
            remoteEntryConflict: remoteEntryConflict,
            writeFailure: writeFailure
        )
    }

    /// 去掉 `mcpServers.skyfolio`（不碰 `mcp-approvals.json` 和其他条目）。没有返回 nil：不碰文件。
    public static func disconnecting(in data: Data?) throws(AIClientConfig.FormatError) -> Data? {
        try AIClientConfig.disconnectingServer(
            in: data,
            notJSON: notJSON,
            serversNotObject: serversNotObject,
            writeFailure: writeFailure
        )
    }

    /// `mcpServers.skyfolio` 是否被 WorkBuddy 标记为 `"disabled": true`（与 JS `JSON.parse` 一致按末项生效）。
    public static func isDisabled(in data: Data?) -> Bool {
        guard let (text, entry) = serverEntry(in: data),
              let disabled = entry.member("disabled")?.value else { return false }
        return text.bytes[disabled.start..<disabled.end].elementsEqual("true".utf8)
    }

    /// 已启用的 `mcpServers.skyfolio.command`；缺条目或被停用返回 nil。
    public static func enabledCommand(in data: Data?) -> String? {
        guard !isDisabled(in: data) else { return nil }
        return AIClientConfig.command(in: data)
    }

    /// 按 WorkBuddy 5.11.3 `toTransport` + `trustMaterial` 的实际规则拼出待散列的原文（只读核对用）：
    /// - `args` 仅保留 `string | number | boolean`（滤掉 `null`、数组、对象），按 UTF-16 排序并以 `,` 连接；
    /// - `env` 先按末项去重，仅保留值为 `string | number | boolean` 的键，按 UTF-16 排序并以 `,` 连接；
    /// - `cwd` 去空白判非空后，按**原始未裁剪字符串**拼入末段。
    public static func approvalMaterial(in mcpData: Data?) -> String? {
        guard let (text, entry) = serverEntry(in: mcpData),
              let command = entry.member("command")?.value.string,
              !command.isEmpty else { return nil }

        let rawArgs = entry.member("args")?.value.elements ?? []
        let sortedArgs = rawArgs
            .compactMap { scalarString($0, in: text) }
            .sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }

        var envByKey: [String: JSONTextValue] = [:]
        if let envMembers = entry.member("env")?.value.members {
            for member in envMembers {
                envByKey[member.key] = member.value
            }
        }
        let sortedEnvKeys = envByKey.compactMap { key, value in
            scalarString(value, in: text) != nil ? key : nil
        }.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }

        var parts = [command, sortedArgs.joined(separator: ","), sortedEnvKeys.joined(separator: ",")]
        if let cwd = entry.member("cwd")?.value.string,
           !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            parts.append(cwd)
        }
        return parts.joined(separator: "|")
    }

    /// 计算 `skyfolio` 在 `mcp-approvals.json` 中的审批键：`"<sha256Hex(material)>::skyfolio"`。
    public static func approvalKey(in mcpData: Data?, sha256Hex: (Data) -> String) -> String? {
        guard let material = approvalMaterial(in: mcpData) else { return nil }
        return "\(sha256Hex(Data(material.utf8)))::\(AIClientConfig.serverName)"
    }

    /// 只读读取 `mcp-approvals.json` 里当前 `skyfolio` 对应的审批时间戳（重复键按末项生效）；缺失或非法返回 nil。
    public static func approvalTimestamp(
        in mcpData: Data?,
        approvals approvalsData: Data?,
        sha256Hex: (Data) -> String
    ) -> Double? {
        guard let approvalsData, !approvalsData.isEmpty,
              let key = approvalKey(in: mcpData, sha256Hex: sha256Hex),
              (try? JSONSerialization.jsonObject(with: approvalsData)) is [String: Any],
              let text = JSONText(approvalsData),
              let value = text.root.member(key)?.value,
              case .scalar = value.kind,
              let decoded = try? JSONValue.decode(Data(text.bytes[value.start..<value.end])),
              let number = decoded.doubleValue,
              number.isFinite else { return nil }
        return number
    }

    /// 只读检查 `mcp-approvals.json` 是否已包含当前 `mcp.json` 中 `skyfolio` 的有效审批时间戳。
    public static func isApproved(
        in mcpData: Data?,
        approvals approvalsData: Data?,
        sha256Hex: (Data) -> String
    ) -> Bool {
        approvalTimestamp(in: mcpData, approvals: approvalsData, sha256Hex: sha256Hex) != nil
    }

    private static func serverEntry(in data: Data?) -> (JSONText, JSONTextValue)? {
        guard let data, !data.isEmpty,
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any],
              let text = JSONText(data),
              let servers = text.root.member("mcpServers")?.value,
              let entry = servers.member(AIClientConfig.serverName)?.value,
              entry.members != nil else { return nil }
        return (text, entry)
    }

    /// 与 WorkBuddy 5.11.3 的 `toScalarString` 对齐：只接收 string / number / boolean，忽略 null、数组和对象。
    private static func scalarString(_ value: JSONTextValue, in text: JSONText) -> String? {
        switch value.kind {
        case .string(let string):
            return string
        case .scalar:
            let slice = text.bytes[value.start..<value.end]
            if slice.elementsEqual("true".utf8) { return "true" }
            if slice.elementsEqual("false".utf8) { return "false" }
            if slice.elementsEqual("null".utf8) { return nil }
            guard let decoded = try? JSONValue.decode(Data(slice)),
                  let number = decoded.doubleValue,
                  number.isFinite else { return nil }
            if number == 0 { return "0" }
            if let exact = decoded.numberText { return exact }
            return String(number)
        case .array, .object:
            return nil
        }
    }
}
