#!/usr/bin/env bash
# Mac App Store 的 6 张设计截图（作者 2026-12-17 定的风格）：生成虚构的咖啡店示例项目，用整窗截图模式离屏拍工作区窗口，
# 再套 template.html 出 2880×1800。不弹窗口、不抢焦点；整窗截图模式自己用临时目录，不碰本机正在用的 SkyFolio。
# 用法：scripts/store-screenshots/mac.sh 全新输出目录 [SkySheet 可执行文件]
# 不给可执行文件就先编调试版。只写输出目录，生成的图和示例文件都不进仓库；传到 App Store Connect 用 asc.mjs（见 docs/release.md）。
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
out=${1:?用法：mac.sh 全新输出目录 [SkySheet 可执行文件]}
[[ -e $out ]] && { echo "输出目录已存在，换一个：$out" >&2; exit 1; }
bin=${2:-}
if [[ -z $bin ]]; then
  (cd "$repo" && nice -n 10 swift build -j 4 --arch arm64 --product SkySheet >/dev/null)
  bin="$(cd "$repo" && swift build --arch arm64 --show-bin-path)/SkySheet"
fi
mkdir -p "$out/raw"
out=$(cd "$out" && pwd)
project="$out/project/Coffee Shop"
mkdir -p "$project"
python3 -I "$here/make-demo.py" "$project" >/dev/null
python3 -I "$here/make-docx.py" "$project/Riverside Opening Plan.docx" >/dev/null

icon="$repo/packaging/Assets.xcassets/AppIcon.appiconset/SkyFolio.png"
common=(--size 1200x600 --app-icon "$icon" --ai-clients claude-code,codex --project-name "Coffee Shop")
shoot() {
  local name=$1; shift
  nice -n 10 "$bin" --snapshot-workspace "$project" --snapshot-output "$out/raw/$name.png" "${common[@]}" "$@" >/dev/null
}
shoot 1-ai-sheet --open "Coffee Sales.xlsx,September Review.md,Riverside Opening Plan.docx" --active "Coffee Sales.xlsx" \
  --sheet Summary --select C6 --appearance aqua
shoot 2-trace --open "Coffee Sales.xlsx" --sheet Summary --select C6 --zoom 1.5 --appearance aqua
shoot 3-markdown --open "Coffee Sales.xlsx,September Review.md" --active "September Review.md" --markdown-mode split --appearance aqua
shoot 4-word --open "Coffee Sales.xlsx,September Review.md,Riverside Opening Plan.docx" --active "Riverside Opening Plan.docx" \
  --appearance aqua
shoot 5-projects --open "Coffee Sales.xlsx,September Review.md,Menu Prices.csv" --split "Coffee Sales.xlsx|September Review.md" \
  --split-position 0.5 --sheet Summary --select C6 --appearance aqua
shoot 6-dark --open "Coffee Sales.xlsx,September Review.md" --split "Coffee Sales.xlsx|September Review.md" --split-position 0.5 \
  --sheet Summary --select C6 --appearance dark

# 标题和说明只写已经发布的功能（官网同一规矩）。改了 App 的说法，这里跟着改。
render() { "$here/render.sh" "$out/mac-$1.png" "$2" "$out/raw/$3.png" "SkyFolio" "$4" "$5"; }
render 01 light 1-ai-sheet "Let AI work in your spreadsheets" \
  "Connect AI apps like Claude Code. They read your data and write their results to new sheets, so your original numbers stay untouched."
render 02 light 2-trace "Every number traces back" \
  "Results are live formulas that point back to the rows they came from, so you can check any figure."
render 03 light 3-markdown "Write Markdown, see the preview" "Edit the source and read the formatted note side by side."
render 04 light 4-word "Read Word documents" "Open .docx files in a clean, read-only preview. SkyFolio never changes them."
render 05 light 5-projects "All your projects in one window" "Add folders as projects, open files in tabs and put two side by side."
render 06 dark 6-dark "Made for Dark Mode" "Sheets and notes follow your Mac's appearance. Your files keep their own colors."
