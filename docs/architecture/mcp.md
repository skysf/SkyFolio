# AI 接口（MCP）：让 Claude Code 和 Claude 桌面版读表、算数、写进新 sheet

> 已生效的长期约束（M4 落地，2026-10-09；同一天加了 Claude 桌面版的普通聊天；2026-10-14 加了 edit_rows_columns）。产品决定和理由见设计文档第九节、8.3 节、
> 第 12、13、14、17、23 条。
> 结构和大部分规矩从 SrtFlow 搬来（它的 `docs/architecture/ai-control-mcp.md`），这里只写 SkySheet 自己的样子。

## 一、结构：三段，活只在 App 里做

```
Claude Code ──MCP（stdio，一行一条 JSON）──▶ skyfolio-mcp ──Unix socket──▶ SkyFolio（AIToolRouter → AI*Tools）
```

| 部分 | 在哪 | 管什么 |
| --- | --- | --- |
| `SkySheetMCPKit`（库） | `Sources/SkySheetMCPKit/` | MCP 协议（`MCPServerCore`，两代客户端）、工具清单（`MCPToolName` + 说明）、总说明、通道格式与 socket 收发、AI 客户端配置文件的改法（`AIClientConfig` + `ClaudeCodeConfig` / `ClaudeDesktopConfig`）。只依赖 Foundation，小程序和 App 共用 |
| `skyfolio-mcp`（小程序） | `Sources/SkySheetMCP/`，打包进 `SkyFolio.app/Contents/Helpers/` | 握手和工具清单当场回，工具调用转给 App；App 没开就 `open -g` 拉起来（带 `--launched-by-ai`） |
| App 这一头 | `Sources/SkySheet/AI/` | `AIBridgeServer` 听 socket → `AIToolRouter` 排队、穷举分派 → `AIWorkbookTools` / `AIReadTools` / `AIWriteTools` / `AIRowColumnTools` / `AIDocumentTools`；`AISession` 管这一轮 |

1. **工具清单只有一份**（`MCPToolName`）：小程序回清单、App 分派都 switch 它，加工具漏了哪边编译不过。清单由小程序给，
   不为了列清单把 App 拉起来。
2. **stdout 只写 MCP 消息**，调试输出写 stderr。
3. **给模型看的文字只用英文**：总说明 ≤ 2,048 个字符（Claude Code 只读这么多，超了静默截掉）、前 512 个字符自成一体、
   目录里有每个工具名；每个工具说明也 ≤ 2,048。选项词表（数字格式预设）在 `MCPVocabulary` 抄一份，自检和
   `FormatPreset.allCases` 对账。都钉在 `Sources/SkySheetChecks/MCPChecks.swift`。
4. **工具自己的失败是工具结果**（`isError: true` + 一句英文），不是协议错误。只有没有这个工具 / 方法、解析不了才回 JSON-RPC 错误。
5. **只读的和改东西的分开**（`readOnlyHint`）：get_status、describe_sheet、read_range、query、evaluate、list_functions、check_formulas、export_sheet、show、describe_document、read_document、find_in_document、list_workspace 只读。

## 二、通道

- 一次调用一条连接（连上 → 一行请求 → 一行回答 → 断开），带通道版本号，对不上回「请重启 Claude Code」。
- socket：`~/Library/Application Support/ai.skylu.skyfolio/mcp.sock`（按 bundle id 分；太长退到 /tmp，用 FNV 哈希，
  **不能用 `hashValue`**）。目录 0700、socket 0600、`getpeereid` 核用户号；还有人在听就不抢。
- 阻塞收发只在自己开的 `Thread` 上，不进 Swift 并发的协作线程池。
- 小程序拉起 App 那一次，结果前面加一句（`MCPBridge.relaunchNote`）：之前开的工作簿和文档都需要重新打开。
- **被 AI 拉起来时不许弹模态框**（没人看着，调用会一直挂着）：不弹「打开」面板；恢复副本的提示等用户自己切到 SkySheet 再问，
  而且只问启动时就在的那些（这次运行里写的属于开着的文档，2026-10-09 端到端时抓到）。

- **调用按到达顺序一个接一个做**（`AIToolRouter`）：AI 会在一条消息里并排发几个调用（先 add_sheet 再 write_cells），后面的要看得到
  前面的结果。`get_status` 只看不改，不排队。唯一能中途让出队伍的是等 PDF 文字的 `describe_document`、`read_document`、
  `find_in_document`（`AIToolCall.leaveQueue`，2026-12-24）：一份要读几分钟的 PDF 不许堵住后面的表格、Markdown 工具。
  让出之前先定好是哪份文档、记下「当前文档」、搜完 Markdown 和 Word；让出以后只许读那份 PDF 的文字（没有工具能改它，早读晚读一样），
  不许改界面、「当前文档」和已读标记。`show` 要翻页、切标签，先后不能乱，所以不让队，只等文字 5 秒。
