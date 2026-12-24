import Foundation

/// 设置里每个 AI 客户端那一行的状态（ClaudeCodeSetup、ClaudeDesktopSetup 共用；设计 9.5 节）。
enum AIClientStatus: Equatable {
    case notInstalled
    case notConnected
    case connected
    /// Claude Code：连着这一份，但工具还没放行，每个工具都会问一次。再点「连接」补上。
    case connectedAsking
    /// 连着的是另一份 SkySheet（App 挪过位置，或者装过测试版）。
    case connectedElsewhere
    /// Claude 桌面版 / WorkBuddy：这次运行里改了它的配置，它还没退出过（只在启动时读）。
    /// `connecting`：改的是连上还是断开。
    case restartNeeded(connecting: Bool)
    /// WorkBuddy：配置已就绪且无需重启，但 `~/.workbuddy/mcp-approvals.json` 里还没有用户点击「信任」的记录。
    case trustNeeded
}

/// 包里的那个小程序：AI 客户端启动的就是它。`swift run` 直接跑的开发版里没有它。
enum AIHelper {
    /// 能写进 AI 客户端配置的那个路径。没有小程序、或者 App 在临时位置里跑时是 nil：设置和首页都按它决定给不给连接。
    static var url: URL? {
        guard !isTemporaryCopy else { return nil }
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/skyfolio-mcp")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// 没拖进「应用程序」、直接从安装包里打开（或者系统把刚下载的 App 挪到随机的只读位置去跑，App Translocation）：
    /// 退出或推出磁盘映像以后这个路径就没了，写进 AI 的配置等于给一个过后会断的连接。
    static let isTemporaryCopy = isTemporary(Bundle.main.bundleURL)

    /// 两种情况的卷都是只读的。只看路径在不在 `/Volumes` 下面会误伤装在外置硬盘上的 App。
    static func isTemporary(_ app: URL) -> Bool {
        if app.path.contains("/AppTranslocation/") { return true }
        return (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }

    /// 连不了的时候给用户看的原因；连得了是 nil。
    static var unavailableReason: String? { unavailableReason(temporary: isTemporaryCopy, hasHelper: url != nil) }

    static func unavailableReason(temporary: Bool, hasHelper: Bool) -> String? {
        if temporary {
            return String(localized: """
                SkyFolio is running from its disk image, so a connection made now would stop working later. Drag SkyFolio to \
                your Applications folder, open it from there, then connect.
                """)
        }
        return hasHelper ? nil : String(localized: "This copy of SkyFolio has no AI helper inside, so AI apps cannot connect to it.")
    }
}
