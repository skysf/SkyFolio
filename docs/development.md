# 开发：编译、自检和 CI

从 AGENTS.md 分出来的操作细节，AGENTS.md 的「文档目录」指到这里。硬规矩以 AGENTS.md 为准。

## 本机和 CI 怎么分工（作者 2026-11-26 定）

- **默认在本机编译，只跑和这次改动相关的小测试；重的测试放 CI。**
  - 本机：`swift build --arch arm64`；改到哪块就跑哪块的自检，比如改了 AI 跑 `nice -n 10 scripts/check-ui.sh ai`；改了表格画法截一张图看（下面「看显示效果」）。
  - CI：完整的 `scripts/check-all.sh`、全部 UI 自检套件、iPhone 和 iPad 模拟器，本机不用重复。什么时候跑哪些见下面「CI 怎么跑」。
  - 测速、标准截图集也重，改了画法才跑。在本机跑要挑机器空的时候，数字只和同一台机器上的比。
- 这台电脑是 16 GB 的 M1，作者同时还在跑别的项目：本机编译、测试都加 `nice -n 10`，不跟作者手上的活抢；内存明显吃紧时先停下，改放 CI。
- **本机有空时，重的也可以在本机跑，代替排 CI 的队**（作者 2026-12-24 定）。先看 `sysctl -n kern.memorystatus_vm_pressure_level`（1 是正常）
  和 `uptime`：2026-12-24 晚上负载到过 580，模拟器测试一项都没跑起来，这种时候还是放 CI。有两样本机代替不了：
  - 合并要 GitHub 上的 `check-all` 通过，这条规则没给任何人留绕过的口子；
  - 只有旧系统、旧编译器才有的问题：PPT 那个 PR 连着三轮没过，都是这一类，本机全是好的。
- 测试只在后台跑：不弹窗、不抢焦点、不模拟键鼠。`.prohibited` 只是不进 Dock、不抢焦点，挡不住窗口：产品代码里凡是把窗口摆出来的地方
  先问 `WorkspaceWindowController.usesUnifiedWindow`；界面自检另有一道总闸（`UI/ScreenGate.swift`），谁想上屏都放不上去，并记一条失败。

## CI 怎么跑（作者 2026-12-24 定）

- **机器优先给 SkyCut**：GitHub 同一时间最多给一个账号 5 台 macOS，所有项目共用，SkyCut 一轮就能用满。SkyCut 在用时 SkyFolio 只占
  1 台，它没在用时最多 3 台。排队就等，不去动别的项目的 CI。
- **推代码用 `scripts/ci.py push`，不直接 `git push`**，放后台跑。它看一眼 SkyCut 用没用机器，把台数写进仓库变量 `MACOS_SLOTS`
  （五分钟内有效，没写就按 1 台），推上去，等到跑完，列出没过的那几行；移动端没过就把截图和日志下载到临时目录。
- 台数在开跑时定。已经开跑的不打断，除非 SkyCut 在排队等机器，而我们开跑不到 10 分钟、占着不止 1 台：`ci.py` 会取消这一轮，改成 1 台重跑。
- **什么时候跑什么**：

  | 情况 | 跑什么 |
  |---|---|
  | 草稿 PR | 每次推送只跑 Mac 自检，几分钟 |
  | 正式 PR，或者草稿转正式 | 全套：Mac 自检、iPhone（iOS 18.6）、iPad（iPadOS 26.5） |
  | 合进 main | PR 分支包含合并前的 main、合并后一个字没多，就是已经测过，不再跑；否则跑全套 |
  | 只影响 Mac | 不跑模拟器 |
  | 只改文档 | 不占 macOS 机器 |

  后两行由 `scripts/ci-scope.sh` 按改到的路径判断（2026-12-13 定），拿不准就全跑。新加 Mac 专用的目标时，把它补进脚本的白名单。
- **写功能先开草稿 PR**，要看移动端就点名跑一份，不用等全套：`scripts/ci.py run iphone`，还有 `ipad`、`mobile`（两台都跑）、
  `iphone-pdf` 和 `ipad-pdf`（只跑 PDF 那组用例，不用等别的）、
  `ui`（只跑 macOS 15 上的界面自检；本机是 26，只有 15 上才有的问题靠它）。改完用 `scripts/ci.py ready` 转正式，跑全套。