- **等 PDF 文字的时限从请求到达算起，一共 50 秒**（`AIToolCall.textWait`），排队的时间和一次搜几份都算在里面。小程序的 socket 等 120 秒，
  但用 MCP 的 TypeScript SDK 写的客户端默认 60 秒就断。到点先回「还在读」并点名是哪几份，读的活不停，再问就有。

## 三、工具在 App 里怎么做（每一条都是约束）

1. **写入只认 AI 的 sheet**（`AIContext.requireAISheet`）：原始 sheet 一律拒绝，话里直接说「add_sheet copy_from 复制一份再改」。
   「AI 的 sheet」= `SheetRole.ai`：AI 用 add_sheet 建的，或者用户在页签右键里标的。
2. **一个工具 = 一步撤销**：改工作簿只走 `AIContext.change` → `AIUndoGrouping.step` → `SheetSession.apply`。撤销管理器按事件
   自动分组，AI 的调用不是事件，不显式分组的话 AI 的每一步堆进同一组、⌘Z 一按全退（SrtFlow 踩过）。包的那一段不许有 await。
   **要拒绝的在开组之前拒绝**：组开了再抛错，关上的空组会把用户刚 ⌘Z 撤掉的那一步挤出重做栈，撤销栈顶也多一个没名字的空组
   （PR #15 审查实测）。会改原始 sheet 公式的改名、删表、插删走 `AIContext.changeSparingOriginals`（先在副本上做、查，通过了才开组
   换上结果），合并超过上限在 `change` 之前查。main 原有的几处拒绝（名字不合规矩、合并会丢内容、插删挤出表外……）还在组里抛，待修。
3. **AI 的 undo 撤不到用户的活**：`AISession` 记着撤销栈顶上连着几步是 AI 的；用户在 AI 之后改过就拒绝。
4. **这一轮**：AI 第一次改一个工作簿时存一份快照，30 秒没有新调用算结束；「撤销这一轮」= 换回快照（一步，⌘Z 能回来）。
   改到的格子淡紫高亮（`SheetSession.aiTouched`），下一轮开始时清掉，不存进文件。
   **这一轮里用户改过工作簿就不许换回快照**（`AIRoundLedger`，2026-11-16）：快照里没有用户那几步。只看「最后一次是不是 AI」
   不够：用户改完、AI 再改一次，又成立了。AI 的 `undo round=true` 和横幅上的按钮都问它，拒绝时各说一句为什么。
5. **署名**：AI 建的 sheet 记客户端名（握手里的，可靠）和模型名（add_sheet 的 `model`，自报），页签紫色、小标写品牌；
   直接改到 AI 的 sheet 记「最后是谁改的」（只算直接改，跟着重算变了值的不算）。存在 `docProps/custom.xml` 的
   `SkySheet.AI.<sheetId>`，紧凑 JSON ≤ 255 个字符，保存核对也比它。
6. **另存副本和覆盖**：save_copy 默认只写新文件，目标已经有就拒绝；写临时文件、读回来核对、`moveItem` 挪过去（碰到同名会失败，不会盖掉）。
   `replace=true`（2026-11-25，作者报告 FUN-001）才覆盖已有文件，包括工作簿自己的文件（等于替用户按 ⌘S，不弹窗）。
   覆盖不另写一套：自己的文件走 `WorkbookDocument.writeBackNow`，别的文件新建一个 `WorkbookAutosave` 写，都是核对、第一次覆盖前备份、
   记进那个文件的历史（覆盖前的内容是「Opened Version」，能恢复），在文件协调里比原字节。别的程序改过文件、另一个窗口有没进文件的改动
   （编辑框里有字、写回失败）就回 `Conflict: …`，什么都不盖；另一个窗口干净就盖掉，再让它重新读。
   文档按操作保留版本，用户和 AI 的改动都自动写回，退回靠历史（「AI 改动按 ⌘S 才写回」的开关 2026-12-13 作者定去掉）。AI 权限仍由工作表角色决定（设计第十节）。
