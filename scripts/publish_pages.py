#!/usr/bin/env python3
"""把签名 IPA 发布到仓库的 gh-pages 分支（GitHub Pages），替代已下线的 ipa.xiaokaig.top。

每次发布都把 gh-pages 覆盖成单提交（orphan + force push），避免历史里堆积几十个 50MB 的包。
生成/更新的文件：
  HLSDownloader.ipa  当前最新签名包
  manifest.plist     OTA 安装清单
  latest.json        App 检查更新用（version/build/commit/releaseNotes/ipa/manifest/otaUrl/publishedAt）
  index.html         安装页（Safari 打开点按钮安装）
  .nojekyll          关闭 Jekyll，避免处理二进制大文件
"""
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.parse
import zipfile
from pathlib import Path


def env(name: str, default: str = "") -> str:
    return os.environ.get(name, default).strip()


IPA = Path(os.environ["IPA_PATH"])
VERSION = env("APP_VERSION")
BUILD = env("APP_BUILD")
COMMIT = env("GITHUB_SHA").lower()
REPO = env("GITHUB_REPOSITORY")
TOKEN = os.environ["GH_TOKEN"]
BUNDLE_ID = env("APP_BUNDLE_ID")
OUT = Path(os.environ["GITHUB_OUTPUT"])

notes_file = env("RELEASE_NOTES_FILE")
if notes_file and Path(notes_file).is_file():
    NOTES = Path(notes_file).read_text(encoding="utf-8").strip()[:500]
else:
    NOTES = env("RELEASE_NOTES", "")[:500]

owner, repo_name = REPO.split("/", 1)
BASE = f"https://{owner.lower()}.github.io/{repo_name}"
MANIFEST_URL = f"{BASE}/manifest.plist"
IPA_URL = f"{BASE}/HLSDownloader.ipa"
OTA_URL = "itms-services://?action=download-manifest&url=" + urllib.parse.quote(MANIFEST_URL, safe="")

if not IPA.is_file():
    raise SystemExit(f"IPA not found: {IPA}")


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


with zipfile.ZipFile(IPA) as archive:
    plist_name = next(n for n in archive.namelist() if n.endswith(".app/Info.plist"))
    info = plistlib.loads(archive.read(plist_name))

if str(info.get("CFBundleVersion", "")) != BUILD:
    raise SystemExit(f"IPA build {info.get('CFBundleVersion')} != {BUILD}")
if str(info.get("CFBundleShortVersionString", "")) != VERSION:
    raise SystemExit(f"IPA version {info.get('CFBundleShortVersionString')} != {VERSION}")
if str(info.get("CFBundleIdentifier", "")) != BUNDLE_ID:
    raise SystemExit(f"IPA bundle {info.get('CFBundleIdentifier')} != {BUNDLE_ID}")
if str(info.get("InternalGitCommit", "")).lower() != COMMIT:
    raise SystemExit(f"IPA commit {info.get('InternalGitCommit')} != {COMMIT}")

size = IPA.stat().st_size
sha = sha256_of(IPA)
published_at = time.strftime("%Y-%m-%dT%H:%M:%S+00:00", time.gmtime())