- 合并要求的 `check-all` 只有全套跑过才会有。草稿和点名跑的那几轮叫 `partial checks`，不能顶替。
- 合并前让 PR 分支跟上 main，合并后就不用再跑一遍。
- 等太久没分到机器被 GitHub 取消的，`ci.py` 会自动重跑、接着排队。想用本机的结果代替 CI 合并，每次都要先问作者、单独同意
  （2026-12-17 只为 PR #43 破例过一次，硬规矩第 7 条没改）。

## 编译和自检

- 编译：`swift build --arch arm64`。这台 M1 的终端跑在 Rosetta 下，不带 `--arch arm64` 会编成 x86_64。
- 自检：`scripts/check-all.sh`（本机和 CI 跑同一个，耗时随合成表负载与机器变化）。本机没有 XCTest 和 Swift Testing，自检是 `SkySheetChecks`
  可执行程序：新功能就在 `Sources/SkySheetChecks/` 里加一个 `*Checks.swift`，再在 `main.swift` 里调用。
  CI 把它拆成两份：`scripts/check-all.sh core`（编译、SkySheetChecks、SampleData 守卫，macOS 26）和 `scripts/check-all.sh ui`（UI 自检，macOS 15）。
  不带参数就是全部 Mac 自检，重，默认交给 CI。
  移动端失败的用例会在同一台模拟器上自动再跑一次，重跑才过的在 PR 上标黄色警告。模拟器的「文件」服务自己交不出所选文件时
  （系统日志里 FP -1005），选文件那条只记警告、不判失败；怎么认定写在 `scripts/check-ios.sh`。
  后台 UI 自检用 `nice -n 10 scripts/check-ui.sh [editing|copy-limit|theme|format|appearance|locale|drawing|ai|reader|word|pdf|workspace]`，不给套件就全跑。
  在 `Sources/SkySheetChecks/UI/` 加断言，再到唯一套件入口 `UI/main.swift` 注册；SPM 换入口编译同一份 App 源文件，
  不启动文档恢复或 MCP、不接系统剪贴板。
- 公式支持情况查询：编译后运行 `nice -n 10 .build/debug/SkySheetChecks --formula-support`，覆盖函数目录、兼容性诊断、共享公式和 MCP 协议；App 的分派、查询和跳转随 `nice -n 10 scripts/check-ui.sh ai` 检查。
- 和 Excel 对照：`Fixtures/IronCalc/` 里由 Excel 存的工作簿随 `--formula-checks` 逐格比。查函数时，把 IronCalc 仓库的
  `xlsx/tests/calc_tests` 下载到临时目录，跑 `nice -n 10 .build/debug/SkySheetChecks --compare-excel <目录>`，它列出每一条和 Excel
  不一样的（分几个子目录同时跑，一分钟内完）。剩下的差异是哪几类，见 `docs/plans/2026-12-24-excel-formulas.md`「对照」。
- Markdown 编辑：编译后运行 `nice -n 10 .build/debug/SkySheetChecks --markdown-writing`，核对字节往返、保存、恢复和 MCP 清单。Mac 编辑器和 MCP 分派用 `nice -n 10 scripts/check-ui.sh reader`。
- Word 编辑：编译后运行 `nice -n 10 .build/debug/SkySheetChecks --word-editing`，覆盖无损往返、每种编辑、几千次随机乱改（改完存盘、
  读回来核对）和 8,000 段长文档的速度。网页编辑器和 AI 改 Word 用 `nice -n 10 scripts/check-ui.sh word`：字由系统的文字输入接口打进
  从不上屏的窗口，和用户打字走同一条路，也有拼音输入。改了 `SkyOfficeEditor/EditorScript.swift` 必须跑它。
- PPT：编译后运行 `nice -n 10 .build/debug/SkySheetChecks --slide-editing`，覆盖打字、列表、表格、形状、加删页、备注、随机乱改和 200 页的速度；
  编辑页和 AI 改 PPT 用 `nice -n 10 scripts/check-ui.sh slides`。要拿外面的工具查存出来的文件，见 `docs/plans/2026-12-24-pptx.md`「怎么验的」。
