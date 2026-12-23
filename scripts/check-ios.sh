#!/usr/bin/env bash
# iPhone 和 iPad 使用同一目标，模拟器包只编一次。可以按设备和系统版本独立复查。
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/skyfolio-mobile.XXXXXX")"
results="${SKYFOLIO_RESULTS:-$work/results}"
mkdir -p "$results"
# 跑哪些用例：all 全部，pdf 只跑 PDF 那组，rest 跑其余的。CI 机器多时 iPad 分成两份，点名跑时也能只跑一组（scripts/ci_plan.py）。
group="${SKYFOLIO_UI_TESTS:-all}"
[[ "$group" == all || "$group" == pdf || "$group" == rest ]] || { echo "SKYFOLIO_UI_TESTS 只认 all、pdf、rest" >&2; exit 2; }
settings=(-project Mobile/SkyFolio.xcodeproj -scheme SkyFolio -configuration Debug -derivedDataPath "$work/build" -jobs 4)
# 编真机版只看编不编得过。CI 上一轮只有一份任务编它（scripts/ci_plan.py 的 device_build）。
if [[ "${SKYFOLIO_DEVICE_BUILD:-1}" == 1 ]]; then
  xcodebuild "${settings[@]}" -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
fi
xcodebuild "${settings[@]}" -destination 'generic/platform=iOS Simulator' build-for-testing
# 模拟器等编完再开，不要同时做：CI 的机器只有 3 个核、7 GB 内存，开着模拟器编译从 80 秒变成 5 分半（2026-12-24 试过）。
app="$work/build/Build/Products/Debug-iphonesimulator/SkyFolio.app"
ditto -c -k --keepParent "$app" "$results/SkyFolio-Simulator.zip"

xcrun simctl list devices available --json > "$work/devices.json"
python3 - "$work/devices.json" "${SKYFOLIO_SIM_RUNTIME:-}" "${SKYFOLIO_SIM_FAMILY:-}" > "$work/selected" <<'PY'
import json, re, sys
devices = json.load(open(sys.argv[1]))["devices"]
# 只认「iOS-主-次」：Xcode 27 还会列出只给某一款机型的运行时（iOS-27-2-iPhone19-4），名字按版本号拆不开。
runtimes = sorted((key for key in devices if re.search(r"\.iOS-\d+-\d+$", key)),
                  key=lambda key: tuple(map(int, key.split(".iOS-")[1].split("-"))), reverse=True)
requested = sys.argv[2]
if requested:
    runtime = "com.apple.CoreSimulator.SimRuntime.iOS-" + requested.replace(".", "-")
    if runtime not in runtimes:
        sys.exit(f"Requested simulator runtime unavailable: {requested}")
    runtimes = [runtime]
families = (sys.argv[3],) if sys.argv[3] else ("iPhone", "iPad")
if not set(families) <= {"iPhone", "iPad"}:
    sys.exit(f"Unknown device families: {families}")
for runtime in runtimes:
    selected = [next((d for d in devices[runtime] if d["name"].startswith(family) and d["isAvailable"]), None)
                for family in families]
    if all(selected):
        for family, device in zip(families, selected):
            print(family, device["deviceTypeIdentifier"], runtime)
            print(f"{family}: {device['name']} ({runtime})", file=sys.stderr)
        break
else:
    sys.exit(f"No simulator for {', '.join(families)} in {runtimes}")
PY

device=""
cleanup_device() {
  if [[ -n "$device" ]]; then xcrun simctl delete "$device"; fi
}
trap cleanup_device EXIT
failed=0
while read -r family hardware runtime <&3; do
  device="$(xcrun simctl create "SkyFolio checks $family" "$hardware" "$runtime")"
  xcrun simctl bootstatus "$device" -b
  xcrun simctl install "$device" "$app"
  container="$(xcrun simctl get_app_container "$device" ai.skylu.skyfolio data)"
  mkdir -p "$container/Documents"
  cp Fixtures/IronCalc/arithmetic.xlsx "$container/Documents/Arithmetic.xlsx"
  reader_fixtures=(Preview.md FieldNotes.markdown Signal.png HarborGuide.pdf
                   WordTable.docx WordFootnotes.docx WordComments.docx WordRevisions.docx WordStrict.docx)
  for fixture in "${reader_fixtures[@]}"; do cp "Fixtures/Documents/$fixture" "$container/Documents/$fixture"; done
  # 首页按修改时间排，iPhone 上靠后的行还没建出来、用例点不到。PDF 用例会先按类型筛，把它排到最后，别的文件位置不变。
  touch -t 202001010000 "$container/Documents/HarborGuide.pdf"
  tests="$work/$family-tests.log"
  status=0
  if [[ "$group" != pdf ]]; then
    # 在系统 Files 自己的「我的 iPhone / iPad」放样本，和 SkyFolio 的 Documents 分开。
    xcrun simctl launch "$device" com.apple.DocumentsApp
    # 这个共享目录在部分 runtime 属于提供方扩展，Files 主应用的 get_app_container 查不到。
    source_container="$(python3 - "$container" <<'PY'
