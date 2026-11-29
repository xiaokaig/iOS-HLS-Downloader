#!/usr/bin/env python3
"""生成当前构建的发布说明。

基线来源（按优先级）：
1. 已发布 latest.json 的 build 号 → 通过 GitHub REST API 找到该次运行的 head_sha；
2. latest.json 的 publishedAt → `git log --since`；
3. 最近一次提交。

只读取 GitHub Actions 自带的只读令牌（GITHUB_TOKEN）与本地 git 历史，
不依赖 Debian 接收端，也不写入任何远端状态。

输出：stdout 为发布说明（纯文本），诊断信息写 stderr。
"""
import json
import os
import subprocess
import sys
import time
import urllib.parse
import urllib.request

MANIFEST_URL = os.environ.get("BASE_MANIFEST_URL", "").strip()
TOKEN = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
REPO = os.environ.get("GITHUB_REPOSITORY", "")
HEAD = os.environ.get("GITHUB_SHA", "HEAD")
MAX_LINES = 8
MAX_CHARS = 460


def log(message):
    print(message, file=sys.stderr)


def fetch_manifest():
    if not MANIFEST_URL:
        return None
    parts = urllib.parse.urlsplit(MANIFEST_URL)
    query = urllib.parse.parse_qsl(parts.query, keep_blank_values=True)
    query.append(("_", str(int(time.time()))))
    url = urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path,
                                   urllib.parse.urlencode(query), parts.fragment))
    for attempt in range(1, 5):
        try:
            req = urllib.request.Request(url, headers={
                "Accept": "application/json",
                "Cache-Control": "no-cache",
                "User-Agent": "hls-release-notes/1.0",
            })
            with urllib.request.urlopen(req, timeout=30) as response:
                data = json.loads(response.read().decode("utf-8"))
            if isinstance(data.get("build"), int):
                return data
            log("manifest has no integer build field")
            return None
        except Exception as exc:  # noqa: BLE001 - best effort only
            log("manifest fetch attempt %d failed: %s" % (attempt, exc))
            time.sleep(3)
    return None


def api_get(path):
    req = urllib.request.Request("https://api.github.com" + path, headers={
        "Accept": "application/vnd.github+json",
        "User-Agent": "hls-release-notes/1.0",
    })
    if TOKEN:
        req.add_header("Authorization", "Bearer " + TOKEN)
    with urllib.request.urlopen(req, timeout=30) as response:
        return json.loads(response.read().decode("utf-8"))


def run_sha_for_build(build):
    if not TOKEN or not REPO:
        log("no GitHub token or repository; skipping run lookup")
        return None
    # Scope the lookup to the release workflow: run_number is unique per workflow,
    # not repository-wide, so a repo-level listing could match an unrelated run.
    for page in range(1, 6):
        try:
            payload = api_get(
                "/repos/%s/actions/workflows/ios-build.yml/runs?per_page=100&page=%d"
                % (REPO, page))
        except Exception as exc:  # noqa: BLE001
            log("run lookup failed on page %d: %s" % (page, exc))
            return None
        runs = payload.get("workflow_runs") or []
        if not runs:
            break
        for run in runs:
            if run.get("run_number") == build and run.get("head_sha"):
                log("baseline run #%s -> %s (%s)" % (build, run["head_sha"][:12], run.get("conclusion")))
                return run["head_sha"]
    return None


def git(*args):
    return subprocess.run(["git"] + list(args), check=True, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout.strip()


def is_ancestor(base):
    if not base:
        return False
    result = subprocess.run(["git", "merge-base", "--is-ancestor", base, HEAD],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return result.returncode == 0


def commits_since(base):
    if base:
        output = git("log", "--no-merges", "--pretty=format:%s\t%h", "%s..%s" % (base, HEAD))
    else:
        output = ""
    return [line for line in output.splitlines() if line.strip()]


def collect_subjects(manifest):
    base = None
    if manifest:
        base = run_sha_for_build(manifest["build"])
        if base and not is_ancestor(base):
            log("baseline %s is not an ancestor of HEAD; ignoring" % base[:12])
            base = None
        if not base and manifest.get("publishedAt"):
            try:
                output = git("log", "--no-merges", "--since=%s" % manifest["publishedAt"],
                             "--pretty=format:%s\t%h", HEAD)
                rows = [line for line in output.splitlines() if line.strip()]
                log("time-based fallback since %s -> %d commit(s)" % (manifest["publishedAt"], len(rows)))
                return rows, None
            except Exception as exc:  # noqa: BLE001
                log("time-based fallback failed: %s" % exc)
    try:
        rows = commits_since(base)
        if not rows and not base:
            # No published baseline is available; showing the latest commit is more
            # useful than an empty note, even if it may repeat a previous release.
            rows = [git("log", "-1", "--no-merges", "--pretty=format:%s\t%h", HEAD)]
            rows = [row for row in rows if row.strip()]
        return rows, base
    except Exception as exc:  # noqa: BLE001
        log("git log failed: %s" % exc)
        return [], base


def format_notes(rows, base):
    if not rows:
        return "未发现上次发布后的新提交（可能为重新构建）。"

    bullets = []
    for row in reversed(rows):  # oldest first
        subject, _, short = row.partition("\t")
        subject = " ".join(subject.split())
        bullets.append("- %s (%s)" % (subject, short) if short else "- %s" % subject)

    total = len(bullets)
    if total > MAX_LINES:
        bullets = bullets[:MAX_LINES - 1]

    def compose(items):
        tail = ["- 其余 %d 条提交见运行记录" % (total - len(items))] if total > len(items) else []
        return "\n".join(items + tail)

    # Drop trailing bullets until the block, including the "remaining commits"
    # line, fits the character budget; the summary line is dropped last.
    while bullets and len(compose(bullets)) > MAX_CHARS:
        bullets.pop()

    text = compose(bullets)
    if len(text) > MAX_CHARS:
        text = text[:MAX_CHARS - 1].rstrip() + "…"
    return text


def main():
    manifest = fetch_manifest()
    if manifest:
        log("published build=%s version=%s at %s" % (manifest.get("build"),
                                                     manifest.get("version"),
                                                     manifest.get("publishedAt")))
    rows, base = collect_subjects(manifest)
    log("commits in range: %d (baseline=%s)" % (len(rows), (base or "none")[:12]))
    print(format_notes(rows, base))
    return 0


if __name__ == "__main__":
    sys.exit(main())
