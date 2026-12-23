#!/usr/bin/env python3
"""在本机推代码、点名跑 CI、等结果（规矩见 docs/development.md「CI 怎么跑」）。在分支上用，gh 要登录好，放后台跑。

  scripts/ci.py push             推当前分支，等 PR 那一轮跑完
  scripts/ci.py ready            把草稿 PR 转成正式，等全套跑完
  scripts/ci.py run iphone       只跑一份：iphone、ipad、mobile（两台都跑）；iphone-pdf、ipad-pdf 只跑 PDF 那组；
                                 ui 是 macOS 15 上的界面自检
  scripts/ci.py watch [run id]   接着等；不给就是当前提交最近的一轮

机器优先给 SkyCut（作者 2026-12-24 定）：一个账号同时最多 5 台 macOS，所有项目共用。SkyCut 在用时 SkyFolio 只占 1 台，
它没在用时最多 3 台。每次开跑之前看一眼，写进仓库变量 MACOS_SLOTS，GitHub 上由 scripts/ci_plan.py 照着排。
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime

from ci_plan import CHECKS, MOST, NAMED, REPO, api, gh, git

PRIORITY = "repos/skysf/SkyCut"
GIVE_WAY = 10 * 60  # 开跑多少秒以内才让机器：再往后很快就跑完，取消重来反而占得更久


def active(repo):
    """还没跑完的几轮。一次取回来再筛：按状态分几次查，正好在两次之间换了状态的会漏掉。"""
    return [run for run in api(f"{repo}/actions/runs?per_page=100")["workflow_runs"] if run["status"] != "completed"]


def on_macs(repo, run):
    tasks = api(f"{repo}/actions/runs/{run['id']}/jobs?per_page=100")["jobs"]
    return [task for task in tasks if any(label.startswith("macos") for label in task["labels"])]


def will_need_macs(run):
    """macOS 任务还没开出来的一轮，接着会不会要机器。读不到工作流文件就当会。"""
    path = run["path"].split("@")[0]
    file = subprocess.run(["gh", "api", "-H", "Accept: application/vnd.github.raw",
                           f"{PRIORITY}/contents/{path}?ref={run['head_sha']}"], text=True, capture_output=True)
    return file.returncode != 0 or any("macos-" in line.split("#")[0] for line in file.stdout.splitlines())


def priority_use():
    """SkyCut 在不在用 macOS 机器，有没有在排队等。"""
    busy = queued = False
    for run in active(PRIORITY):
        macs = [task["status"] for task in on_macs(PRIORITY, run)]
        busy = busy or any(status != "completed" for status in macs) or (not macs and will_need_macs(run))
        queued = queued or "queued" in macs
    return busy, queued


def look():
    busy, _ = priority_use()
    count = 1 if busy else MOST
    gh("variable", "set", "MACOS_SLOTS", "--body", f"{count} {int(time.time())}")
    print(f"SkyCut {'在用 macOS 机器，这一轮只占 1 台' if busy else f'没在用，这一轮最多 {MOST} 台'}", flush=True)


def pull_request_runs(commit, branch):
    """这个分支的 PR 在这个提交上跑过的几轮。同一个提交可以挂在两个分支、两个 PR 上，不能只认提交。"""
    runs = api(f"{CHECKS}?head_sha={commit}&event=pull_request&per_page=50")["workflow_runs"]
    return [run["id"] for run in runs if run["head_branch"] == branch]


def here():
    return git("rev-parse", "HEAD"), git("branch", "--show-current")


def watch_new(known):
    """等刚触发的那一轮出现。known 是触发之前就有的，不能认错。"""
    for _ in range(30):
        fresh = [run for run in pull_request_runs(*here()) if run not in known]
        if fresh:
            watch(max(fresh))
        time.sleep(4)
    sys.exit("没等到这一轮开跑，去 Actions 页面看看")


def push():
    known = pull_request_runs(*here())
    if known:
        sys.exit("这个提交已经跑过了，用 watch 看结果")
    look()
    subprocess.run(["git", "push", "-u", "origin", "HEAD"], check=True)
    if not json.loads(gh("pr", "list", "--head", here()[1], "--state", "open", "--json", "number")):
        sys.exit("推上去了。这个分支还没有 PR，不会跑 CI")
    watch_new(known)


def ready():
    known = pull_request_runs(*here())
    look()
    gh("pr", "ready")
    watch_new(known)


def run_only(only):
    commit, branch = here()
    if api(f"{REPO}/commits/{branch}")["sha"] != commit:
        sys.exit("GitHub 上的分支和本机不一样，先推上去")
    look()
    started = gh("workflow", "run", "checks.yml", "--ref", branch, "-f", f"only={only}")
    watch(int(re.search(r"/runs/(\d+)", started)[1]))


def crowding(tasks):
    """SkyCut 在排队等机器，我们几轮加起来占着不止 1 台，而手上这一轮刚开跑不久。"""
    started = [datetime.fromisoformat(task["started_at"]).timestamp() for task in tasks
               if task["status"] == "in_progress" and task["labels"][0].startswith("macos")]
    if not started or time.time() - min(started) > GIVE_WAY:
        return False
    ours = [task for run in active(REPO) for task in on_macs(REPO, run) if task["status"] == "in_progress"]
    return len(ours) > 1 and priority_use()[1]


def superseded(run):
    """已经有更新的一轮（推了新提交，或者草稿转成了正式）：旧的不用救了，重跑反而会取消新的。别人仓库来的 PR 也不管。"""
    if run["head_repository"]["id"] != run["repository"]["id"]:
        return True
    if run["event"] == "pull_request" and max(pull_request_runs(run["head_sha"], run["head_branch"])) > run["id"]:
        return True
    return api(f"{REPO}/commits/{run['head_branch']}")["sha"] != run["head_sha"]


def notes(task):
    return api(f"{REPO}/check-runs/{task['id']}/annotations")


def without_machine(tasks):
    """有没有任务等太久、一直没分到机器，被 GitHub 取消了。"""
    return any("was not acquired by Runner" in note["message"]
               for task in tasks if task["conclusion"] == "cancelled" for note in notes(task))


def watch(run_id):
    """等到跑完。让机器、没分到机器的重跑都在这里接着做，中间断网也不会丢下半截。"""
    shown, misses, giving_way, attempt = None, 0, False, 0
    while True:
        try:
            run = api(f"{REPO}/actions/runs/{run_id}")
            tasks = api(f"{REPO}/actions/runs/{run_id}/jobs?per_page=100")["jobs"]
            state = "，".join(f"{task['name']} {task['conclusion'] or task['status']}" for task in tasks)
            if run["run_attempt"] > attempt:
                # 换到新的一次了。也管重跑其实成了、回话却断在半路的情形：不能等它跑完又重跑一遍。
                attempt, giving_way = run["run_attempt"], False
            if run["run_attempt"] < attempt:
                pass  # 刚叫它重跑，GitHub 还没换过来
            elif run["status"] == "completed":
                redo = [] if giving_way else ["--failed"]
                if run["conclusion"] == "success" or not (giving_way or without_machine(tasks)) or superseded(run):
                    break
                print("改成 1 台重跑" if giving_way else "有任务一直没分到机器，重跑这几份", flush=True)
                gh("run", "rerun", str(run_id), *redo)
                attempt, giving_way = attempt + 1, False
            elif giving_way or crowding(tasks):
                if not giving_way:
                    print("SkyCut 在排队等机器，先取消这一轮", flush=True)
                # 先记下再取消。请求断在半路的话，下一圈还没停就再发一次。
                giving_way = True
                gh("run", "cancel", str(run_id))
            if state != shown:
                print(time.strftime("%H:%M"), clean(state), flush=True)
                shown = state
            misses = 0
        except subprocess.CalledProcessError:
            # 断网、GitHub 偶尔出错：接着等，连着十分钟都不行才算了。
            misses += 1
            if misses == 20:
                raise
        time.sleep(30)
    report(run, tasks)
    sys.exit(0 if run["conclusion"] == "success" else 1)


def clean(text):
    r"""日志是别人的 PR 也能写进去的东西，去掉控制字符，免得改写终端。

    >>> clean("a\x1b[31mb")
    'a[31mb'
    """
    return re.sub(r"[\x00-\x08\x0a-\x1f\x7f-\x9f]", "", text)


def report(run, tasks):
    """每份任务一行，后面跟着重跑才过这类警告；没过的再列出失败的那几行。"""
    failures = re.compile(r"FAIL \[|: error: |##\[error\]|✗")
    for task in tasks:
        start, end = (datetime.fromisoformat(task[key]) if task[key] else None for key in ("started_at", "completed_at"))
        minutes = f"，{(end - start).total_seconds() / 60:.0f} 分钟" if start and end else ""
        print(f"\n{clean(task['name'])}：{task['conclusion']}{minutes}")
        for note in notes(task):
            if note["annotation_level"] == "warning":
                print(clean(f"  ! {note['title'] or ''} {note['message']}"))
        if task["conclusion"] in ("success", "skipped"):
            continue
        try:
            # 日志里有终端转义字符，gh 默认不肯输出。
            log = gh("api", "--allow-escape-sequences", f"{REPO}/actions/jobs/{task['id']}/logs")
        except subprocess.CalledProcessError:
            print("  没有日志")
            continue
        lines = [clean(line.split(" ", 1)[-1]).strip() for line in log.splitlines() if failures.search(line)]
        for line in list(dict.fromkeys(lines))[:40]:
            print("  " + line[:300])
    if run["conclusion"] != "success" and any(item["name"].startswith("SkyFolio-Mobile") for item in
                                               api(f"{REPO}/actions/runs/{run['id']}/artifacts")["artifacts"]):
        folder = os.path.join(tempfile.gettempdir(), f"skyfolio-ci-{run['id']}-{run['run_attempt']}")
        if not os.path.exists(folder):
            gh("run", "download", str(run["id"]), "-D", folder)
        print(f"\n移动端的截图和日志：{folder}")


def main():
    command, *rest = sys.argv[1:] or ["help"]
    if command == "push" and not rest:
        push()
    elif command == "ready" and not rest:
        ready()
    elif command == "run" and len(rest) == 1 and rest[0] in NAMED:
        run_only(rest[0])
    elif command == "watch" and len(rest) <= 1:
        if not rest:
            runs = api(f"{CHECKS}?head_sha={git('rev-parse', 'HEAD')}&per_page=1")["workflow_runs"]
            rest = [runs[0]["id"]] if runs else sys.exit("当前提交还没有跑过 CI")
        watch(int(rest[0]))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
