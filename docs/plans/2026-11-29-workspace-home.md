# SkyFolio 统一工作区主页与项目管理方案（方案 B）

> 2026-11-29 作者拍板：采用方案 B（单窗口左侧项目栏 + 顶部多标签 + 同窗分屏），覆盖 Mac、iPad、iPhone 三端，并通过 MCP 开放工作区能力给 AI。

## 一、拍板决定一览

| 方面 | 决定 | 理由 |
| --- | --- | --- |
| **窗口形态** | **方案 B**：Mac 单窗口一体化（左侧可折叠项目与文件树 + 顶部多标签 + 同窗 `Split` 分屏）；移动端提供统一项目与文件库及会话内多文档切换条 | 比独立弹窗更聚焦、不散乱；同时保留 `Split` 分屏满足表格与合同对照 |
| **文件组织** | **A + B 结合**：`Recent` / `Pinned`（保留散落文件在原位置）+ `Projects`（1 个项目 = 1 个真实文件夹，支持子目录浏览，隐藏不支持的杂项） | 与 Finder、iCloud Drive、iOS「文件」和未来 Mac 沙盒完全一致，不搬动原文件 |
| **存储与 iCloud** | 用户可自由选择存在 **本机** 或 **iCloud Drive**；移动端启用 `iCloud.ai.skylu.skyfolio` 容器 entitlement 并支持登记已有文件夹与持久化书签，Mac 端优先对齐同一 iCloud 容器目录 | 零自研同步冲突风险，且 iCloud Drive 项目与外部文件夹在 Mac / iPad / iPhone 均可原生互通 |
| **新建文件** | 支持新建空白 `.xlsx` 和 `.md`；项目内新建直接落当前项目，全局新建落用户选定的默认存储位置，均经 `NewFile` 写入不覆盖已有文件 | 衔接自动保存与版本历史，最少步骤即可开始工作 |
| **首页 AI 连接状态** | 仅 Mac 端侧边栏底部展示实时连接状态；弹窗列出 Claude Code、Codex、Claude Desktop、Antigravity (Gemini)、WorkBuddy (Global / China)、DeepSeek、Doubao 与 Other AI (MCP)；每个客户端均可一键 `Copy Setup Prompt` | 公开面向多 AI 客户端；图标直接读取本机已安装 App 的真实 macOS 图标，不手绘仿冒图标，未安装时退回克制的系统符号 |
| **MCP 工作区权限** | 默认 **L2**（`list_workspace` 只读浏览 + `create_file` 项目内安全新建不覆盖）；用户可在设置开启 **L3**（`manage_workspace` 创建/重命名/取消登记项目与删除项目内文件） | 删除必须弹窗向用户确认，用户同意后移入系统废纸篓（`trashItem`），无人响应 60 秒自动拒绝，不卡死 MCP |

## 二、安全与架构边界

1. **所有文档仍由 `NSDocumentController` 正常托管**：Mac 统一工作区只承接视图展示、标签切换与菜单转发，关闭标签与关窗一律走 `NSDocument.canClose`，表格视图直连文档级 `UndoManager`，分屏菜单转发按焦点窗格路由，不绕开自动保存、版本历史、崩溃恢复、外部修改冲突检测或「原始 sheet 对 AI 只读」。
2. **后台自检隔离**：`WorkspaceWindowController.usesUnifiedWindow` 在无头自检与截图/测速模式（`activationPolicy == .prohibited`）下关闭，既有 UI 回归套件不受影响。
3. **路径边界防御**：`WorkspaceStore` 在登记项目时记录目录的 `(device, inode)` 身份，后续访问前核对目录身份且拒绝将授权转给替换目录或符号链接；`resolveSafeSubpath` 与 `isURL(_:inside:)` 拒绝 `..`、兄弟目录同前缀、逃逸软链与悬空软链；`delete_file` 即使在 L3 也保护所有（含嵌套）已登记项目根、拒绝回收有未保存改动的工作簿，并在用户确认后重新核验 L3 权限、边界与对象 inode。
