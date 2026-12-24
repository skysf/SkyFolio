# 发布：打包、签名、公证和 Apple 账号

从 AGENTS.md 分出来的操作细节，AGENTS.md 的「文档目录」指到这里。签名的硬规矩见 AGENTS.md 第 5 条：
只经 `scripts/signing/` 的脚本签名、公证，只在本机做，私钥和凭据不进 CI、不进仓库，证书永远不重建。

## 打包

- 打包：`VERSION=x.y.z scripts/build-app.sh`，产物在 `dist/`：用 Developer ID 签名，App 和 DMG 都公证、钉上票据（要联网，
  各要几分钟；`NOTARIZE=0` 跳过，只给自己试的包用）。
  本机不编的做法（`.github/workflows/build-app.yml`，只能手动触发）：
  1. 在要打包的分支运行 `gh workflow run build-app.yml --ref <分支> -f version=x.y.z`；
  2. 跑完 `gh run download <run id> -n SkyFolio-x.y.z-arm64-adhoc -D 新目录` 拿到 zip，`ditto -x -k <zip> 新目录` 解开；
  3. 本机 `scripts/signing/sign-app.sh <解出的 SkyFolio.app>` 签名，再 `scripts/signing/notarize.sh <同一个 App>` 公证、钉票据。
     CI 的包用 ad-hoc 签名，证书、私钥和公证凭据都只在本机；
  4. 核对 `codesign -dvv <App>` 的 Authority 是本机全局规则里那张 Developer ID 证书（`sign-app.sh` 按钉着的 SHA-1 选证书，
     签完只核对「Apple 签发 + Team ID」，证书名字要人看），
     `spctl --assess --type execute -vv <App>` 是 accepted、source=Notarized Developer ID（`notarize.sh` 最后会打出来）。
  CI 不传 DMG（里面是 ad-hoc 签的包，不能给人）；发版的 DMG 照旧本机 `build-app.sh` 出，签名和公证都在本机做（设计第十一节）。
- **装包时 SkyFolio 开着**：作者同意替他退出，但要正常退出（`osascript -e 'tell application id "ai.skylu.skyfolio" to quit'`），
  让 App 有机会问「要不要保存」。之后用 `pgrep -x SkyFolio` 确认进程没了再装，最多等 60 秒；还没退出，多半是在等作者回答保存提示，
  这时停下来告诉作者，不要 `kill`。

## 发布渠道和用哪把证书（作者 2026-11-26 定）

- **Mac 版，商店外**（DMG，先做这个，好发给别人）：Developer ID 签名并公证。本机自用的包也用它，免得换来换去，
  系统给过的文件夹权限又要重给。
- **App Store**：iPhone、iPad 上 App Store；Mac 等沙盒改造后再上。上商店用 Apple Distribution 证书和 App Store 描述文件，
  传到 App Store Connect 审核。Developer ID 不能用来上商店，商店的包也不用公证。
- 不再用自签名的「Skylu Signing」发版；新方案第 13 条「先不公证」作废。

Mac 为什么先走商店外：Mac App Store 要求 App Sandbox。AI 按路径打开文件、MCP 的 socket、连接 Claude Code 时改它的配置，
在沙盒里都得重做（记在 `TODO.md`「App Store 和真机」）。

## 商店外的 Mac 版（2026-11-26 做好，PR #26）

- `sign-app.sh` 用仓库钉着的 Developer ID 证书（`packaging/signing-identity.sha1`）签，开强化运行时、带时间戳，
  签完核对认的是「Apple 签发 + Team ID」。钥匙串里没有这把证书（比如别人从源码编）就退回 ad-hoc 并警告。
- `notarize.sh` 用钥匙串里的 notarytool profile 提交公证（默认那份写在 `common.sh` 的 `NOTARY_PROFILE`，就是本机全局规则里的默认凭据），
  通过后 `stapler` 钉票据、`spctl` 评估。App 交 zip，DMG 直接交。它对 DMG 做的就是 `notarytool submit --wait`、
  `stapler staple`、`stapler validate` 三步，脚本用不了时照本机全局规则里的命令手动跑。
  状态不是 Accepted 就停下看原因（`notarytool log`，脚本会自动打出来）。
  默认那份失效时换备用的：`SKYFOLIO_NOTARY_PROFILE=<备用 profile> scripts/signing/notarize.sh …`。
