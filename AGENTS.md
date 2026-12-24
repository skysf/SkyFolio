# SkyFolio

所有 AI（Claude、Codex 或别的）共用这一份说明；CLAUDE.md 只有一句话，把这份引进来。
这一页只放每次都得看的几条和一张文档目录，细节按需去对应的文档里找。要改哪方面，就改那份文档，别把细节写回这里，免得它越来越长。

SkyFolio 是给 AI 用的轻量文件 App，读写 xlsx / csv、Word、PPT 和 Markdown，给 PDF 加文字和图片、导出成新文件。Mac、iPhone、iPad 共用文档核心。
Claude Code、Codex 等通过 Mac 的 MCP（`skyfolio`）读表和文档、改 Word、PPT 和 Markdown，把计算结果写进新 sheet。原始工作表和 PDF 保持原样。

## 开工前

- **待办只记在 `TODO.md`**（作者 2026-11-26 定，别处不另列）：开工前先读；第一次回复作者时，用两三句话提醒他还剩什么没做；
  做完一项就从那里删掉，新发现、暂时不修的问题也记进去。
- **现在在哪**：M9 Markdown 编辑、M11 PDF、M12 Word 编辑、M13 PPT（三端手动编辑，Mac 的 MCP 也能改）已实现，还没在真机上验过的见 TODO.md。M5 仍在打磨，里程碑见设计第十三节。本机装的 Mac 版在 `/Applications/SkyFolio.app`
  （`ai.skylu.skyfolio`，Developer ID 签名、已公证），版本看它的 Info.plist，这里不记（记过的 0.3.12 早过时了），打新版从那个号往上加，Codex 通过 `skyfolio-mcp` 连接。
- **本机和 CI 的分工**（作者 2026-11-26 定）：默认在本机编译，只跑和改动相关的小测试；完整自检、UI 套件、模拟器这些重的放 CI。
  本机有空时，重的也可以在本机跑，不用排 CI 的队（作者 2026-12-24 定）。
  推代码用 `scripts/ci.py push`，机器优先给 SkyCut（2026-12-24 定）。细节见 `docs/development.md`。
- 和作者沟通用中文；注释和文档用中文，写「为什么」；界面文字只用英文。

## 硬规矩

1. `SampleData/` 是作者的真实财务数据：永远不进仓库，也不进 issue、PR、提交说明；测试只用 `Fixtures/`。
2. 原始 sheet 对 AI 只读（设计第 12 条）；保存的六道保险（设计第十节）任何改动都不许绕开。
3. 不认识的东西原样保留：xlsx 里读不懂的部件和元素、公式原文、文件里的缓存值，一律不改、不丢。
4. 不通过包管理器引第三方库（`Package.swift` 没有 `dependencies`）。别人的开源代码只能按设计第 7 条复制进 `ThirdParty/<项目名>/`：
   许可证和 AGPL-3.0 兼容，带原许可证和 `SOURCE.md`（出处、提交、改了什么），从此当自己的代码维护。
5. 签名只经 `scripts/signing/` 里的脚本（`sign-app.sh` 签名，`notarize.sh` 公证，`upload-ios.sh` 归档、上传 iPhone 和 iPad 版）。证书按发布渠道选（作者 2026-11-26 定，细节见 `docs/release.md`）：
   商店外的 Mac 版用 Developer ID 并公证，上 App Store 用 Apple Distribution。签名和公证只在本机做，私钥和凭据不进 CI、
   不进仓库。证书永远不重建（包括旧的「Skylu Signing」），这台机器上没有就停下来问作者。
   签名证书、公证凭据和 App Store Connect API 这台机器上都已经配好，所有 App 共用，名字和用法写在本机的全局规则里
   （见第 8 条）。不新建证书或凭据，不找作者要密码或 .p8，不读取、打印、复制任何密钥。公证不是 Accepted 就停下看日志。
   步骤见 `docs/release.md`。
6. MCP：小程序的 stdout 只写 MCP 消息；工具清单只有一份（`SkySheetMCPKit`）；给模型看的文字只用英文，总说明不超过
   2,048 个字符。
7. main 禁止直推：开分支、提 PR，CI 绿了再合。
8. 这个仓库是公开的：作者的个人信息（姓名、Team ID、账号状态、生意情况、本机凭据和基础设施的细节）不写进仓库，
   也不进 issue、PR、提交说明。这些写在作者本机给几家 AI 共用的全局规则里，仓库里只写「见本机全局规则」。
   编译要用的（Xcode 工程里的 Team ID、`packaging/signing-identity.sha1`、脚本里的默认值）照旧留在仓库。
   `Fixtures/` 里只放编造的数据（见 `Fixtures/README.md`）。

## 工作方式（作者定）

- **授权**（2026-11-16 定，2026-12-18 确认仍有效）：取舍由 AI 直接定，定完在汇报里说明理由，不用一个个问作者。
  这几种照旧先问：碰到硬规矩的；删除、强推这类撤不回的；对外发布、改线上内容的（先说要改什么）；作者在对话里说了要先讨论的。
- **测试和审查**（2026-12-24 定）：真机检查作者不做了。AI 能在后台测的自己测，测不了的照实写进 `TODO.md`，不等作者。
  方案写完直接动手，不等作者看。一个 PR 最多请 Codex 审一次，审完也只修一轮。
- **Master 分工**：作者说「你是 Master」时，这个会话只指挥、不动手写代码：写任务单、派活、盯进度、读报告和 CI、做决定、向作者汇报。
  写代码派 Claude 子会话（Opus，强度 xhigh）；审查派 Codex（用它配置里的默认模型，现在是 gpt-6.2-sol，强度 xhigh）。
  同一时间只跑一个重任务。细节见 `docs/development.md`「多个 AI 怎么分工」。

## 文档目录

| 要找 | 看哪里 |
|---|---|
| 所有没做完的事 | `TODO.md` |
| 每条决定和理由（下称「设计」） | `docs/plans/2026-10-08-skysheet-design.md` |
| 2026-11-15、11-16 定的计划：同一个 App 还开 Word 和 Markdown、改名 SkyFolio、以后给别人用（下称「新方案」）。按设计第十三节的里程碑一步步做，还没做的别当成已经有了 | `docs/plans/2026-11-15-skyfolio-word-markdown.md` |
| 2026-12-23 定的 PDF 方案（M11） | `docs/plans/2026-12-23-pdf.md` |
| Word 编辑怎么做的（M12），还差什么 | `docs/plans/2026-12-24-word-editing.md` |
| PPT 怎么做的（M13），还差什么 | `docs/plans/2026-12-24-pptx.md` |
| Excel 公式怎么兼容（表格引用、数组公式），还差什么 | `docs/plans/2026-12-24-excel-formulas.md` |
| 编译、自检、CI、截图、测速、试 MCP；写代码的规矩；多个 AI 怎么分工 | `docs/development.md` |
| 打包、签名、公证；Apple 开发者账号；发布渠道 | `docs/release.md` |
| MCP 的长期约束 | `docs/architecture/mcp.md` |
| 真机检查清单，每个里程碑一份 | `docs/testing/` |

新写的文档：方案和拍板放 `docs/plans/`，长期约束放 `docs/architecture/`，真机清单放 `docs/testing/`；
开发、发布的操作细节补进上面那两份。