- 界面自检卡住时：5 分钟没有一项做完，它会打印卡在哪一组、各线程停在哪，然后失败退出（`Harness.swift` 的 `startWatchdog`）。
  2026-12-24 有一轮 CI 就卡了 45 分钟才超时，本机连跑 6 遍没重现，原因还没找到；再出现时看这份输出。
- 文档预览：编译后运行 `nice -n 10 .build/debug/SkySheetChecks --readers`，覆盖 Markdown、Word、
  MCP、共用 OPC/XML 影响的工作簿读写。Mac 离屏预览和实际 MCP 分派用 `nice -n 10 scripts/check-ui.sh reader`。
- PDF：编译后运行 `nice -n 10 .build/debug/SkySheetChecks --pdf`，覆盖导出（旋转、裁剪框、图片方向、链接、表单、目录、只导出部分页、数字签名）、
  文字排版、草稿、给 AI 的文字；`--readers` 也带上它。样例 `HarborGuide.pdf` 由代码生成，怎么重新生成见 `Fixtures/Documents/SOURCE.md`。
- PDF 编辑器：`nice -n 10 scripts/check-ui.sh pdf`，含点选、拖动、打字，以及屏幕和导出的像素对照。鼠标事件直接交给从不上屏的
  窗口里的视图，不碰系统鼠标。加 `SKYSHEET_PDF_PICTURES=文件夹`，会把宽、中、窄三种窗口的几种样子存成 PNG 给人看。
- 移动端：iPhone 和 iPad 共用 `Mobile/SkyFolio.xcodeproj` 里的应用目标，CI 用 `scripts/check-ios.sh` 构建并跑模拟器。
  CI 的机器还没有 iOS 27（2026-12-19），送审包却是用 iOS 27 的 SDK 编的：传商店构建之前，在本机用 iOS 27 的模拟器跑一遍这个脚本。
  三端图标取同一张母图（作者选的朱红文档袋），配色在 `SkyFolioTheme`。

## 看效果、测速、看存出来的文件

- 看显示效果：`.build/debug/SkySheet --snapshot-input 文件 --snapshot-output 图.png [--select K60] [--zoom 1.5] [--appearance aqua|dark]`，
  把整个窗口画成 PNG（设计 8.2 节）。改了表格的画法就截一张看。截图、测速只写新文件，输出路径已经有东西就拒绝。