7. **结果给数字给全**：值按正确舍入的 Double 给（`DecimalMath.double` 按十进制文字解析；`NSDecimalNumber.doubleValue`
   会把 7354.91 变成 7354.910000000001）。表格块的合计行（有 SUM 公式的最后一行）不算数据，不进统计、不进 SQL 表。
8. **SQL 只读**：每次现建内存库、装表、`PRAGMA query_only`，只许一条语句、`sqlite3_stmt_readonly`，最多跑 3 秒、回 500 行。
   装完表再挂上 authorizer，只放行读表、函数、SELECT、WITH RECURSIVE 和只看表结构的几个 PRAGMA（`SQLQuery.schemaPragmas`，
   2026-11-16）：前两道挡不住 ATTACH，它能在磁盘上建文件。
9. **版本和打包时间从 get_status 给**，以 `app: {version, built}` 为准。`skysheet` 是改名前的键，内容一样，只为旧客户端保留，新字段不往里加。
   为什么要给：模型看不到 MCP 握手里的 serverInfo，用户问「什么版本、
   什么时候的」只能从这里答，不然它会去网上搜（2026-10-14 桌面版的聊天）。版本读 Info.plist 的 CFBundleShortVersionString
   （和小程序报的 serverInfo 同一个读法，`MCPBridge.appVersion`），打包时间读 build-app.sh 写的 `SkySheetBuildDate`（UTC）；
   `swift run` 的开发版是 dev、没有打包时间。
   **保存状态只有一个来源**（`SheetSession.saveState`，作者报告 BUG-002）：底栏的字和每个工作簿的 `save_state`、`unsaved_changes`、
   `save_error` 都从它来，不许另外判断。`saved` 文件里就是现在这样（打开后没改过也算），
   csv / tsv 里有好几张表时带 `save_note`：文件只有一张表的值，别的表在本机历史里，底栏也写明；`saving` 已交给后台、还没确认写进文件；
   `failed` 没写进去（包括恢复副本第一次存没成），`save_error` 是原因，和底栏同一句；`unsaved` 还没有自己的文件（从恢复副本打开的），要用户按 ⌘S 选位置。
10. **插删行列只在安全的表上**（`StructureLock`，设计 8.4 节）：表里或者文件别处有按位置指着格子、我们又读不懂的东西
   （图片、批注、条件格式、数据验证、图表……）就拒绝，话里说清楚是什么、让 AI 用 add_sheet copy_from 复制一份改副本
   （副本不带这些）。describe_sheet 对这样的 AI 的 sheet 给 `insert_delete`。改公式引用和界面上是同一份（`Workbook.shiftLines`），
   结果回改了几个公式、哪些变成了 #REF!。
   **原始 sheet 的公式原文一个字都不许跟着变**（设计 9.3 节第 7 条）：插删行列、edit_sheet 的改名和删除都包在
   `Workbook.editSparingOriginalFormulas` 里，会变就整个拒绝，话里列出原始 sheet 的格子。工具说明不许再写「整本的公式都跟着改」。
11. **整列整行的区域**（C:E、3:5）：读、导出只到有内容的格子为止（`Sheet.contentRange`；腾讯文档给一大片空格子刷样式），
   改格式到刷过样式的地方为止（和界面一样）；get_status、show 的选区写成 C:E、3:5。
12. **工具说明改了以后，还开着的客户端用的是旧说明**（要重启客户端才换）：挪走的参数在 App 里照旧收（2026-10-14 把
   format_cells 的 column_width、freeze 挪到了 edit_rows_columns，format_cells 仍然认这两个，只是说明里不写了）。
13. **AI 给的区域先按面积查、再展开**（设计 9.7 节）：合并用改格式的上限（5 万格，`Workbook.merge` 的 `limit`），export_sheet 和
   query 点名的区域用 `ExpansionLimit.cells`（1,000 万格，几块加起来算）。检查在真正一格一格走之前；超过回范围错误。
14. **一个参数不许让 App 崩溃**：参数的数字转换一律先看范围（`Int(exactly:)`、`abs < 1e9`），字符串参数收到的数字走
   `JSONValue.numberText`（`1e100` 回参数错误，2026-11-16 以前是直接崩溃）。

