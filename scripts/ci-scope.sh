#!/usr/bin/env bash
# CI 用：这次改动要查到哪一步（作者 2026-12-13 定，2026-12-24 加「只改文档」一档）。写进 $GITHUB_OUTPUT 的 scope：
#   none  只改了文档，什么都不编，不占 macOS 机器
#   mac   只影响 Mac：跑 Mac 自检
#   all   iPhone / iPad 也用得到：再加模拟器。一轮的时间九成花在模拟器上，只改 Mac 或文档的 PR 不该等它
#
# 判断是「白名单跳过」：只有每个改动的文件都落在下面列出的路径里才降一档。共用库、Package.swift、Fixtures
# （模拟器自检会拷样例进去）、Mobile/、新加的目录、check-ios.sh、checks.yml 和排任务的脚本都默认全跑：宁可多跑一轮，不漏。
# 比不出改了什么（基准提交拿不到、是全零）也全跑。
#
# 用法：scripts/ci-scope.sh <基准提交> [要比的提交，默认 HEAD]。本机跑时结果打到标准输出。第二个参数给本机拿历史提交
# 试判断用，CI 不传。
set -euo pipefail
cd "$(dirname "$0")/.."

out="${GITHUB_OUTPUT:-/dev/stdout}"
base="${1:-}"
head="${2:-HEAD}"

decide() {
  echo "scope=$1" >> "$out"
  echo "要查的范围：$1（$2）" >&2
}

if [[ -z "$base" || "$base" =~ ^0+$ ]]; then
  decide all "没有可比的基准提交"
  exit 0
fi
# --no-renames：改名默认只列新路径，文件从共用库或 Mobile/ 挪进 Mac 目录、文档时会被当成没碰移动端。
# quotepath=false：中文路径默认加引号转义，对不上下面的开头，只改中文名的文档也会白跑一轮。
if ! changed="$(git -c core.quotepath=false diff --no-renames --name-only "$base" "$head" 2>/dev/null)"; then
  decide all "比不出 ${base} 以来改了什么"
  exit 0
fi

# scripts/ci.py 只在本机用，CI 上除了排任务时跑一遍它自带的例子，没有别的可测。
documents='^(docs/|[^/]+\.md$|LICENSE$|\.gitignore$|scripts/ci\.py$)'
# 只影响 Mac 的路径。Sources/ 下只列 Mac App、Mac 自检和 MCP 这几个目标：移动端链接的三个产品
# （SkyFolioWorkbook、SkyFolioTheme、SkyFolioDocuments）和它们依赖的库都不在这里，新加的目标默认也不在。
mac_only='^(Sources/(SkySheet|SkySheetChecks|SkySheetMCP|SkySheetMCPKit)/|packaging/|scripts/|\.github/workflows/build-app\.yml$)'
# 上面放行的目录里这几个例外：模拟器自检、决定跑什么的两个脚本，还有移动工程直接引用的图标素材（Mobile/SkyFolio.xcodeproj）。
mobile_exceptions='^(scripts/(check-ios\.sh|ci-scope\.sh|ci_plan\.py)$|packaging/Assets\.xcassets/)'

# grep 没找到是 1，出错是 2：出错不能当成「没有」，那样会少跑。让脚本失败，这一轮就是红的。
pick() { grep "$@" || [[ $? == 1 ]]; }
code="$(pick -Ev "$documents" <<<"$changed" | sed '/^$/d')"
mobile="$( { pick -Ev "$mac_only" <<<"$code" && pick -E "$mobile_exceptions" <<<"$code"; } | sed '/^$/d')"
if [[ -z "$code" ]]; then
  decide none "只改了文档"
elif [[ -z "$mobile" ]]; then
  decide mac "只影响 Mac"
else
  decide all "改到了移动端用得到的：$(head -n 5 <<<"$mobile" | paste -sd ' ' -)"
fi
