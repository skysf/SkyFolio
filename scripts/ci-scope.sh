#!/usr/bin/env bash
# CI 用：这次改动碰没碰到 iPhone / iPad 用得到的东西，决定跑不跑模拟器（作者 2026-12-13 定）。
# 一轮完整 CI 约 17 分钟，九成花在模拟器上；只改 Mac 或文档的 PR 不该等它。
#
# 判断是「白名单跳过」：只有每个改动的文件都落在下面只影响 Mac 或文档的路径里才跳过。共用库、Package.swift、Fixtures
# （模拟器自检会拷样例进去）、Mobile/、新加的目录、check-ios.sh、本文件和 checks.yml 都默认要跑：宁可多跑一轮，不漏。
# 比不出改了什么（基准提交拿不到、是全零）也照跑。
#
# 用法：scripts/ci-scope.sh <基准提交> [要比的提交，默认 HEAD]。结果写进 $GITHUB_OUTPUT 的 mobile=true|false，
# 本机跑时打到标准输出。第二个参数给本机拿历史提交试判断用，CI 不传。
set -euo pipefail
cd "$(dirname "$0")/.."

out="${GITHUB_OUTPUT:-/dev/stdout}"
base="${1:-}"
head="${2:-HEAD}"

decide() {
  echo "mobile=$1" >> "$out"
  echo "移动端自检：$1（$2）" >&2
}

if [[ -z "$base" || "$base" =~ ^0+$ ]]; then
  decide true "没有可比的基准提交"
  exit 0
fi
# push 事件的基准是推之前的 main，浅克隆里可能没有，单独取一下。取不到下面 diff 会失败，照跑。
if ! git cat-file -e "${base}^{commit}" 2>/dev/null; then
  git fetch --no-tags --depth=1 origin "$base" >/dev/null 2>&1 || true
fi
if ! changed="$(git diff --name-only "$base" "$head" 2>/dev/null)"; then
  decide true "比不出 ${base} 以来改了什么"
  exit 0
fi

# 只影响 Mac 或文档的路径。Sources/ 下只列 Mac App、Mac 自检和 MCP 这几个目标：移动端链接的三个产品
# （SkyFolioWorkbook、SkyFolioTheme、SkyFolioDocuments）和它们依赖的库都不在这里，新加的目标默认也不在。
mac_only='^(Sources/(SkySheet|SkySheetChecks|SkySheetMCP|SkySheetMCPKit)/|docs/|packaging/|scripts/|\.github/workflows/build-app\.yml$|[^/]+\.md$|LICENSE$|\.gitignore$)'
# scripts/ 里这两个例外：一个就是模拟器自检，一个是这份判断本身。
mobile_scripts='^scripts/(check-ios|ci-scope)\.sh$'

relevant="$( { grep -Ev "$mac_only" <<<"$changed" || true; grep -E "$mobile_scripts" <<<"$changed" || true; } | sed '/^$/d')"
if [[ -n "$relevant" ]]; then
  decide true "改到了移动端用得到的：$(head -n 5 <<<"$relevant" | paste -sd ' ' -)"
else
  decide false "只改了 Mac 或文档"
fi