- 拍整个工作区窗口（给 App Store、官网做截图）：
  `.build/debug/SkySheet --snapshot-workspace 项目文件夹 --snapshot-output 图.png [参数]`。
  把文件夹登记成项目，拍出左边项目栏、上面多标签、表格、Markdown、Word 和分屏；和上面一样不上屏幕、不抢焦点、只写新文件。
  - `--open "a.xlsx,b.md,c.docx,d.pdf"`：按顺序打开成标签，写文件夹里的名字或绝对路径。不给就停在主页（列出项目里的文件）。
  - `--active b.md`：前台标签，默认最后打开的那个；写 `Home` 是主页。
  - `--split "a.xlsx|b.md"`：两个文件分屏，左边是前台标签，没在 `--open` 里的自动打开。
    `--split-position 0.5` 把分隔条放到这个比例（0 到 1），相当于拖了分隔条；不给就是 App 自己排的样子（新建分屏两边各一半，PR #51）。
  - `--markdown-mode preview|source|split`：Markdown 标签显示预览、原文或并排，默认预览。
  - `--sheet Summary`、`--select C6`、`--zoom 1.25`：作用于每个表格标签，有这张表才切过去。
  - `--size 1440x900`（默认）、`--appearance aqua|dark`；输出是屏幕倍数的像素（Retina 上 2880×1800）。
  - `--project-name 名字`：项目栏里的项目名，默认是文件夹名。`--ai-clients claudeCode,codex`：AI 连接卡片里显示为已连上的客户端
    （认 `claude-code` 这种写法），不给就显示没连接。`--app-icon 图.png`：调试版不在 App 包里，项目栏左上角是通用图标，
    可以指定，比如 `packaging/Assets.xcassets/AppIcon.appiconset/SkyFolio.png`。
  - 不碰作者正在用的 SkyFolio：项目清单和最近打开记在临时目录；版本历史、备份、恢复副本的根目录换到临时目录
    （`SafetyFolders.applicationSupportOverride`）；文档不经 NSDocumentController 打开（不进系统「最近打开」、不挂自动保存）；
    不建真工作区窗口（它读写窗口位置的 UserDefaults，拍完核对没建过）；AI 卡片不读别的 App 的配置；不启动 MCP 桥。
    2026-12-17 用 `CFFIXED_USER_HOME` 指到空目录跑过，主目录下一个文件都没写。
  - 网页画在别的进程里，`cacheDisplay` 拍到的是空白：Markdown 预览等网页加载、排完版，用 `WKWebView.takeSnapshot`
    拿到它自己画的图，盖到整窗位图的同一位置。Word 的 Preview 那一页是 Quick Look（QLPreviewView），同样拍不到
    （要拍编辑那一页加 `--word-mode edit`）：截图时用 `qlmanage -p -o` 让 Quick Look 把文件转成它自己显示用的 HTML，放进同样大小的网页里再拍，
    所以页边、居中和真窗口可能略有出入。不含标题栏（离屏窗口不是前台窗口，红绿灯只会画成灰色），要窗框的话设计时自己加。
  - 后台自检 `nice -n 10 scripts/check-ui.sh workspace` 会离屏拍一张分屏，核对预览里真有字、输入文件不变、状态都在临时目录。
- 商店截图（作者 2026-12-17 定的风格：SkyFolio 配色的背景、深蓝大标题、一行说明、带阴影的窗口，窗口里是 App 真实的画面）：
  `scripts/store-screenshots/mac.sh 全新输出目录 [SkySheet 可执行文件]` 一次出 Mac App Store 的 6 张 2880×1800。
  它先用 `make-demo.py`、`make-docx.py` 生成虚构的咖啡店项目（销售表、九月总结、开店计划书、菜单价目；只用 Python 标准库，
  不用作者的数据，也不是 `Fixtures/`），再用 `--snapshot-workspace --size 1200x600` 拍，最后 `render.sh` 套 `template.html`、
  用无界面的 Google Chrome 排版出图（不弹窗口）。标题和说明写在 `mac.sh` 里，只写已经发布的功能。生成的图和示例文件不进仓库；
  传到 App Store Connect 用本机的 API 脚本（见本机全局规则）。iPhone、iPad 下一版换成同一种设计时，在这里加脚本。
  同一套示例也给审核员当样例文件：`review-samples.sh 输出目录 版本号` 打成 zip（`make-demo.py --plain` 去掉 AI 标记），用法见 `docs/release.md`。
- 测速（设计 8.2 节「性能」）：`swift build -c release --arch arm64 --product SkySheet` 以后
  `.build/release/SkySheet --benchmark synthetic:data|synthetic:formulas|synthetic:styles|文件.xlsx
  [--benchmark-only …]`，逐帧报主线程 CPU 时间；`--benchmark-only verify` 逐像素核对局部重画，改了画法就跑。
  截图、测速都不弹窗口。`scroll` 默认保持历史行为；长时间循环采样另加 `--benchmark-cycle-scroll`，不能混着比历史数字。
- 标准截图集：`nice -n 10 scripts/capture-ui.sh APP 全新输出目录 [--appearance aqua|dark]`。输入会在输出目录的 `inputs/`
  自动合成，不需手工准备文件；包含纯数据、公式、样式、跨窗格合并、居中溢出和画布边界。只写临时目录，不提交截图或生成的表。
  前后各跑一次后，`nice -n 10 swift scripts/compare-ui.swift 前图目录 后图目录 全新差异目录` 逐像素比较，
  输出像素计数 JSON 和有变化的三栏图（前／后／红色差异）。导航后缩回的截图可用
  `SKYSHEET_UI_NAV_SNAPSHOT=已有临时目录 nice -n 10 scripts/check-ui.sh drawing` 生成。
