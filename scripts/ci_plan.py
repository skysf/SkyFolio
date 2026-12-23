#!/usr/bin/env python3
"""在 GitHub 上排任务：这一轮跑哪几份、最多占几台 macOS（checks.yml 的 plan 用，规矩见 docs/development.md「CI 怎么跑」）。

台数看仓库变量 MACOS_SLOTS，由本机的 scripts/ci.py 在开跑之前写：SkyFolio 的 CI 看不到别的仓库，不知道 SkyCut 用没用机器。
没写、写了超过五分钟、重跑的，都按 1 台。
"""
import json
import os
import subprocess
import sys
import time

REPO = "repos/{owner}/{repo}"  # gh 会换成当前仓库
CHECKS = f"{REPO}/actions/workflows/checks.yml/runs"
MOST = 3            # SkyCut 没在用时最多几台
FRESH = 5 * 60      # MACOS_SLOTS 多少秒以内写的才算数

CORE = {"name": "core", "host": "macos-26", "mac": "core", "cache": ".build"}
UI = {"name": "ui", "host": "macos-15", "mac": "ui", "cache": ".build/ui-checks"}
# 两份并成一份时放在 macOS 15：作者的电脑是 26，只有 15 上才有的问题本机发现不了。
MAC = {"name": "mac", "host": "macos-15", "mac": "all", "cache": ".build"}
IPHONE = {"name": "iPhone", "host": "macos-15", "family": "iPhone", "runtime": "18.6"}
# 编真机版（不签名，只看编不编得过）一轮只做一次，放在 Xcode 最新的这一份。
IPAD = {"name": "iPad", "host": "macos-26", "family": "iPad", "runtime": "26.5", "device_build": True}
# PDF 那组用例占移动端一轮的三分之一，能单独跑：改 PDF 时只点名跑它，机器多时 iPad 分成两份。
IPHONE_PDF = IPHONE | {"name": "iPhone PDF", "tests": "pdf"}
IPAD_PDF = IPAD | {"name": "iPad PDF", "tests": "pdf", "device_build": False}
IPAD_REST = IPAD | {"tests": "rest"}
NAMED = {"iphone": [IPHONE], "ipad": [IPAD], "mobile": [IPHONE, IPAD], "ui": [UI],
         "iphone-pdf": [IPHONE_PDF], "ipad-pdf": [IPAD_PDF]}


def gh(*args):
    return subprocess.run(["gh", *args], check=True, text=True, stdout=subprocess.PIPE).stdout


def api(path):
    return json.loads(gh("api", path))


def git(*args):
    return subprocess.run(["git", *args], check=True, text=True, stdout=subprocess.PIPE).stdout.strip()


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
    ui + iPhone@0, core + iPad PDF@1, iPad@2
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
        picked = NAMED[only]
    elif scope == "none":
        picked = []
    elif scope == "mac" or draft:
        # 只有 1 台时，草稿的两份 Mac 自检并在一台上跑：分开就要排两次队，忙的时候一次能排半小时。
        picked = [MAC] if draft and count == 1 else [CORE, UI]
    elif count == 1:
        picked = [together(UI, IPHONE), together(CORE, IPAD)]
    else:
        picked = [together(UI, IPHONE), together(CORE, IPAD_PDF), IPAD_REST]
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
    # 只认这个分支最后那一轮：同一个提交上可能还有更早的、点名跑的、别的 PR 的结果。
    runs = [run for run in api(f"{CHECKS}?head_sha={head}&event=pull_request&per_page=50")["workflow_runs"]
            if run["head_branch"] == pull["head"]["ref"]]
    last = max(runs, key=lambda run: run["id"], default=None)
    if last is None or last["conclusion"] != "success":
        return False
    tasks = api(f"{REPO}/actions/runs/{last['id']}/jobs?per_page=100")["jobs"]
    return any(task["name"] == "check-all" and task["conclusion"] == "success" for task in tasks)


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


if __name__ == "__main__":
    plan()
