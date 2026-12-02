import CryptoKit
import Foundation
import SkySheetMCPKit

/// WorkBuddy（中国版）`~/.workbuddy/mcp.json` 增删与 `~/.workbuddy/mcp-approvals.json` 只读信任校验。
@MainActor
func workBuddyConfigChecks() {
    let helper = "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp"
    let sha256Hex: (Data) -> String = { data in
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    let connect = { (data: Data?) throws(AIClientConfig.FormatError) -> Data? in
        try WorkBuddyConfig.connecting(helper: helper, in: data)
    }
    let disconnect = WorkBuddyConfig.disconnecting(in:)

    group("workbuddy: mcp.json incremental edits") {
        // 已有其他本地 MCP（如 skycut）时，原样保留并追加 skyfolio。
        let existing = """
            {
              "mcpServers": {
                "skycut": {
                  "args": [],
                  "command": "/Applications/SkyCut.app/Contents/Helpers/skycut-mcp"
                }
              }
            }
            """
        let added = """
            {
              "mcpServers": {
                "skycut": {
                  "args": [],
                  "command": "/Applications/SkyCut.app/Contents/Helpers/skycut-mcp"
                },
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": []
                }
              }
            }
            """
        checkEdit(connect, existing, added, "adds skyfolio alongside existing server")
        checkEdit(connect, added, nil, "already connected and enabled: nothing to write")
        checkEdit(disconnect, added, existing, "disconnecting restores exact original bytes")
        checkEdit(disconnect, existing, nil, "not connected: nothing to remove")
        checkEdit(disconnect, nil, nil, "missing file: nothing to remove")

        // 不存在时新建带末尾换行的标准配置。
        let fresh = """
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": []
                }
              }
            }

            """
        checkEdit(connect, nil, fresh, "missing file writes valid mcpServers with trailing newline")
    }

    group("workbuddy: re-enables disabled entry, duplicate keys, and remote conflict protection") {
        let disabled = """
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Users/me/Downloads/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": [],
                  "env": {
                    "SKYSHEET_MCP_NO_LAUNCH": "1"
                  },
                  "disabled": true
                }
              }
            }
            """
        let reenabled = """
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": [],
                  "env": {
                    "SKYSHEET_MCP_NO_LAUNCH": "1"
                  }
                }
              }
            }
            """
        check(WorkBuddyConfig.isDisabled(in: Data(disabled.utf8)), "detects disabled: true")
        checkEqual(WorkBuddyConfig.enabledCommand(in: Data(disabled.utf8)), nil, "disabled server is not treated as enabled")
        checkEdit(connect, disabled, reenabled, "updates command, removes disabled: true, and preserves env")
        check(!WorkBuddyConfig.isDisabled(in: Data(reenabled.utf8)), "re-enabled entry is no longer disabled")
        checkEqual(WorkBuddyConfig.enabledCommand(in: Data(reenabled.utf8)), helper, "enabledCommand returns updated helper")

        // 仅 disabled: true、command 已经一致时也要移除 disabled。
        let disabledSameCmd = """
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": [],
                  "disabled": true
                }
              }
            }
            """
        let enabledSameCmd = """
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": []
                }
              }
            }
            """
        checkEdit(connect, disabledSameCmd, enabledSameCmd, "clears disabled: true even when command matches")

        // disabled: false 视为已启用，不无谓重写文件。
        let explicitlyEnabled = """
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": [],
                  "disabled": false
                }
              }
            }
            """
        check(!WorkBuddyConfig.isDisabled(in: Data(explicitlyEnabled.utf8)), "disabled: false is enabled")
        checkEdit(connect, explicitlyEnabled, nil, "disabled: false with matching command needs no write")

        // 重复键与 JS JSON.parse 及编辑端 JSONText 一致按末项生效：先 true 后 false 应判为已启用，先 false 后 true 应判为禁用。
        let dupTrueThenFalse = Data("""
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "disabled": true,
                  "disabled": false
                }
              }
            }
            """.utf8)
        check(!WorkBuddyConfig.isDisabled(in: dupTrueThenFalse), "duplicate disabled: true then false resolves to enabled (last key wins)")
        checkEqual(WorkBuddyConfig.enabledCommand(in: dupTrueThenFalse), helper, "last-key-wins enabledCommand matches JSON.parse")
        checkEdit(connect, String(decoding: dupTrueThenFalse, as: UTF8.self), nil, "duplicate true-then-false needs no write")

        let dupFalseThenTrue = Data("""
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "disabled": false,
                  "disabled": true
                }
              }
            }
            """.utf8)
        check(WorkBuddyConfig.isDisabled(in: dupFalseThenTrue), "duplicate disabled: false then true resolves to disabled (last key wins)")
        checkEqual(WorkBuddyConfig.enabledCommand(in: dupFalseThenTrue), nil, "last-key-wins disabled hides enabledCommand")

        // 同名远程 MCP 条目（含 url/headers 且无本地 command）必须拒绝覆盖，保留用户配置。
        let remoteEntry = """
            {
              "mcpServers": {
                "skyfolio": {
                  "url": "https://mcp.example.com/skyfolio",
                  "headers": {
                    "Authorization": "Bearer secret"
                  }
                }
              }
            }
            """
        checkRefused(connect, remoteEntry, "remote MCP entry")
        checkRefused(
            { (data: Data?) throws(AIClientConfig.FormatError) -> Data? in
                try ClaudeDesktopConfig.connecting(helper: helper, in: data)
            },
            remoteEntry,
            "remote MCP entry"
        )
    }

    group("workbuddy: malformed configs are left alone") {
        checkRefused(connect, "{broken", "not valid JSON")
        checkRefused(connect, #"{"mcpServers":[]}"#, "not an object")
        checkRefused(disconnect, #"{"mcpServers":"bad"}"#, "not an object")
    }

    group("workbuddy: read-only approval hash matches McpTrustStore") {
        // 与 WorkBuddy 5.11.3 真实落盘的 mcp-approvals.json 逐字对齐的测试向量。
        let mcp = Data("""
            {
              "mcpServers": {
                "skyfolio": {
                  "args": [],
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp"
                }
              }
            }
            """.utf8)
        let expectedKey = "a2db17c3cc5281e2137d17519e00ddf476030ff48726ce934fed522e98c99f2e::skyfolio"
        checkEqual(WorkBuddyConfig.approvalKey(in: mcp, sha256Hex: sha256Hex), expectedKey,
                   "approvalKey matches WorkBuddy sha256 hash")

        let validApprovals = Data("{\n  \"\(expectedKey)\": 1796186008313\n}\n".utf8)
        check(WorkBuddyConfig.isApproved(in: mcp, approvals: validApprovals, sha256Hex: sha256Hex),
              "recognizes approved timestamp")
        check(!WorkBuddyConfig.isApproved(in: mcp, approvals: nil, sha256Hex: sha256Hex),
              "missing approvals file is not approved")
        check(!WorkBuddyConfig.isApproved(in: mcp, approvals: Data("{}".utf8), sha256Hex: sha256Hex),
              "empty approvals is not approved")
        check(!WorkBuddyConfig.isApproved(in: mcp, approvals: Data("{\"\(expectedKey)\": \"bad\"}".utf8), sha256Hex: sha256Hex),
              "non-numeric approval value is rejected")

        // 重复审批键按末项生效。
        let dupApprovals = Data("{\"\(expectedKey)\": 1000, \"\(expectedKey)\": 2000}".utf8)
        checkEqual(WorkBuddyConfig.approvalTimestamp(in: mcp, approvals: dupApprovals, sha256Hex: sha256Hex), 2000,
                   "duplicate approval key uses last value")

        // WorkBuddy 5.11.3 规则：cwd 用 trim 判非空但按原文散列；args/env 过滤掉 null、数组和对象。
        let rawCwdAndNonScalars = Data("""
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": ["--b", 42, true, null, ["nested"], {"k": "v"}, "--a"],
                  "env": {
                    "KEEP_STR": "1",
                    "KEEP_NUM": 7,
                    "KEEP_BOOL": false,
                    "DROP_NULL": null,
                    "DROP_ARR": [1],
                    "DROP_OBJ": {"a": 1},
                    "DUP_DROPPED": "old",
                    "DUP_DROPPED": null
                  },
                  "cwd": "/tmp/dir with space "
                }
              }
            }
            """.utf8)
        checkEqual(
            WorkBuddyConfig.approvalMaterial(in: rawCwdAndNonScalars),
            "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp|--a,--b,42,true|KEEP_BOOL,KEEP_NUM,KEEP_STR|/tmp/dir with space ",
            "approvalMaterial preserves raw untrimmed cwd and drops non-scalar args/env"
        )

        // 纯空白 cwd 视为未设置，不追加末段。
        let whitespaceCwd = Data("""
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": [],
                  "cwd": "   \\t  "
                }
              }
            }
            """.utf8)
        checkEqual(WorkBuddyConfig.approvalKey(in: whitespaceCwd, sha256Hex: sha256Hex), expectedKey,
                   "whitespace-only cwd is omitted just like WorkBuddy toTransport")

        // args / env / cwd 变化时哈希变化，旧审批不误算为已信任。
        let withExtra = Data("""
            {
              "mcpServers": {
                "skyfolio": {
                  "command": "/Applications/SkyFolio.app/Contents/Helpers/skyfolio-mcp",
                  "args": ["--b", "--a"],
                  "env": { "Z": "1", "A": "2" },
                  "cwd": "/tmp"
                }
              }
            }
            """.utf8)
        check(!WorkBuddyConfig.isApproved(in: withExtra, approvals: validApprovals, sha256Hex: sha256Hex),
              "changed args/env/cwd invalidates stale approval")
        if let extraKey = WorkBuddyConfig.approvalKey(in: withExtra, sha256Hex: sha256Hex) {
            let extraApprovals = Data("{\"\(extraKey)\": 1796186008999}".utf8)
            check(WorkBuddyConfig.isApproved(in: withExtra, approvals: extraApprovals, sha256Hex: sha256Hex),
                  "matching hash with args/env/cwd is recognized")
        }
    }

    group("workbuddy: disk backup, idempotency, and unreadable file protection") {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("skyfolio-workbuddy-check-\(getpid())")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let path = WorkBuddyConfig.configPath(home: folder.path)
        let original = Data("{\n  \"mcpServers\": {\n    \"skycut\": {\n      \"command\": \"/x\"\n    }\n  }\n}\n".utf8)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try original.write(to: URL(fileURLWithPath: path))
        try AIClientConfig.update(at: path, connect)
        checkEqual(WorkBuddyConfig.enabledCommand(in: FileManager.default.contents(atPath: path)), helper, "written to disk")
        checkEqual(FileManager.default.contents(atPath: path + ".skyfolio-backup"), original, "original backed up before first edit")
        check(!FileManager.default.fileExists(atPath: WorkBuddyConfig.approvalsPath(home: folder.path)),
              "SkyFolio never creates or writes mcp-approvals.json")
        try AIClientConfig.update(at: path, disconnect)
        checkEqual(FileManager.default.contents(atPath: path), original, "disconnect restores exact original bytes")

        // 现有文件不可读（权限 000）时必须抛错停止，绝不能误判成文件不存在而覆盖原文件。
        if geteuid() != 0 {
            let lockedPath = folder.appendingPathComponent("locked-mcp.json").path
            try original.write(to: URL(fileURLWithPath: lockedPath))
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedPath)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockedPath) }
            var threw = false
            do {
                try AIClientConfig.update(at: lockedPath, connect)
            } catch {
                threw = true
            }
            check(threw, "unreadable existing config throws instead of overwriting")
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockedPath)
            checkEqual(FileManager.default.contents(atPath: lockedPath), original,
                       "unreadable existing config stays untouched byte for byte")
            check(!FileManager.default.fileExists(atPath: lockedPath + ".skyfolio-backup"),
                  "no bogus backup created on read failure")
        }
    }
}