from pathlib import Path
import plistlib, sys, time

groups = Path(sys.argv[1]).parents[2] / "Shared/AppGroup"
providers = set()
for _ in range(30):
    for metadata in groups.glob("*/.com.apple.mobile_container_manager.metadata.plist"):
        identifier = plistlib.loads(metadata.read_bytes()).get("MCMMetadataIdentifier", "")
        if "fileprovider" in identifier.lower():
            providers.add(identifier)
        if "fileprovider.localstorage" in identifier.lower():
            print(metadata.parent)
            sys.exit(0)
    time.sleep(1)
sys.exit(f"Local File Provider group unavailable. Found {sorted(providers)}")
PY
  )"
    provider_file="$source_container/File Provider Storage/Picker Seed.csv"
    mkdir -p "$(dirname "$provider_file")"
    printf '31,93\n' > "$provider_file"
    # 苹果自己的 Files 先建立副本，选文件那条排在最后，给提供方留出建索引的时间（它偶尔卡死，见下面的判定）。
    # 位置列表偶尔超时；准备这条重试一次。已登记的副本会被复用，末尾仍核对只有一份并且确实写回。
    if ! xcodebuild "${settings[@]}" -destination "id=$device" -parallel-testing-enabled NO \
      -only-testing:SkyFolioUITests/WorkbookUITests/testPrepareFileUsingSystemProvider \
      -retry-tests-on-failure -test-iterations 2 \
      -collect-test-diagnostics never -resultBundlePath "$work/$family-prepare.xcresult" test-without-building; then
      failed=1
      xcrun xcresulttool export attachments --path "$work/$family-prepare.xcresult" --output-path "$results/$family-preparation"
    fi
    # 失败的用例在同一台模拟器上再跑一次：Xcode 偶尔拉不起 App（2026-11-25 iPad「Timed out while launching」）。
    # 编辑与重开那条重跑时文件已被上一次改过，输入会接成「77」，必然再失败，真问题不会被洗成通过。
    if ! xcodebuild "${settings[@]}" -destination "id=$device" -parallel-testing-enabled NO \
      -skip-testing:SkyFolioUITests/WorkbookUITests/testPrepareFileUsingSystemProvider \
      -skip-testing:SkyFolioUITests/PDFUITests \
      -retry-tests-on-failure -test-iterations 2 \
      -collect-test-diagnostics never -resultBundlePath "$work/$family.xcresult" test-without-building 2>&1 | tee "$tests"; then
      status=1
      container="$(xcrun simctl get_app_container "$device" ai.skylu.skyfolio data)"
      python3 - "$container" <<'PY'
import json, pathlib, sys
history = pathlib.Path(sys.argv[1]) / "Library/Application Support/ai.skylu.skyfolio/History"
for version in sorted(history.glob("*/*.json")):
    print("Simulator history", version.parent.name, json.loads(version.read_bytes())["title"])
PY
    fi
    # 重跑才过的也留日志：不然只知道第一次没过，永远查不出为什么。
    if [[ $status == 1 ]] || grep -q "^Test Case .* failed (" "$tests"; then
      xcrun simctl spawn "$device" log show --last 12m --info --style compact \
        --predicate '(subsystem BEGINSWITH "com.apple.FileProvider" OR subsystem BEGINSWITH "com.apple.DocumentManager") AND (messageType == error OR eventMessage CONTAINS[c] "pick" OR eventMessage CONTAINS[c] "materializ")' \
        > "$results/$family-files.log" || true
    fi
    xcrun xcresulttool export attachments --path "$work/$family.xcresult" --output-path "$results/$family"
  fi
  if [[ "$group" != rest ]]; then
    # PDF 单独跑，排在后面：它会往首页里多放几份 PDF，不能影响前面的用例。日志接在同一份里，重跑才过的一样标警告。
    # 先放一份和导出的默认名同名的文件，最后核对它没被盖掉。
    container="$(xcrun simctl get_app_container "$device" ai.skylu.skyfolio data)"
    cp Fixtures/Documents/HarborGuide.pdf "$container/Documents/HarborGuide (Annotated).pdf"
    if ! xcodebuild "${settings[@]}" -destination "id=$device" -parallel-testing-enabled NO \
      -only-testing:SkyFolioUITests/PDFUITests -retry-tests-on-failure -test-iterations 2 \
      -collect-test-diagnostics never -resultBundlePath "$work/$family-pdf.xcresult" test-without-building 2>&1 | tee -a "$tests"; then
      failed=1
    fi
    xcrun xcresulttool export attachments --path "$work/$family-pdf.xcresult" --output-path "$results/$family-pdf"
  fi
  # 0：全过，重跑才过的标警告；3：只是模拟器「文件」交不出所选文件，记警告；其余都算失败。
  verdict=0
  python3 - "$family" "$status" "$tests" "$results/$family-files.log" <<'PY' || verdict=$?
