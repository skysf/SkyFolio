import Foundation

// MARK: - AI 客户端的配置文件：两家共用的那部分（设计 9.5 节）
//
// 管什么：读 `mcpServers.skyfolio.command`（连的是哪一份 skyfolio-mcp；Claude Code 的 ~/.claude.json 和 Claude 桌面版的
// claude_desktop_config.json 都这么写）；改文件的规矩：先让 JSONSerialization 验合法，不合法（带注释的也算）一个字节都不写；
// 第一次改之前在旁边备份；软链接写进它指向的文件；原子写回；没有要改的就不写。
// 不管什么：每家改哪一处、怎么改（ClaudeCodeConfig、ClaudeDesktopConfig，都按原文只动那一处：JSONText）。

public enum AIClientConfig {
    public static let serverName = MCPServerCore.serverName

    public struct FormatError: Error, Equatable {
        public let message: String
    }

    /// 配置里 skyfolio 连的小程序路径；没连或为空返回 nil（重复键与 JS JSON.parse 一致按末项生效）。
    public static func command(in data: Data?) -> String? {
        guard let data, !data.isEmpty,
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any],
              let text = JSONText(data),
              let servers = text.root.member("mcpServers")?.value,
              let entry = servers.member(serverName)?.value,
              let path = entry.member("command")?.value.string,
              !path.isEmpty else { return nil }
        return path
    }

    /// 扫好的原文；没有文件、空文件返回 nil。不合法的、根不是对象的报 `invalid`：一个字节都不碰。
    static func scan(_ data: Data?, invalid: FormatError) throws(FormatError) -> JSONText? {
        guard let data, !data.allSatisfy(JSONText.isWhitespace) else { return nil }
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any], let text = JSONText(data) else {
            throw invalid
        }
        return text
    }

    /// 让 `mcpServers.skyfolio` 启动 `helper`（Claude Desktop 和 WorkBuddy 共用这套原文编辑内核）。
    /// 没有就加在 `mcpServers` 末尾；指着别的小程序只换 `command` 字符串，保留用户自定义的 `env`/`cwd` 等；
    /// `clearDisabled` 为 true 时一并删掉条目里阻止启用的 `"disabled": true`；
    /// 若已有同名远程 MCP 条目（带 `url` 等且无本地 `command`），则抛 `remoteEntryConflict` 拒绝静默覆盖。
    /// 已经是目标状态返回 nil：不碰文件。
    static func connectingServer(
        helper: String,
        in data: Data?,
        clearDisabled: Bool = false,
        trailingNewline: Bool = false,
        notJSON: FormatError,
        serversNotObject: FormatError,
        remoteEntryConflict: FormatError? = nil,
        writeFailure: FormatError
    ) throws(FormatError) -> Data? {
        let name = serverName
        let entry = JSONNewValue.object([("command", .string(helper)), ("args", .array([]))])
        guard let text = try scan(data, invalid: notJSON) else {
            let rendered = JSONLayout().render(.object([("mcpServers", .object([(name, entry)]))]), indent: "")
            return Data((trailingNewline ? rendered + "\n" : rendered).utf8)
        }
        guard let servers = text.root.member("mcpServers") else {
            return text.addingMember("mcpServers", .object([(name, entry)]), to: text.root, in: nil)
        }
        guard servers.value.members != nil else { throw serversNotObject }
        guard let current = servers.value.member(name) else {
            return text.addingMember(name, entry, to: servers.value, in: servers)
        }
        guard let command = current.value.member("command"), let path = command.value.string, !path.isEmpty else {
            if let remoteEntryConflict, isRemoteServerEntry(current.value) {
                throw remoteEntryConflict
            }
            return text.replacingValue(current.value, with: entry, in: current)
        }

        var working = text
        var changed = false
        if path != helper {
            guard let updated = JSONText(working.replacingValue(command.value, with: .string(helper), in: command)) else {
                throw writeFailure
            }
            working = updated
            changed = true
        }
        if clearDisabled,
           let updatedServers = working.root.member("mcpServers"),
           let updatedCurrent = updatedServers.value.member(name),
           let effectiveDisabled = updatedCurrent.value.member("disabled"),
           working.bytes[effectiveDisabled.value.start..<effectiveDisabled.value.end].elementsEqual("true".utf8)
        {
            // 末项 disabled 为 true 时，移除该条目里所有 disabled 键（含可能存在的重复键），确保恢复启用。
            while let s = working.root.member("mcpServers"),
                  let cur = s.value.member(name),
                  let members = cur.value.members,
                  let index = members.lastIndex(where: { $0.key == "disabled" })
            {
                guard let next = JSONText(working.removingMember(at: index, of: cur.value)) else {
                    throw writeFailure
                }
                working = next
                changed = true
            }
        }
        return changed ? Data(working.bytes) : nil
    }

    /// 去掉 `mcpServers.skyfolio`（写了几次去几次），只删它和它的逗号；`mcpServers` 空了留着 `{}`。没有返回 nil：不碰文件。
    static func disconnectingServer(
        in data: Data?,
        notJSON: FormatError,
        serversNotObject: FormatError,
        writeFailure: FormatError
    ) throws(FormatError) -> Data? {
        guard var text = try scan(data, invalid: notJSON) else { return nil }
        var changed = false
        while let servers = text.root.member("mcpServers") {
            guard let members = servers.value.members else { throw serversNotObject }
            guard let index = members.lastIndex(where: { $0.key == serverName }) else { break }
            guard let next = JSONText(text.removingMember(at: index, of: servers.value)) else {
                throw writeFailure
            }
            text = next
            changed = true
        }
        return changed ? Data(text.bytes) : nil
    }

    /// 改配置文件：读 → 改 → 原子写回；`transform` 返回 nil（没有要改的）就一个字节都不写。
    /// 只有明确「文件不存在」时才按新建处理；权限不足、是目录或其他 I/O 错误直接抛出，绝不拿新文件覆盖读不到的原配置。
    /// 第一次改之前在旁边备份一份原文件（`.skyfolio-backup`），改坏了能找回来。备份用复制、权限跟着原文件：
    /// Claude 桌面版的配置只许自己读（0600），写一份新文件会变成谁都能读。
    /// 它是软链接（dotfiles 常这么放）就写进它指向的文件：原子写是「写临时文件再改名」，直接写会把链接换成普通文件。
    /// 客户端或编辑器可能正好在我们读完以后改了它：写回之前再读一次，变了就拿新内容重做，不拿旧内容盖掉别人的修改。
    /// 连着几次都在变就不写，报出来。
    public static func update(at path: String, _ transform: (Data?) throws(FormatError) -> Data?) throws {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        for _ in 0..<4 {
            let original = try readExistingIfPresent(at: target)
            guard let next = try transform(original) else { return }
            let backup = path + ".skyfolio-backup"
            if original != nil, !FileManager.default.fileExists(atPath: backup) {
                try FileManager.default.copyItem(atPath: target.path, toPath: backup)
            }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard try readExistingIfPresent(at: target) == original else { continue }
            try next.write(to: target, options: .atomic)
            return
        }
        throw FormatError(message: "another program keeps changing it. Try again in a moment.")
    }

    /// 识别带 `url`（或 `serverUrl`/`httpUrl`、或 `type` 为 http/sse）的远程 MCP 条目，防止覆盖用户的远程配置和请求头。
    private static func isRemoteServerEntry(_ value: JSONTextValue) -> Bool {
        guard value.members != nil else { return false }
        for key in ["url", "serverUrl", "httpUrl"] {
            if let url = value.member(key)?.value.string,
               !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }
        if let type = value.member("type")?.value.string?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           ["http", "sse", "streamable-http", "streamable_http"].contains(type)
        {
            return true
        }
        return false
    }

    private static func readExistingIfPresent(at url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch {
            if isNoSuchFileError(error) { return nil }
            throw error
        }
    }

    private static func isNoSuchFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOENT)
        {
            return true
        }
        return false
    }
}
