#!/usr/bin/env bash
# 把一张 App 截图套进商店截图的设计（template.html：SkyFolio 配色的背景、大标题、一行说明、带阴影的窗口），
# 用无界面的 Chrome 按 2 倍出图：1440×900 的画布 = 2880×1800，Mac App Store 支持这个尺寸。不弹窗口。
# 用法：render.sh 输出.png light|dark App截图.png 窗口标题 "大标题" "说明"
# App 截图用 `SkySheet --snapshot-workspace … --size 1200x600` 拍（窗口在画布里就是 1200 点宽，字最清楚）。
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[[ $# == 6 ]] || { echo "用法：render.sh 输出.png light|dark App截图.png 窗口标题 大标题 说明" >&2; exit 2; }
output=$1 theme=$2 image=$3
[[ $theme == light || $theme == dark ]] || { echo "主题只能是 light 或 dark" >&2; exit 2; }
[[ -e $output ]] && { echo "输出已存在，先删掉：$output" >&2; exit 1; }
[[ -f $image ]] || { echo "找不到截图：$image" >&2; exit 1; }
chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
[[ -x $chrome ]] || { echo "要用 Google Chrome 的无界面模式排版，这台机器上没找到" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 -I - "$here/template.html" "$work/page.html" "$theme" "$(cd "$(dirname "$image")" && pwd)/$(basename "$image")" "$4" "$5" "$6" <<'PY'
import html, sys
template, page, theme, image, title, headline, sub = sys.argv[1:8]
text = open(template, encoding="utf-8").read()
for key, value in {"__THEME__": theme, "__IMAGE__": "file://" + image, "__FILE__": html.escape(title),
                   "__TITLE__": html.escape(headline), "__SUB__": html.escape(sub)}.items():
    text = text.replace(key, value)
open(page, "w", encoding="utf-8").write(text)
PY
"$chrome" --headless=new --disable-gpu --hide-scrollbars --user-data-dir="$work/profile" --allow-file-access-from-files \
  --force-device-scale-factor=2 --window-size=1440,900 --virtual-time-budget=5000 \
  --screenshot="$output" "file://$work/page.html" >/dev/null 2>&1
size=$(sips -g pixelWidth -g pixelHeight "$output" | awk '/pixel/ {print $2}' | paste -sd x -)
[[ $size == 2880x1800 ]] || { echo "出图尺寸不对：$size（$output）" >&2; exit 1; }
echo "$output"