15. **文档**：`get_status` 的 `documents` 和 `workbooks` 各自记录当前文件。文档用 `describe_document` 查目录和表格，
   `read_document` 按章节或块范围读取，用 `next` 接着读。表格用 `table` 按格子取，`next_row` 从下一页接续。
   Word 的脚注、尾注、批注和修订通过 `include` 请求。Markdown 的已读块在这一轮用紫线标记，`show` 可以定位。
   Word 也能改（2026-12-24 起），规矩和 Markdown 一样：`expect` 对的是 `read_document` 给的写法或指纹，一处对不上整批不做；
   一次调用一步撤销，用户中间改过的不许整轮撤。给 AI 看的是 Markdown 写法（列表带编号），`replace_text` 的 `find` 认的是不带记号的原文。
   `show` 指到某一段时换到编辑那一页，系统预览里指不到。限制编辑、有数字签名的，`editable` 是 false，`edit_document` 说明原因。
   PPT 也用这套工具（2026-12-24 起），和 Word 一套规矩。每一页是一级标题 `s2`，`section="s2"` 读一页；`include` 多了 `notes`（备注）和
   `layout`（这几页上每个形状在哪，磅，左上角是原点）。改字、表格的操作和 Word 一样；`append` 和加在一页后面的 `insert_after` 是加新的几页，
   一级、二级标题各开一页。另有 `move_slide`、`duplicate_slide`、`hide_slide`、`set_notes`、`add_text_box`、`place`；
   `delete` 认页、形状、图片和表格的编号；删一整页的 `expect` 只认 `s2` 那一块的指纹，它管着这一页上所有的东西，标题对上了不算。
   一次调用里的几处改动，Word 和 PPT 都先按读到的样子换成元素编号，再排先后（先改字，再加，再换，最后删）；两处碰到一起整批不做。
   PDF 只读，用同一套工具，不加新的。每页是一个二级标题 `Page N`（N 是文件里的第几页，不是印在页脚的页码），`read_document` 按页读，
   `show` 翻到那一页。没有文字层的页（扫描件、只有图或空白）写进 `unreadable_types`，正文里那一页也有一个 `unsupported` 块，
   不许让 AI 当成空白页；`find_in_document` 搜不到这些页。写在页面上的字（FreeText）和填了值的表单字段跟着那一页的正文，
   便签和划线批注走 `include=["comments"]`，锚在那一页的标题上。用户加的标注导出之前只存在本机草稿里，工具读不到，也改不了 PDF。
   草稿没存成时，`get_status` 的 `unsaved_changes` 是 true，`save_error` 是界面上那一句原因。文字没读好时 `text_ready` 是 false：
   `text_error` 为空是还在读，有值是没读出来的原因，下次读取会再试。等文字的时候 PDF 被关掉，请求马上报错，不重新读，也不给已关掉的内容。
   `show` 遇到用户正在别的标签里打字时不切走（表格、Markdown、Word、PPT、PDF 都一样），这时 `shown` 是 null，`message` 说明原因，
   不许说已经显示（`AIWorkbookTools.bringForward`）。外部改动使文档重新载入后，工具会提示调用方重新读取块编号。
   `edit_document` 只在 Mac 上编辑已打开的 Markdown。每项操作带原文或 `read_document` 返回的指纹，
   批次全部验证通过才提交一步撤销，正文和改动标记分开。AI 的 `undo document=…` 不会撤掉用户后续编辑；
   整轮撤销还检查轮内是否有用户编辑。Markdown 统一走逐步自动保存和本机历史，外部冲突留给用户处理。

16. **工作区与项目（L2 / L3）**：`list_workspace` 只读返回已登记项目、最近与置顶文件及当前权限级别。`create_file` 在 L2 和 L3 均可用，
   限定只能在已登记项目文件夹内新建 `.xlsx`（首张表为 AI 表，方便立即写入）或 `.md`，绝不覆盖已有文件，拒绝路径穿越与符号链接逃逸。
   `manage_workspace` 需要用户在设置或 AI Connections 面板显式开启 L3：支持 `create_project`、`rename_project`、`unlink_project`（不动硬盘文件）
   与 `delete_file`（仅限已登记项目内部文件/子目录，绝不删项目根目录；删除前必须弹窗获用户同意并移入系统废纸篓，60 秒无响应或无头模式自动拒绝）。

17. **公式写入前预检**：`list_functions` 不需要打开工作簿，目录和求值器共用 Core 的函数分组。
    `check_formulas` 静态检查已有公式，默认查整本，也可指定 `sheet`。它不求值，不查除零、找不到匹配值等一般运行时错误。
    数组公式和模拟运算表按主格报告。原文字段不加等号，无法展开的共享跟随者、没有单格原文的模拟运算表保留空串，
    原因里给出主格或受限范围。结果按表序、行列排序。每页最多 100 项，MCP 工具结果编码后最多 32 KiB。
    文字字段过长时给 UTF-8 前缀并附同名的 `*_truncated: true`。用 `next_offset` 和原工作簿、表名接下一页。
    同一会话和工作簿版本复用最近三个查询范围的诊断结果，改动或关闭工作簿时清除，改动后从头查询。