- 打包工具自带的公证如果要填密码或 .p8，就关掉它，用 `notarize.sh`。一次二三十秒到几分钟。
- 2026-11-26 实测：0.3.11 的 App 和 DMG 都公证通过，`spctl` 都是 accepted、source=Notarized Developer ID。
  开了强化运行时的 App 通过 MCP 拉起、回 `get_status` 都正常，没有加任何 entitlements。
- 从「Skylu Signing」换过来的第一版，系统给过的文件夹权限（「文稿」「下载」等）要再给一次：权限按签名记，签名换了。
  以后同一个 Team 换版本、续证书都不用再给。
- 证书 2027-12-25 到期。续了新证书，改 `packaging/signing-identity.sha1`。
- **发给别人下载**：DMG 传到官网的下载站，公开地址是 `https://downloads.skylu.ai/skyfolio/SkyFolio-<版本>-arm64.dmg`，
  再把 `/download/skyfolio` 这个跳转改指向新文件。上传、核对和改跳转的步骤见本机全局规则「官网下载文件的发布」。
  2026-12-17 这样发了 0.8.4（上一版公开的是 0.3.11），同一天又发了 0.8.5：第一版深色外观下格子也变深，和官网的深色截图一致
  （PR #47；`build-app.sh` 一次做完签名、App 和 DMG 的公证，传完下载回来 SHA-256 一致）。
  2026-12-24 发了 0.10.0：第一版能标注 PDF（PR #58）；当天晚上又发了 0.11.0：第一版能编辑 Word 和 PPT，更多 Excel 公式能算，
  App 和 DMG 里带上了第三方许可声明（PR #62 到 #65，官网文字是个人网站 PR #47）。0.9.0 这个号给了 iPhone、iPad 第一次送审的包，Mac 没发过。

## iPhone、iPad 上 App Store（2026-12-17 起）

作者 2026-12-17 定：
- **先免费**：不用签付费协议，也不用填税务和银行信息。
- **Mac 继续走商店外的 DMG**，以后也上 Mac App Store（等沙盒改造，见 `TODO.md`）。
- **商店名 `SkyFolio - Document Workspace`**，不带「AI」：手机、平板上没有连接 AI 的功能，名字带 AI，审核员会问 AI 在哪。
  - 名字往宽里起，因为以后还要开 PDF、Keynote、CAD 这类文件。现在能开哪些格式写在副标题里，副标题每次发新版都能改。
  - 名字、副标题、简介、关键词都只写已经做到的功能，写了还没做的会被拒。
  - 同一个 App 记录下，名字和副标题是 iPhone、iPad、Mac 共用的；简介、关键词每个平台各写一份，Mac 那份照样可以讲 AI。
- **商店页先只做英文**。
- **版权行**写 `2026 <开发者名>`（个人开发者，商店上显示的就是这个名字）；**审核联系人**和作者别的 App 用同一份。都见本机全局规则。
- 分类：效率（主）、商务（副）。声明不含第三方内容。除中国大陆和欧盟 27 国外，所有地区都卖。
- 支持邮箱 support@skystudioai.com，写在支持页面和隐私政策上。
- **审核通过后自动上架**（作者 2026-12-17 定）。官网 iPhone、iPad 那节的 "Coming soon" 晚几天换成 App Store 按钮也没关系。
- **欧盟**：作者 2026-12-17 定，**SkyFolio 先不上欧盟**，以后有空再处理。上欧盟要先在账号上办交易商身份，
  怎么办见本机全局规则「欧盟：交易商身份」；办好以后把欧盟加进销售地区。

2026-12-17 已经用 API 写进 App Store Connect：名字、分类、不含第三方内容、iOS 版本号（1.0 改成 0.9.0）、版权行、审核联系人。
- **隐私政策和支持页面**放在个人网站 skylu.ai 的 `/projects/skyfolio/` 下，
  和 `sky-studio`、`photo-to-3d` 一样，不另开子域名：同一个静态站、同一套部署和安全头，不用再配 DNS 和 Pages 项目。

### 版本号

- iPhone、iPad 和 Mac 用同一串版本号，从本机已装的 Mac 版往上加（2026-12-17 是 0.8.3）。版本号只能往上走，
  所以原计划「M5 验收后发 v0.4.0」已经用不上了。