- 看存出来的文件：`SKYSHEET_CHECK_OUTPUT=文件夹 swift run --arch arm64 --skip-build SkySheetChecks` 把保存自检写出的
  xlsx 留在那个文件夹，可以拿 `qlmanage -t` 或别的软件打开看。

## 试 MCP

- 试 MCP：打包后用 JSON-RPC 直接跟 `dist/SkyFolio.app/Contents/Helpers/skyfolio-mcp` 说话；要和真的 Claude Code 试，用
  `claude -p "…" --mcp-config <临时 json> --strict-mcp-config --allowedTools mcp__skyfolio`，不动用户自己的配置
  （`docs/architecture/mcp.md` 第五节）。

真机检查清单在 `docs/testing/`，每个里程碑一份。

## 写代码

- 按职责拆文件，一个文件大约 500 行就考虑拆；多用泛型和共用内核（如设计 5.2 节的函数族、`SparseGrid<Value>`），
  不复制第二份。
- 界面文字只用英文，一律写成 `String(localized:)`（设计第 22 条：先做英文版，中文以后补翻译；本机没有 xcstringstool，
  String Catalog 等加中文时再生成）。
- 注释和文档用中文，写「为什么」；和作者沟通用中文。
- 参考实现：SrtFlow（本机 `../srt_vtt/app_files`，或 `github.com/skysf/SrtFlow`）。签名、MCP 三段结构、自检程序的
  写法从那里搬，按设计删减。

## 多个 AI 怎么分工

AGENTS.md「工作方式」的细节。作者说「你是 Master」时照这里做；没说时，会话照常自己动手。

- **Master**：写任务单，派活，盯进度，读报告、PR 和 CI 状态，做决定，向作者汇报，自己不写代码。
  建临时 worktree、查 PR 和 CI 状态这类控制性的小命令可以自己跑。为了写好任务单可以读代码。
- **写代码、返工**：派 Claude 子会话（Agent 工具，model 设 opus，effort 设 xhigh，worktree 隔离）。最难、最敏感的修复可以用 max。
  写代码的会话开 PR，不合并；审查过了、CI 绿了，由 Master 合并。
- **审查**：派 Codex，每次开一个新会话，用它配置里的默认模型（现在是 gpt-6.2-sol），强度 xhigh。
  在检出 PR 最新提交的临时 worktree 里审，用 workspace-write 沙盒，能编译、跑探针；不许提交、推送或评论。放后台跑：
  ```
  nice -n 10 codex exec -c 'model_reasoning_effort="xhigh"' -s workspace-write \
    --add-dir ~/Library/Caches/org.swift.swiftpm --add-dir ~/Library/org.swift.swiftpm \
    -C <检出目录> --color never -o <结果文件> - < 任务单.md
  ```
  - 只读代码、不用编译的审查用 `-s read-only`。只读沙盒里的结论是读代码推出来的，修的会话要先复现再改。
  - `codex review --base main` 不能同时带自定义说明，要带说明就用上面的 `codex exec`。
  - 日志里反复出现的 `failed to refresh available models` 不影响结果。
- **任务单怎么写**（2026-11-16 PR #12 被审查拦了三轮以后定的）：
  - 只写目标、例子和底线，不替写代码的人定具体判断规则。拿不准的语义先查文档，或者问作者。
    那三轮拦下的 10 条里，4 条出在任务单里凭推测定的规则上。
  - 修复范围尽量窄：只修发现的那个问题，不借机重新设计整块逻辑。
  - 底线：main 能处理对的输入，一个都不许变差。准备一组固定的回归用例守这条线。
  - 公式和数值以 Excel 真实算出的结果为准（比如 IronCalc 里由 Excel 保存的测试文件），不只靠推导。
- **收尾**：一个 PR 最多审一次、修一轮（作者 2026-12-24 定，原来是两轮），小改动可以不审。修完自己跑自检，不再送审。
  这一轮修不好的，就把那一项退回 main 的行为，记进设计的已知不足。
  先想好退回 main 会不会更糟；事先定好兜底的保守做法，才收得了尾。
