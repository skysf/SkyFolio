#!/usr/bin/env python3
"""CI 的两头：在 GitHub 上排任务（plan），在本机推代码、点名跑、等结果（push / run / watch）。

机器怎么分（作者 2026-12-24 定）：一个账号同时最多 5 台 macOS，所有项目共用，优先给 SkyCut。SkyCut 在用时 SkyFolio 只占
1 台，它没在用时最多 3 台。SkyFolio 的 CI 看不到别的仓库，所以由本机在开跑之前看一眼，把台数和时间写进仓库变量
MACOS_SLOTS。没写、写了超过一刻钟、重跑的，都按 1 台。

用法（在分支上，gh 要登录好）：
  scripts/ci.py push             推当前分支，等 PR 那一轮跑完
  scripts/ci.py run iphone       只跑一份：iphone、ipad、mobile（两台都跑）或 ui（macOS 15 上的界面自检）
  scripts/ci.py watch [run id]   接着等；不给就是当前提交最近的一轮
  scripts/ci.py slots            只看一眼、写好台数，自己另外推
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

PRIORITY = "skysf/SkyCut"
MOST = 3              # SkyCut 没在用时最多几台
FRESH = 15 * 60       # MACOS_SLOTS 多少秒以内写的才算数
GIVE_WAY = 10 * 60    # 开跑多少秒以内才让机器：再往后很快就跑完，取消重来反而占得更久
REPO = "repos/{owner}/{repo}"  # gh 会换成当前仓库

CORE = {"name": "core", "host": "macos-26", "mac": "core", "cache": ".build"}
UI = {"name": "ui", "host": "macos-15", "mac": "ui", "cache": ".build/ui-checks"}
# 两份并成一份时放在 macOS 15：作者的电脑是 26，只有 15 上才有的问题本机发现不了。
MAC = {"name": "mac", "host": "macos-15", "mac": "all", "cache": ".build"}
IPHONE = {"name": "iPhone", "host": "macos-15", "family": "iPhone", "runtime": "18.6"}
# 编真机版（不签名，只看编不编得过）一轮只做一次，放在 Xcode 最新的这一份。
IPAD = {"name": "iPad", "host": "macos-26", "family": "iPad", "runtime": "26.5", "device_build": True}


def gh(*args):
    return subprocess.run(["gh", *args], check=True, text=True, stdout=subprocess.PIPE).stdout


def api(path):
    return json.loads(gh("api", path))


def git(*args):
    return subprocess.run(["git", *args], check=True, text=True, stdout=subprocess.PIPE).stdout.strip()


# ---- 在 GitHub 上：这一轮排哪几份任务


def slots(value, attempt, now):
    """这一轮能用几台。

    >>> slots("3 1000", 1, 1060), slots("3 1000", 1, 1000 + FRESH), slots("3 1000", 2, 1060)
    (3, 1, 1)
    >>> slots("", 1, 0), slots("many 1000", 1, 1060), slots("9 1000", 1, 1060)
    (1, 1, 3)
    """
    try:
        count, seen = (int(part) for part in value.split())
    except ValueError:
        return 1
    return max(1, min(count, MOST)) if attempt == 1 and abs(now - seen) < FRESH else 1


def together(first, second):
    return first | second | {"name": f"{first['name']} + {second['name']}"}


def jobs(scope, count, draft=False, only=""):
    """排任务。slot 是机器编号，同一个编号全仓库同时只跑一份（checks.yml 的 concurrency），所以几轮加起来也不超过台数。

    >>> def show(*args, **options): print(", ".join(f"{job['name']}@{job['slot']}" for job in jobs(*args, **options)))
    >>> show("all", 1)
    ui + iPhone@0, core + iPad@0
    >>> show("all", 3)
    ui + iPhone@0, core@1, iPad@2
    >>> show("mac", 1); show("mac", 3)
    core@0, ui@0
    core@0, ui@1
    >>> show("all", 1, draft=True); show("all", 3, draft=True)
    mac@0
    core@0, ui@1
    >>> show("all", 1, only="iphone"); show("all", 3, only="mobile")
    iPhone@0
    iPhone@2, iPad@1
    >>> jobs("none", 3)
    []
    """
    if only:
        picked = {"iphone": [IPHONE], "ipad": [IPAD], "mobile": [IPHONE, IPAD], "ui": [UI]}[only]
    elif scope == "none":
        picked = []
    elif scope == "mac" or draft:
        # 只有 1 台时，草稿的两份 Mac 自检并在一台上跑：分开就要排两次队，忙的时候一次能排半小时。
        picked = [MAC] if draft and count == 1 else [CORE, UI]
    elif count == 1:
        picked = [together(UI, IPHONE), together(CORE, IPAD)]
    else:
        picked = [together(UI, IPHONE), CORE, IPAD]
    # 点名跑的从后面的编号用起，少和同时在跑的 PR 那一轮撞上。
    numbers = range(count - 1, -1, -1) if only else range(count)
    return [job | {"slot": numbers[index % count]} for index, job in enumerate(picked)]


def already_checked(commit, before):
    """刚合进 main 的内容，合并前是不是已经原样测过：PR 的分支包含合并前的 main，合并后一个字没多，check-all 也过了。"""
    # 不用 commits/<提交>/pulls：它对「合并提交」查不出是哪个 PR。
    closed = api(f"{REPO}/pulls?state=closed&base=main&sort=updated&direction=desc&per_page=50")
    pull = next((pull for pull in closed if pull["merge_commit_sha"] == commit), None)
    if pull is None:
        return False
    head = pull["head"]["sha"]
    git("fetch", "--quiet", "--no-tags", "origin", f"refs/pull/{pull['number']}/head")
    if git("rev-parse", f"{commit}^{{tree}}") != git("rev-parse", f"{head}^{{tree}}"):
        return False
    if subprocess.run(["git", "merge-base", "--is-ancestor", before, head]).returncode:
        return False
    checks = api(f"{REPO}/commits/{head}/check-runs?check_name=check-all&filter=latest")["check_runs"]
    return any(check["conclusion"] == "success" and check["app"]["slug"] == "github-actions" for check in checks)


def plan():
    event, only = os.environ["GITHUB_EVENT_NAME"], os.environ["ONLY"]
    scope, draft = os.environ["SCOPE"] or "all", os.environ["DRAFT"] == "true"
    if event == "push" and scope != "none":
        try:
            if already_checked(os.environ["GITHUB_SHA"], os.environ["BEFORE"]):
                scope = "none"
                print("合并前已经原样测过，不再跑", file=sys.stderr)
        except (subprocess.CalledProcessError, KeyError) as error:
            print(f"查不出合并前测没测过，照跑：{error}", file=sys.stderr)
    count = slots(os.environ["SLOTS"], int(os.environ["GITHUB_RUN_ATTEMPT"]), time.time())
    picked = jobs(scope, count, draft, only)
    # 只跑了一部分的不能叫 check-all：那是合并要求的检查，同一个提交上报了成功就能合。
    check = "partial checks" if draft or only else "check-all"
    print(f"最多 {count} 台：{'、'.join(job['name'] for job in picked) or '不用 macOS 机器'}（{check}）", file=sys.stderr)
    print(f"jobs={json.dumps(picked)}")
    print(f"check={check}")


# ---- 在本机：看 SkyCut 用没用机器，推、跑、等


def will_need_macs(run):
    """macOS 任务还没开出来的一轮，接着会不会要机器。读不到工作流文件就当会。"""
    path = run["path"].split("@")[0]
    file = subprocess.run(["gh", "api", "-H", "Accept: application/vnd.github.raw",
                           f"repos/{PRIORITY}/contents/{path}?ref={run['head_sha']}"], text=True, capture_output=True)
    return file.returncode != 0 or re.search(r"runs-on:.*macos", file.stdout) is not None


def priority_use():
    """SkyCut 在不在用 macOS 机器，有没有在排队等。"""
    busy = queued = False
    for state in ("in_progress", "queued", "waiting", "pending", "requested"):
        for run in api(f"repos/{PRIORITY}/actions/runs?status={state}&per_page=100")["workflow_runs"]:
            tasks = api(f"repos/{PRIORITY}/actions/runs/{run['id']}/jobs?per_page=100")["jobs"]
            macs = [task["status"] for task in tasks if any(label.startswith("macos") for label in task["labels"])]
            busy = busy or any(status != "completed" for status in macs) or (not macs and will_need_macs(run))
            queued = queued or "queued" in macs
    return busy, queued


def set_slots(count):
    gh("variable", "set", "MACOS_SLOTS", "--body", f"{count} {int(time.time())}")


def look():
    busy, _ = priority_use()
    set_slots(1 if busy else MOST)
    print(f"SkyCut {'在用 macOS 机器，这一轮只占 1 台' if busy else f'没在用，这一轮最多 {MOST} 台'}", flush=True)


def find_run(event, since):
    commit = git("rev-parse", "HEAD")
    for _ in range(30):
        runs = api(f"{REPO}/actions/workflows/checks.yml/runs?head_sha={commit}&event={event}&per_page=20")["workflow_runs"]
        fresh = [run["id"] for run in runs if datetime.fromisoformat(run["created_at"]).timestamp() >= since - 60]
        if fresh:
            return fresh[0]
        time.sleep(4)
    sys.exit("没等到这一轮开跑，去 Actions 页面看看")


def push():
    branch, since = git("branch", "--show-current"), time.time()
    look()
    subprocess.run(["git", "push", "-u", "origin", "HEAD"], check=True)
    if not json.loads(gh("pr", "list", "--head", branch, "--state", "open", "--json", "number")):
        sys.exit("推上去了。这个分支还没有 PR，不会跑 CI")
    watch(find_run("pull_request", since))


def run_only(only):
    branch, since = git("branch", "--show-current"), time.time()
    if api(f"{REPO}/commits/{branch}")["sha"] != git("rev-parse", "HEAD"):
        sys.exit("GitHub 上的分支和本机不一样，先推上去")
    look()
    gh("workflow", "run", "checks.yml", "--ref", branch, "-f", f"only={only}")
    watch(find_run("workflow_dispatch", since))


def give_way(run, tasks):
    """SkyCut 开始排队等机器，我们占着不止 1 台、又刚开跑：取消，改成 1 台重来（重跑一律按 1 台）。"""
    macs = [task for task in tasks if task["status"] == "in_progress" and task["labels"][0].startswith("macos")]
    age = time.time() - datetime.fromisoformat(run["run_started_at"]).timestamp()
    if len(macs) < 2 or age > GIVE_WAY or not priority_use()[1]:
        return
    print("SkyCut 在排队等机器：取消这一轮，改成 1 台重跑", flush=True)
    set_slots(1)
    gh("run", "cancel", str(run["id"]))
    while api(f"{REPO}/actions/runs/{run['id']}")["status"] != "completed":
        time.sleep(5)
    gh("run", "rerun", str(run["id"]))
    time.sleep(10)


def watch(run_id):
    shown, misses = None, 0
    while True:
        try:
            run = api(f"{REPO}/actions/runs/{run_id}")
            tasks = api(f"{REPO}/actions/runs/{run_id}/jobs?per_page=100")["jobs"]
            state = "，".join(f"{task['name']} {task['conclusion'] or task['status']}" for task in tasks)
            if state != shown:
                print(time.strftime("%H:%M"), state, flush=True)
                shown = state
            if run["status"] == "completed":
                break
            give_way(run, tasks)
            misses = 0
        except subprocess.CalledProcessError:
            # 断网、GitHub 偶尔出错：接着等，连着十分钟都不行才算了。
            misses += 1
            if misses == 20:
                raise
        time.sleep(30)
    report(run, tasks)
    sys.exit(0 if run["conclusion"] == "success" else 1)


def report(run, tasks):
    """每份任务一行，后面跟着重跑才过这类警告；没过的再列出失败的那几行。"""
    failures = re.compile(r"FAIL \[|: error: |##\[error\]|✗")
    for task in tasks:
        start, end = (datetime.fromisoformat(task[key]) for key in ("started_at", "completed_at"))
        print(f"\n{task['name']}：{task['conclusion']}，{(end - start).total_seconds() / 60:.0f} 分钟")
        for note in api(f"{REPO}/check-runs/{task['id']}/annotations"):
            if note["annotation_level"] == "warning":
                print(f"  ! {note['title'] or ''} {note['message']}")
        if task["conclusion"] in ("success", "skipped"):
            continue
        # 日志里有终端转义字符，gh 默认不肯输出。
        log = gh("api", "--allow-escape-sequences", f"{REPO}/actions/jobs/{task['id']}/logs")
        lines = [line.split(" ", 1)[-1].strip() for line in log.splitlines() if failures.search(line)]
        for line in list(dict.fromkeys(lines))[:40]:
            print("  " + line[:300])
    if run["conclusion"] != "success" and any("SkyFolio-Mobile" in item["name"] for item in
                                               api(f"{REPO}/actions/runs/{run['id']}/artifacts")["artifacts"]):
        folder = os.path.join(tempfile.gettempdir(), f"skyfolio-ci-{run['id']}-{run['run_attempt']}")
        if not os.path.exists(folder):
            gh("run", "download", str(run["id"]), "-D", folder)
        print(f"\n移动端的截图和日志：{folder}")


def main():
    command, *rest = sys.argv[1:] or ["help"]
    if command == "plan":
        plan()
    elif command == "push" and not rest:
        push()
    elif command == "run" and rest in (["iphone"], ["ipad"], ["mobile"], ["ui"]):
        run_only(rest[0])
    elif command == "slots" and not rest:
        look()
    elif command == "watch" and len(rest) <= 1:
        watch(rest[0] if rest else find_latest())
    else:
        sys.exit(__doc__)


def find_latest():
    commit = git("rev-parse", "HEAD")
    runs = api(f"{REPO}/actions/workflows/checks.yml/runs?head_sha={commit}&per_page=1")["workflow_runs"]
    return runs[0]["id"] if runs else sys.exit("当前提交还没有跑过 CI")


if __name__ == "__main__":
    main()