## 四、连接 AI 客户端（设置 ⌘, 的「AI」一节）

两家各一行、一行一个按钮；读 `mcpServers.skyfolio.command`、改文件的规矩（备份、软链接、原子写、没有要改的不写）
两家共用 `AIClientConfig`，按原文改 JSON 共用 `JSONText`。配置里写的都是**这一份 App 包里**的小程序路径。

### Claude Code（`ClaudeCodeSetup`）

- 走它自己的命令行 `claude mcp add --scope user skyfolio -- <包里的小程序>`，**不直接改 `~/.claude.json`**（正在跑的
  Claude Code 会整份重写它）。同时往 `~/.claude/settings.json` 的 `permissions.allow` 加 `mcp__skyfolio`（第一次改前备份成
  `.skyfolio-backup`），只动这一条，文件格式不对就报错、一个字节不写。找不到命令行就「复制一段话」。
- **按原文改，不许整份解析再写回**（`JSONText`）：先让 JSONSerialization 验合法，再扫出每个值在原文里的位置，只在 allow
  列表末尾插进这一条（或删掉它和它的逗号）；新写的部分照文件自己的换行、缩进和冒号。没有要改的就不写。v0.3.0 用
  `JSONSerialization.data(.prettyPrinted, .sortedKeys)` 整份重写，作者的 settings.json 键全被重排（2026-10-09）。
  软链接写进它指向的文件（原子写会把链接换成普通文件）。都钉在 `Sources/SkySheetChecks/ClaudeCodeConfigChecks.swift`。

### Claude 桌面版的普通聊天（`ClaudeDesktopSetup`）

- 改 `~/Library/Application Support/Claude/claude_desktop_config.json` 的 `mcpServers.skyfolio`
  （`{"command": <小程序>, "args": []}`，桌面版认的就是 command / args / env）。它的 Code 页跑的是 Claude Code，走上面那一行。
- 同样按原文只动这一项：没有就加在 mcpServers 末尾（没有 mcpServers 就补在根对象末尾），连着另一份只换 command 那个字符串
  （用户加的 env 留着），断开只删这一项（mcpServers 空了留着 `{}`）。格式不对一个字节不写。
- **备份连权限一起复制**（`copyItem`）：这个文件是 0600、里面有账号的东西，写一份新文件会变成 0644。
- **它开着时改的会被它盖掉**：桌面版启动时读一次整个文件，之后每次存偏好都把内存里那份整份写回、不重读（一天十几次，
  开 Code 会话就会写）；退出时不写；mcpServers 只在启动时读（2026-10-09，Claude 2.31226.0，读代码和
  `~/Library/Logs/Claude/main.log` 的「Config file written」确认）。所以：
  - 点的时候它没开：直接改，状态「Connected」。
  - 它开着：先改，记下要的结果（`pending`），状态「Restart Claude to finish」；听 `NSWorkspace.didTerminateApplication`，
    bundle id 是 `com.anthropic.claudefordesktop` 就照 `pending` 再写一遍（已经是这样就不写）。要 SkySheet 那时还开着，
    提示里说了；没赶上的话设置里显示没连上，再点一次。
  - 不替用户退出 Claude：会打断它正在跑的 Code 会话（我们自己就常在里面）。
- 「总是允许」存在桌面版自己那里，写不了：连上后的提示告诉用户在对话里点、或在它的 Connectors 设置里一次设好。
- 钉在 `Sources/SkySheetChecks/ClaudeDesktopConfigChecks.swift`（照桌面版自己写的样子逐字节比、备份权限）。

### WorkBuddy（中国版，`WorkBuddySetup` + `WorkBuddyConfig`）

- 在首页 **AI Connections & MCP** 弹窗里提供一键 `Connect` / `Disconnect`：改 `~/.workbuddy/mcp.json` 的 `mcpServers.skyfolio`
  （复用 `AIClientConfig` + `JSONText`，按末项语义读写，保留 `skycut` 等已有条目；若该条目先前被标为 `"disabled": true`
  一并移除恢复启用；遇到同名远程 MCP 条目或现有配置不可读时停止写入并报错，绝不静默覆盖）。