manifest = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>items</key>
\t<array>
\t\t<dict>
\t\t\t<key>assets</key>
\t\t\t<array>
\t\t\t\t<dict>
\t\t\t\t\t<key>kind</key>
\t\t\t\t\t<string>software-package</string>
\t\t\t\t\t<key>url</key>
\t\t\t\t\t<string>{IPA_URL}</string>
\t\t\t\t</dict>
\t\t\t</array>
\t\t\t<key>metadata</key>
\t\t\t<dict>
\t\t\t\t<key>bundle-identifier</key>
\t\t\t\t<string>{BUNDLE_ID}</string>
\t\t\t\t<key>bundle-version</key>
\t\t\t\t<string>{VERSION}</string>
\t\t\t\t<key>kind</key>
\t\t\t\t<string>software</string>
\t\t\t\t<key>title</key>
\t\t\t\t<string>iOS-HLS-Downloader</string>
\t\t\t</dict>
\t\t</dict>
\t</array>
</dict>
</plist>
"""

latest = {
    "version": VERSION,
    "build": int(BUILD),
    "commit": COMMIT,
    "releaseNotes": NOTES,
    "ipa": IPA_URL,
    "manifest": MANIFEST_URL,
    "otaUrl": OTA_URL,
    "publishedAt": published_at,
}

index = f"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>iOS-HLS-Downloader 安装</title>
<style>body{{font-family:-apple-system,sans-serif;max-width:420px;margin:48px auto;padding:0 20px;text-align:center;color:#222}}
a.btn{{display:inline-block;margin:24px 0;padding:14px 36px;border-radius:24px;background:#0071e3;color:#fff;text-decoration:none;font-size:18px}}
p.small{{color:#888;font-size:13px}}</style></head>
<body>
<h2>iOS-HLS-Downloader</h2>
<p>版本 {VERSION}（build {BUILD}）</p>
<a class="btn" href="{OTA_URL}">点击安装</a>
<p class="small">请在 iPhone 的 Safari 中打开本页并点击安装。如无法安装，可点<a href="{BASE}/latest.json">最新版本信息</a>查看直链。</p>
</body></html>
"""

work = Path(tempfile.mkdtemp(prefix="hls-pages-"))
try:
    env_git = os.environ.copy()
    env_git.update({
        "GIT_AUTHOR_NAME": "github-actions",
        "GIT_AUTHOR_EMAIL": "github-actions@users.noreply.github.com",
        "GIT_COMMITTER_NAME": "github-actions",
        "GIT_COMMITTER_EMAIL": "github-actions@users.noreply.github.com",
    })

    def git_run(*args: str, cwd: Path = work) -> None:
        subprocess.run(["git", *args], cwd=cwd, check=True, env=env_git)

    remote = f"https://x-access-token:{TOKEN}@github.com/{REPO}.git"
    git_run("clone", "--quiet", "--depth", "1", "--branch", "gh-pages", remote, "site")
    site = work / "site"
    for child in site.iterdir():
        if child.name == ".git":
            continue
        if child.is_dir():
            shutil.rmtree(child)
        else:
            child.unlink()
    shutil.copyfile(IPA, site / "HLSDownloader.ipa")
    (site / "manifest.plist").write_text(manifest, encoding="utf-8")
    (site / "latest.json").write_text(json.dumps(latest, ensure_ascii=False, indent=2), encoding="utf-8")
    (site / "index.html").write_text(index, encoding="utf-8")
    (site / ".nojekyll").write_text("", encoding="utf-8")

    git_run("checkout", "--quiet", "--orphan", f"ota-{BUILD}", cwd=site)
    git_run("add", "-A", cwd=site)
    git_run("commit", "--quiet", "-m", f"OTA build {BUILD} (commit {COMMIT[:7]})", cwd=site)
    git_run("push", "--quiet", "--force", "origin", "HEAD:gh-pages", cwd=site)
finally:
    shutil.rmtree(work, ignore_errors=True)

with OUT.open("a", encoding="utf-8") as handle:
    handle.write("published=true\n")
    handle.write(f"latest_build={BUILD}\n")
    handle.write(f"latest_version={VERSION}\n")
    handle.write(f"latest_commit={COMMIT}\n")
    handle.write(f"ota_url={OTA_URL}\n")
    handle.write(f"manifest_url={MANIFEST_URL}\n")
    handle.write(f"ipa_url={IPA_URL}\n")
    handle.write(f"size={size}\n")
    handle.write(f"sha256={sha}\n")

print(f"published build={BUILD} version={VERSION} commit={COMMIT[:7]} size={size} sha256={sha}")
print(f"ota={OTA_URL}")