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
  4. 核对 `codesign -dvv <App>` 的 Authority 是 `Developer ID Application: TIANYU LU (26TVX3S9FR)`，
     `spctl --assess --type execute -vv <App>` 是 accepted、source=Notarized Developer ID（`notarize.sh` 最后会打出来）。
  CI 不传 DMG（里面是 ad-hoc 签的包，不能给人）；发版的 DMG 照旧本机 `build-app.sh` 出，签名和公证都在本机做（设计第十一节）。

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
- `notarize.sh` 用 `notarytool` 的 `notary-26TVX3S9FR` 提交公证，通过后 `stapler` 钉票据、`spctl` 评估。App 交 zip，DMG 直接交。
  它对 DMG 做的就是下面三步，脚本用不了时照着手动跑：
  ```
  xcrun notarytool submit <DMG> --keychain-profile notary-26TVX3S9FR --wait
  xcrun stapler staple <DMG>
  xcrun stapler validate <DMG>
  ```
  状态不是 Accepted 就停下，看原因：`xcrun notarytool log <提交 ID> --keychain-profile notary-26TVX3S9FR`（脚本会自动打出来）。
- 打包工具自带的公证如果要填密码或 .p8，就关掉它，用上面的命令。别的 App 的现成例子：SkyPair 仓库的 `scripts/release-mac.sh`。
  一次二三十秒到几分钟。
- 2026-11-26 实测：0.3.11 的 App 和 DMG 都公证通过，`spctl` 都是 accepted、source=Notarized Developer ID。
  开了强化运行时的 App 通过 MCP 拉起、回 `get_status` 都正常，没有加任何 entitlements。
- 从「Skylu Signing」换过来的第一版，系统给过的文件夹权限（「文稿」「下载」等）要再给一次：权限按签名记，签名换了。
  以后同一个 Team 换版本、续证书都不用再给。
- 证书 2027-12-25 到期。续了新证书，改 `packaging/signing-identity.sha1`。
- **发给别人下载**：DMG 传到 R2 的 `skylu-downloads` 桶，键名 `skyfolio/SkyFolio-<版本>-arm64.dmg`，公开地址是
  `https://downloads.skylu.ai/skyfolio/…`。用 SkyCut 仓库的 `scripts/r2.py`（`put`，缓存给 `IMMUTABLE`），
  先 `set -a; source ~/.config/srtflow/r2.env; set +a`，令牌只给这个桶，不打印。传完之前别去访问新地址，不然 CDN 会把 404 缓存下来。
  传完下载回来比一次 SHA-256，再在个人网站仓库把 `_redirects` 的 `/download/skyfolio` 改指向新文件（那个仓库合并即部署）。
  2026-12-17 这样发了 0.8.4（上一版公开的是 0.3.11），同一天又发了 0.8.5：第一版深色外观下格子也变深，和官网的深色截图一致
  （PR #47；`build-app.sh` 一次做完签名、App 和 DMG 的公证，传完下载回来 SHA-256 一致）。

## iPhone、iPad 上 App Store（2026-12-17 起）

作者 2026-12-17 定：
- **先免费**：不用签付费协议，也不用填税务和银行信息。
- **Mac 继续走商店外的 DMG**，以后也上 Mac App Store（等沙盒改造，见 `TODO.md`）。
- **商店名 `SkyFolio - Document Workspace`**，不带「AI」：手机、平板上没有连接 AI 的功能，名字带 AI，审核员会问 AI 在哪。
  - 名字往宽里起，因为以后还要开 PDF、Keynote、CAD 这类文件。现在能开哪些格式写在副标题里，副标题每次发新版都能改。
  - 名字、副标题、简介、关键词都只写已经做到的功能，写了还没做的会被拒。
  - 同一个 App 记录下，名字和副标题是 iPhone、iPad、Mac 共用的；简介、关键词每个平台各写一份，Mac 那份照样可以讲 AI。
- **商店页先只做英文**。
- **版权行**写 `2026 TIANYU LU`：个人开发者，商店上显示的开发者就是这个名字。**审核联系人**和 SkyPair 用同一份。
- 分类：效率（主）、商务（副）。声明不含第三方内容。除中国大陆和欧盟 27 国外，所有地区都卖。
- 支持邮箱 support@skystudioai.com，写在支持页面和隐私政策上。
- **审核通过后自动上架**（作者 2026-12-17 定）。官网 iPhone、iPad 那节的 "Coming soon" 晚几天换成 App Store 按钮也没关系。
- **欧盟**：开发者账号从来没声明过交易商身份。2026-12-17 用 API 查，SkyPair 在欧盟 27 国都是「没提供交易商身份、不能销售」。
  交易商身份先在账号上确认一次（App Store Connect 网页「商务」→ Agreements → Compliance，填联系信息并核实），
  之后每个 App 还能单独设（App → General → App Compliance）。不确认，SkyFolio 和 SkyPair 都上不了欧盟。
  个人账号可以填家以外的地址（比如公司地址、邮政信箱），但要上传能证明本人和这个地址有关联的文件（苹果说明，2026-12-17 查）。
  SkyPair 收费，账号在做买卖，所以不能声明「不是交易商」（2026-12-17 作者一度同意这么选，得知 SkyPair 收费后作废）。
  作者 2026-12-17 定：**SkyFolio 先不上欧盟**，这次不声明交易商，以后有空再处理。到时候声明是交易商，以个人开发者身份填个人地址，
  上传证明文件；苹果核实后，地址、电话、邮箱会公开显示在欧盟的商店页上。