- **两道 WorkBuddy 机制**：
  1. WorkBuddy 5.11.x（`com.tencent.workbuddy.mac` / `com.tencent.workbuddy.cn`，按路径回退时也核验 `CFBundleIdentifier`）的
     `UserMcpProvider` 不监听 `mcp.json` 外部改动，只在启动时读一次；点 `Connect` 或 `Disconnect` 时若它正在运行，
     把对应进程快照持久记入 UserDefaults（重开 SkyFolio 不丢待重启态），状态切到 `Restart Needed` 并提供由用户显式点击的
     `Restart WorkBuddy` 按钮（走 `NSRunningApplication.terminate()` 优雅退出，等足 SandboxCenter 宽限期，绝不强杀，退出后自动重新拉起）。
  2. WorkBuddy 的 `McpTrustStore` 把首次信任存在 `~/.workbuddy/mcp-approvals.json`（键为 `<sha256(trustMaterial)>::skyfolio`，
     `SkySheetMCPKit` 保持只依赖 Foundation 拼出原文，由 App 侧注入 `CryptoKit.SHA256`），未信任条目不会注入带 `--strict-mcp-config`
     的会话 CLI。`mcp-approvals.json` 是 WorkBuddy 的安全边界，SkyFolio **只读不写**，只用来区分「待信任（`Trust Needed` +
     `Open WorkBuddy` 按钮与引导文案）」和「已连接（`Connected`）」，应用级监听切回前台自动刷新首页和弹窗。
- **握手客户端名兜底**：WorkBuddy CLI 的 `OverriddenUnderlyingMCPServerStdio` 握手时把 server 名 `"skyfolio"` 当成 `clientInfo.name` 发送。
  `AIToolRouter` / `AIClientDirectory.resolvedClientName` 在本机 WorkBuddy 已连接并信任时把它归属为 `WorkBuddy`，否则连接列表忽略它、
  写表会话明确设为中性 `"AI"`（不继承上一位客户端及其模型），避免首页冒出 `Other AI: skyfolio` 或把页签署错。
- 钉在 `Sources/SkySheetChecks/WorkBuddyConfigChecks.swift` 和 `Sources/SkySheetChecks/UI/WorkspaceChecks.swift`。

## 五、守卫和怎么测

- `MCPChecks`：真起小程序、旁边起假 App，两代协议各喂一遍（握手、清单、转发、客户端名、整数 id、版本错误、App 没开）；
  文字长度和只用英文。`ClaudeCodeConfigChecks`、`ClaudeDesktopConfigChecks`：两家配置文件的增删。`AICoreChecks`：表格块、
  SQL、算公式不写、sheet 操作、样式、署名。`AISafetyChecks`：上面第三节 4、8、10、13、14 条的守卫（App 里的工具够不着，
  核对的是它们走的那几个入口）；App 那层的接线（AISession 的整轮撤销、字符串参数）在 UI 自检的 ai 套件（`UI/AISessionChecks`）。`XLSXWriteChecks` 的 aiProperties 组：custom.xml 读写。
- Claude 桌面版没法在自检里重启：发版前在真机上按清单连一遍（桌面版开着、没开各一次）。别在桌面版的 Code 页里让 AI
  替你退出 Claude：那个会话会一起被关掉。
- 开发时调 App 这一头、又不想动装着开着的那一份：App 和小程序都认 `SKYSHEET_MCP_SOCKET`，让编出来的 App 在别的 socket 上听
  （路径不能超过 103 个字节，放 /tmp），小程序加 `SKYSHEET_MCP_NO_LAUNCH=1` 连它。光秃秃的 debug 可执行文件没有 Info.plist、
  打不开 xlsx：拷进一个临时的 .app 外壳（`packaging/Info.plist`，bundle id 换一个，偏好设置不混）再跑。恢复副本、备份的
  目录不跟 bundle id 走（`SafetyFolders`），测完杀掉它以后，把它写进 `Recovery/` 的那几份（json 里的 originalPath 指着测试文件）
  删掉，不然装着的那一份下次启动会问要不要恢复（2026-10-14）。
- 端到端（发版前）：打包好的 App，用 JSON-RPC 直接跟包里的小程序说话（和 Claude Code 一样），再用
  `claude -p … --mcp-config <临时配置> --strict-mcp-config --allowedTools mcp__skyfolio` 真问一遍（不动用户自己的
  Claude Code 配置），看它的 MCP 日志（`~/Library/Caches/claude-cli-nodejs/<目录>/mcp-logs-skyfolio/`）里没有 truncated。
  清单在 `docs/testing/m4-mcp.md`。
