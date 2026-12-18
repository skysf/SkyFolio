#!/usr/bin/env bash
# 给 App Review 的样例文件包（2026-12-18 起）：审核员的测试机上不一定有 xlsx、docx，App 自己又建不了 Word，
# 所以审核备注里给一个下载链接，审核员在 Safari 里下载、在「文件」里解压，再用 Open File… 打开。
# 内容是商店截图那套虚构的咖啡店项目，make-demo.py 加 --plain 去掉 AI 标记（iPhone、iPad 版没有 AI 功能）。
# 用法：scripts/store-screenshots/review-samples.sh 全新输出目录 包的版本号
# 产物：输出目录/skyfolio-sample-files-v<版本号>.zip，解压出「SkyFolio Sample Files」文件夹。
# 下载站的对象永久缓存、不能原地改，内容变了就换一个版本号。上传和审核备注的写法见 docs/release.md。
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?用法：review-samples.sh 全新输出目录 包的版本号}
version=${2:?用法：review-samples.sh 全新输出目录 包的版本号}
[[ -e $out ]] && { echo "输出目录已存在，换一个：$out" >&2; exit 1; }
folder="$out/SkyFolio Sample Files"
mkdir -p "$folder"
python3 -I "$here/make-demo.py" "$folder" --plain >/dev/null
python3 -I "$here/make-docx.py" "$folder/Riverside Opening Plan.docx" >/dev/null
# 用 Python 打包：Finder 和 zip 命令会把 .DS_Store、__MACOSX 一起打进去。
python3 -I - "$out" "$version" <<'EOF'
import sys, zipfile
from pathlib import Path
out = Path(sys.argv[1]); root = out / "SkyFolio Sample Files"
target = out / f"skyfolio-sample-files-v{sys.argv[2]}.zip"
with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as z:
    for f in sorted(root.iterdir()):
        z.write(f, f"{root.name}/{f.name}")
print(target)
EOF