- 跟里程碑走：第一次在 App Store 上架就是 M10 公开发布，用 **0.9.0**。上架前传 TestFlight 的测试包用下一个要发的号；
  送审的那个包必须是 0.9.0。App Store Connect 里原来建的 iOS 版本是 1.0，2026-12-17 已经改成 0.9.0（作者同意）。
  Mac 那个版本记录还是 1.0，等 Mac 上商店时再改。
- 构建号是提交数，`upload-ios.sh` 自己算：同一个版本号下每次上传都得比上次大，main 的提交数只增不减。

### 归档、签名、上传

```
VERSION=0.9.0 scripts/signing/upload-ios.sh            # 归档并上传，处理完在 TestFlight 里出现
VERSION=0.9.0 UPLOAD=0 scripts/signing/upload-ios.sh   # 只导出 .ipa 到 dist/ios/export/，自己核对
```

- 从 main、在干净的工作区上传：一个构建号只对应一个提交。
- 签名用 Xcode 自动签名，靠 Xcode 里登录的 Apple 账号。本机钥匙串里没有 Apple Distribution 的私钥：
  2026-12-17 用 API 查只看到 Developer ID 和开发证书，可 SkyPair 12-11、12 两次都照样传上去了，
  说明导出时用的是苹果那边替团队管理的分发证书（云端管理）。所以不新建、不导入任何证书。
- 第一次跑时，Xcode 会在开发者账号里替 App ID 打开 iCloud，并生成描述文件。2026-12-17 第一次上传（0.9.0，构建 245）就是这样：
  App ID 自动打开了 iCloud，导出和上传都通过，没有警告，作者不用去开发者网站建容器。
  同一天作者在 TestFlight 里试了 245 以后要的改动（深色格子、手机上少打字的公式输入，PR #47）合并后，又传了构建 249，
  版本号还是 0.9.0：送审前同一个版本号可以一直传新构建，送审时选最新的那个。
- 脚本上传前会核对包里的版本号、构建号、加密声明、隐私清单和 iCloud entitlement，有一样不对就不传。
- 传完以后：在 TestFlight 里装到作者的 iPhone、iPad 上验收。内部测试组叫 "Sky"，照 SkyPair 建的：能看到所有构建，测试员是作者。商店资料用 App Store Connect API 填（脚本见本机全局规则，改之前告诉作者）；
  App 隐私标签由作者在网页上填；送审由作者自己点。

### 审核备注、录屏和样例文件（2026-12-18 起）

0.9.0 第一次送审，苹果回了 Guideline 2.1 Information Needed（「2.1.0 Performance: App Completeness」）。这是新 App 常收到的
补资料信，不是说 App 有问题，版本状态也会显示 Rejected。它要七样：在真机、最新系统上录屏（从桌面点开 App 开始，
走一遍常用流程）、用途和用户、使用说明（账号或样例文件）、用到的外部服务、各地区有没有差别、受监管行业的资质、内购。
- **怎么回**（2026-12-18 这样做的）：
  - 作者在 iPhone 上录屏。
  - AI 用 API 把七项的英文回答写进 App Review Information 的 Notes（上限 4,000 字），
    录屏挂成审核附件（`appStoreReviewAttachments`：先建记录，再按返回的 `uploadOperations` 分段 PUT，最后 PATCH `uploaded` 和 MD5）。
  - 作者在网页的审核消息里回复（回复框上限 3,999 字），正文用同一份说明，开头加一句问候，视频再附一次。
  - 回复以后 Resubmit 按钮是灰的，这是正常的：审核员看了回复会接着审；要重新提交时按钮会变亮，作者自己点。
- **Notes 现在写了**：不用账号、不联网、没有第三方服务；AI 只在商店外的 Mac 版里（官网讲 AI，免得审核员问 AI 在哪）；
  首页的 Slides 筛选只列出已有的 PowerPoint 文件，打开时提示以后支持；样例文件的下载链接和用法。
  全文在 App Store Connect 里，以后每次送审照用，功能变了跟着改。
- **样例文件包**：`https://downloads.skylu.ai/skyfolio/skyfolio-sample-files-v1.zip`。审核员在 Safari 里下载、在「文件」里解压，
  再用 Open File… 打开。v1 里是商店截图那套虚构的咖啡店项目（表格、CSV、Markdown）加一份员工手册 docx，
  手册是一次性生成的。以后用 `scripts/store-screenshots/review-samples.sh 输出目录 版本号` 生成，Word 换成截图用的开店计划书。
  下载站的对象永久缓存，内容变了就换个版本号，审核备注里的链接跟着改。上传和核对的步骤见本机全局规则「官网下载文件的发布」。