2026-12-17 已经用 API 写进 App Store Connect：名字、分类、不含第三方内容、iOS 版本号（1.0 改成 0.9.0）、版权行、审核联系人。
- **隐私政策和支持页面**放在个人网站 skylu.ai 的 `/projects/skyfolio/` 下（仓库 `skylu_ai_personal_web`），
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
- 传完以后：在 TestFlight 里装到作者的 iPhone、iPad 上验收。内部测试组叫 "Sky"，照 SkyPair 建的：能看到所有构建，测试员是作者。商店资料用 `asc.mjs` 填（改之前告诉作者）；
  App 隐私标签由作者在网页上填；送审由作者自己点。

### 工程里为上架做的（2026-12-17）

- **隐私清单** `Mobile/App/PrivacyInfo.xcprivacy`：不追踪，不收集数据。只声明了「文件时间戳」这一类 API，
  因为 iOS 用到的共享代码调了 `stat`、`fstat`、`lstat`、`fstatat` 和 `contentModificationDate`。理由写了两条：
  C617.1（App 自己容器里的文件）和 3B52.1（用户从「文件」选给 App 的文件）。
  2026-12-17 用 `nm -u` 扫过 Release 包，只有这一类。以后 iOS 链进来的模块要是用了 UserDefaults、开机时间、磁盘空间
  这几类 API，要在清单里补上，不然上传会被打回。
- **加密声明** `ITSAppUsesNonExemptEncryption = NO`（`Mobile/App/Info.plist`）：App 只用 CryptoKit 给版本历史算 SHA-256 摘要，
  不加密数据，自己也不联网。写上这一项，每次上传就不用再回答出口合规的问题。
- **开发团队** 26TVX3S9FR 写进了手机工程的 App 目标：脚本归档要用，在 Xcode 里直接装到真机也要用。
- 已经合格、不用改的：图标是 1024 像素、没有透明通道；iPad 四个方向都支持，满足分屏的要求。

App Store 那一路还没做完的，记在 `TODO.md`「App Store 和真机」。

## 账号和凭据的现状

- **账号**：Apple Developer Program 已续费，个人账号。Team ID `26TVX3S9FR`，团队名 TIANYU LU。
- **签名身份**：`Developer ID Application: TIANYU LU (26TVX3S9FR)`，在 login 钥匙串里。
  - SHA-1 `1EC5EDA20BE8A7584E1744525669A3AFE69F8841`，2027-12-25 到期。
  - `security find-identity -v -p codesigning` 显示 1 valid（2026-11-25 核对过）。
- **公证凭据**：钥匙串里的 notarytool profile，2026-11-26 用 `notarytool history` 核对过，两份都能用。
  - `notary-26TVX3S9FR`：默认用它，所有 Mac App 共用（作者 2026-12-14 定，当天核对过能用）。它是 App 专用密码，改或重置 Apple ID 密码时会作废。
  - `skylu-notary`：团队 API Key，2026-12-14 以前默认用它，现在备用：`SKYFOLIO_NOTARY_PROFILE=skylu-notary scripts/signing/notarize.sh …`。
- **App Store Connect API**（作者 2026-12-14 配好，这台机器上的项目共用）：用 `~/.appstoreconnect/asc.mjs`，它自己读密钥、签令牌。
  - 这把 Key 是 App Manager 权限（作者 2026-12-14 确认），上传、改商店页用它；`skylu-notary` 那把只有 Developer 权限，上传用不了。
    2026-12-14 只试过读：App、版本、App ID、证书、描述文件都查得到；还没用它写过。
  - 密钥和 ID 只放在 `~/.appstoreconnect/`。不打印密钥和令牌，不复制进仓库，不进 CI、issue、PR。
  - 查：`node ~/.appstoreconnect/asc.mjs GET '/v1/apps?filter[bundleId]=ai.skylu.skyfolio'`。2026-12-14 试过，能查到
    「SkyFolio - AI Sheets & Docs」（2026-12-17 改名「SkyFolio - Document Workspace」）。改：`asc.mjs <POST|PATCH|DELETE> <路径> '<JSON>'`。脚本里也能 `import { api, all }`，`all` 会翻完所有页。
- **本机**：装了 Xcode 27.2（2026-12-14 核对，`xcode-select` 指着它；以前只有命令行工具），`notarytool`、`stapler` 都有。证书链需要的 Developer ID G2 中间证书已经手动装好。
- **钥匙串授权**：2026-11-26 在这台机器上签名没有弹窗，私钥已经允许 `codesign` 用。
  换机器、重新导入证书以后，第一次签会弹钥匙串授权窗口，要作者输入登录密码、点「始终允许」：
  - 签之前先告诉作者；
  - 窗口没人点，codesign 就一直停在那里等。
