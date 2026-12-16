#!/usr/bin/env bash
# 归档 iPhone、iPad 版（同一个包），签上 App Store 用的分发签名，传到 App Store Connect；处理完在 TestFlight 里能看到。
# 只在本机跑：签名靠 Xcode 里登录的 Apple 账号，不进 CI。送审（Submit）由作者自己在网页上点，这个脚本不碰。
#
# 为什么用 Xcode 自动签名：本机钥匙串里只有 Developer ID 和开发证书，没有 Apple Distribution 的私钥。
# 导出时 Xcode 用苹果那边替团队保管的分发证书（云端管理）签名，描述文件也由它按 entitlements 生成。
# SkyPair 2026-12-11、12 两次就是这样传上去的（它的 scripts/release-ios.sh）。所以这里不新建、不导入任何证书。
# 第一次跑时 Xcode 会在开发者账号里替 App ID 打开 entitlements 要的 iCloud，并生成描述文件。
# 如果报 iCloud 容器 iCloud.ai.skylu.skyfolio 不存在，就请作者先在开发者网站建好容器，再跑一次（docs/release.md）。
#
# 版本号：iPhone、iPad 和 Mac 用同一串号，规则见 docs/release.md。
# 构建号用提交数：同一个版本号下，每次上传的构建号必须比上次大，main 的提交数只增不减。
# 所以上传前工作区必须干净，一个构建号只对应一个提交；也最好从 main 上传，别的分支的提交数可能和 main 撞号。
#
# 用法：VERSION=x.y.z scripts/signing/upload-ios.sh           归档并上传
#       VERSION=x.y.z UPLOAD=0 scripts/signing/upload-ios.sh  只导出 .ipa 到 dist/ios/export/，不上传，自己核对用
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/signing/common.sh

VERSION="${VERSION:-}"
UPLOAD="${UPLOAD:-1}"
if ! [[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "用法：VERSION=x.y.z [UPLOAD=0] scripts/signing/upload-ios.sh（版本号要写成三段数字）" >&2
  exit 1
fi
if [ -n "$(git status --porcelain --untracked-files=normal)" ]; then
  if [ "${UPLOAD}" != "0" ]; then
    echo "✗ 工作区有没提交的改动。构建号是提交数，要和一个提交一一对应：先提交再上传。" >&2
    exit 1
  fi
  echo "注意：工作区有没提交的改动，这次只导出、不上传。" >&2
fi
BUILD="$(git rev-list --count HEAD)"

OUT="dist/ios"
ARCHIVE="${OUT}/SkyFolio.xcarchive"
rm -rf "${OUT}"
mkdir -p "${OUT}"

echo "==> 归档 SkyFolio ${VERSION}（构建 ${BUILD}，团队 ${SIGNING_TEAM_ID}）"
xcodebuild archive -quiet -project Mobile/SkyFolio.xcodeproj -scheme SkyFolio -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "${OUT}/DerivedData" -archivePath "${ARCHIVE}" \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="${SIGNING_TEAM_ID}" \
  MARKETING_VERSION="${VERSION}" CURRENT_PROJECT_VERSION="${BUILD}"

# 传之前先核对包里有上架必需的几样，免得传上去才被 App Store Connect 打回。
APP="${ARCHIVE}/Products/Applications/SkyFolio.app"
PLIST="${APP}/Info.plist"
fail() { echo "✗ $1" >&2; exit 1; }
[ "$(plutil -extract CFBundleShortVersionString raw -o - "${PLIST}")" = "${VERSION}" ] || fail "包里的版本号不是 ${VERSION}"
[ "$(plutil -extract CFBundleVersion raw -o - "${PLIST}")" = "${BUILD}" ] || fail "包里的构建号不是 ${BUILD}"
[ "$(plutil -extract ITSAppUsesNonExemptEncryption raw -o - "${PLIST}")" = "false" ] || fail "Info.plist 缺加密声明"
[ -f "${APP}/PrivacyInfo.xcprivacy" ] || fail "包里没有隐私清单 PrivacyInfo.xcprivacy"
codesign -d --entitlements - --xml "${APP}" 2>/dev/null | grep -q 'iCloud.ai.skylu.skyfolio' \
  || fail "签名里没有 iCloud 容器 iCloud.ai.skylu.skyfolio"

if [ "${UPLOAD}" = "0" ]; then DESTINATION="export"; else DESTINATION="upload"; fi
cat >"${OUT}/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>destination</key>
    <string>${DESTINATION}</string>
    <key>signingStyle</key>
    <string>automatic</string>
    <key>teamID</key>
    <string>${SIGNING_TEAM_ID}</string>
    <key>uploadSymbols</key>
    <true/>
    <key>manageAppVersionAndBuildNumber</key>
    <false/>
</dict>
</plist>
EOF
# manageAppVersionAndBuildNumber 关掉：不然 Xcode 会自己改构建号，和提交数对不上。
if [ "${UPLOAD}" = "0" ]; then echo "==> 导出 .ipa（不上传）"; else echo "==> 签名并上传到 App Store Connect"; fi
xcodebuild -exportArchive -quiet -archivePath "${ARCHIVE}" -exportPath "${OUT}/export" \
  -exportOptionsPlist "${OUT}/ExportOptions.plist" -allowProvisioningUpdates

if [ "${UPLOAD}" = "0" ]; then
  echo "导出好了：${OUT}/export/"
else
  echo "已上传 SkyFolio ${VERSION}（${BUILD}）。App Store Connect 处理完（通常十几分钟）才在 TestFlight 里出现。"
fi