### 审核说启动崩溃时（2026-12-19 起）

0.9.0（构建 249）第二次送审，苹果的自动消息说首次启动后崩溃，没附日志、机型和系统版本。下次照这个顺序查：
- **先找日志**：看审核消息的附件，再用 API 查 `betaFeedbackCrashSubmissions` 和构建的 `diagnosticSignatures`（这次都是空的）。
- **在同一个大版本的真机上测同一个构建**：从 TestFlight 装，从桌面点开，升级安装和全新安装都要测（删 App 会连本机文件一起删，先挪走）。
  手机和 Mac 配对后，`xcrun devicectl device info files --domain-type systemCrashLogs` 能列出手机上的崩溃记录。
- **再用模拟器扫**：Release 配置，iPhone 和 iPad 都测首次启动，然后跑
  `SKYFOLIO_SIM_RUNTIME=27.2 SKYFOLIO_SIM_FAMILY=iPhone scripts/check-ios.sh`（换成本机有的版本）。
  CI 的机器 2026-12-19 时最高只有 Xcode 26.6，测不到 iOS 27，这一步只能在本机跑。
- **复现不了**：回复里写清测过的机型、系统和装法，要崩溃日志、机型、系统版本，再用同一个构建重新提交。没有 bug 可修时，换构建没有意义。

### 工程里为上架做的（2026-12-17）

- **隐私清单** `Mobile/App/PrivacyInfo.xcprivacy`：不追踪，不收集数据。只声明了「文件时间戳」这一类 API，
  因为 iOS 用到的共享代码调了 `stat`、`fstat`、`lstat`、`fstatat` 和 `contentModificationDate`。理由写了两条：
  C617.1（App 自己容器里的文件）和 3B52.1（用户从「文件」选给 App 的文件）。
  2026-12-17 用 `nm -u` 扫过 Release 包，只有这一类。以后 iOS 链进来的模块要是用了 UserDefaults、开机时间、磁盘空间
  这几类 API，要在清单里补上，不然上传会被打回。
- **加密声明** `ITSAppUsesNonExemptEncryption = NO`（`Mobile/App/Info.plist`）：App 只用 CryptoKit 给版本历史算 SHA-256 摘要，
  不加密数据，自己也不联网。写上这一项，每次上传就不用再回答出口合规的问题。
- **开发团队**（Team ID）写进了手机工程的 App 目标：脚本归档要用，在 Xcode 里直接装到真机也要用。
- 已经合格、不用改的：图标是 1024 像素、没有透明通道；iPad 四个方向都支持，满足分屏的要求。

App Store 那一路还没做完的，记在 `TODO.md`「App Store 和真机」。

## 账号和凭据的现状

账号、签名证书、公证凭据、App Store Connect API 的现状和用法都写在作者本机的全局规则里，所有 App 共用，
不进这个公开仓库（AGENTS.md 第 8 条）。这里只记和 SkyFolio 有关的：

- **签名证书**：仓库里只钉证书的 SHA-1（`packaging/signing-identity.sha1`），到期和续证书见上面「商店外的 Mac 版」。
- **公证凭据**：默认那份和备用那份都在钥匙串里，`notarize.sh` 怎么换用见上面「商店外的 Mac 版」。
- **App Store Connect API**：密钥不打印、不复制进仓库，不进 CI、issue、PR。查 SkyFolio 的记录用
  `GET '/v1/apps?filter[bundleId]=ai.skylu.skyfolio'`，记录名「SkyFolio - Document Workspace」（2026-12-17 由「SkyFolio - AI Sheets & Docs」改名）。
- **本机**：装了 Xcode 27.2（2026-12-14 核对，`xcode-select` 指着它；以前只有命令行工具），`notarytool`、`stapler` 都有。证书链需要的 Developer ID G2 中间证书已经手动装好。
- **钥匙串授权**：2026-11-26 在这台机器上签名没有弹窗，私钥已经允许 `codesign` 用。
  换机器、重新导入证书以后，第一次签会弹钥匙串授权窗口，要作者输入登录密码、点「始终允许」：
  - 签之前先告诉作者；
  - 窗口没人点，codesign 就一直停在那里等。