import pathlib, re, sys
family, status = sys.argv[1], int(sys.argv[2])
output = pathlib.Path(sys.argv[3]).read_text(errors="replace")
cases = re.findall(r"Test Case '-\[SkyFolioUITests\.(\w+ \w+)\]' (passed|failed)", output)
failed = {name for name, result in cases if result == "failed"}
passed = {name for name, result in cases if result == "passed"}
for name in sorted(failed & passed):
    print(f"::warning title={family} UI test passed on retry::{name} failed once and passed when run again. The first failure is in the log.")
if status == 0:
    sys.exit(0)
# 模拟器本机「文件」提供方偶尔建索引卡死，被系统杀掉重启后查不到刚登记的文件（FP -1005），
# 选了交不出来，SkyFolio 根本收不到文件。只认这一种：只有选文件那条失败、每次都停在「表格没打开」、
# 系统日志里提供方说所选文件不存在。iPhone 和 iPad 走同一份代码，平时另一台照常验证这条路。
picker = "WorkbookUITests testSelectExternalWorkbookFromFiles"
messages = [message for name, message in re.findall(r"error: -\[SkyFolioUITests\.(\w+ \w+)\] : (.*)", output)
            if name == picker]
files = pathlib.Path(sys.argv[4])
system = files.read_text(errors="replace") if files.exists() else ""
lost = re.search(r"(Cannot get URL for item ID|Could not resolve bookmark).*NSFileProviderErrorNonExistentItemIdentifier", system)
if failed - passed == {picker} and messages and lost \
        and all(message.startswith("XCTAssertTrue failed - The workbook did not open") for message in messages):
    print(f"::warning title={family} Files provider lost the picked file::The simulator's Files provider could not hand over "
          f"the picked document (FP -1005), so SkyFolio never received it. Not counted as a failure; see {files.name}.")
    sys.exit(3)
sys.exit(1)
PY
  if [[ $verdict == 0 && "$group" != pdf ]]; then
    python3 - "$provider_file" <<'PY'
import csv, pathlib, sys
seed = pathlib.Path(sys.argv[1])
assert seed.read_bytes() == b"31,93\n", "The seed itself was modified"
copies = [item for item in seed.parent.glob("Picker Seed*.csv") if item != seed]
assert len(copies) == 1, f"Expected one document created by Files, found {copies}"
with copies[0].open(newline="", encoding="utf-8-sig") as file:
    assert list(csv.reader(file)) == [["31", "93"], ["", "47"]], "External provider did not receive the edit"
PY
  elif [[ $verdict != 0 && $verdict != 3 ]]; then
    failed=1
  fi
  # XCTest 启动专用测试安装时可能换数据容器。按最终安装的路径核对原字节。
  container="$(xcrun simctl get_app_container "$device" ai.skylu.skyfolio data)"
  intact=1
  for fixture in "${reader_fixtures[@]}"; do
    if ! cmp "Fixtures/Documents/$fixture" "$container/Documents/$fixture"; then
      echo "::error title=$family read-only fixture is missing or changed::$fixture"
      intact=0
    fi
  done
  if [[ "$group" != rest ]] && { ! cmp Fixtures/Documents/HarborGuide.pdf "$container/Documents/HarborGuide (Annotated).pdf" \
    || ! test -f "$container/Documents/HarborGuide (Annotated) (2).pdf"; }; then
    echo "::error title=$family export did not get its own name::HarborGuide (Annotated).pdf"
    intact=0
  fi
  if [[ $intact == 1 ]]; then
    echo "$family read-only fixtures are byte-for-byte identical"
  else
    failed=1
  fi
  xcrun simctl shutdown "$device"
  cleanup_device
  device=""
done 3< "$work/selected"
while read -r family hardware runtime; do compgen -G "$results/$family*" > /dev/null; done < "$work/selected"
exit "$failed"
