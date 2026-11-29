#!/usr/bin/env python3
import base64
import json
import os
import plistlib
import re
import sys
import time
import socket
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from xml.etree import ElementTree as ET

BASE = os.environ.get("ALIST_BASE_URL", "https://alist.xiaokaig.top").rstrip("/")
TOKEN = os.environ["ALIST_TOKEN"]
ROOT = "/iOS-HLS-Downloader"
VERSION = os.environ["APP_VERSION"]
BUILD = int(os.environ["APP_BUILD"])
IPA = Path(os.environ["IPA_PATH"])
BUNDLE_ID = "app.giraffe8913.agate4338"
TITLE = "HLS 下载器"
NOTES = os.environ.get("RELEASE_NOTES", "修复去广告误拦截、下载空文件和播放器控制栏问题；新增 App 内检查更新。")
OUT = Path(os.environ["GITHUB_OUTPUT"])

def open_with_retry(request, timeout, attempts=5):
    """Retry transient DNS/network failures from hosted CI runners."""
    for attempt in range(attempts):
        try:
            return urllib.request.urlopen(request, timeout=timeout)
        except urllib.error.URLError as exc:
            reason = getattr(exc, "reason", None)
            transient = isinstance(reason, (socket.gaierror, TimeoutError, ConnectionError, OSError))
            if not transient or attempt == attempts - 1:
                raise
            delay = min(2 ** attempt, 16)
            print(f"Temporary network/DNS failure ({exc}); retrying in {delay}s ({attempt + 1}/{attempts - 1})", file=sys.stderr)
            time.sleep(delay)

def api(path, payload=None, method="POST", data=None, headers=None):
    body = json.dumps(payload).encode() if payload is not None else data
    req_headers = {
        "Authorization": TOKEN,
        "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    }
    if payload is not None:
        req_headers["Content-Type"] = "application/json"
    if headers:
        req_headers.update(headers)
    req = urllib.request.Request(BASE + "/api/" + path, data=body, headers=req_headers, method=method)
    try:
        with open_with_retry(req, timeout=180) as response:
            raw = response.read()
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"AList API {path} HTTP {exc.code}: {exc.read()[:500]!r}") from exc
    try:
        result = json.loads(raw)
    except Exception as exc:
        raise RuntimeError(f"AList API {path} returned non-JSON response") from exc
    if result.get("code", 200) not in (0, 200):
        raise RuntimeError(f"AList API {path} failed: {result}")
    return result

def mkdir(path):
    try:
        api("fs/mkdir", {"path": path})
    except Exception as exc:
        # Existing directories are acceptable; confirm via listing before continuing.
        if "exist" not in str(exc).lower() and "already" not in str(exc).lower():
            raise

def upload(path, file_path):
    payload = Path(file_path).read_bytes()
    req = urllib.request.Request(
        BASE + "/api/fs/put",
        data=payload,
        headers={
            "Authorization": TOKEN,
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            "File-Path": urllib.parse.quote(path, safe="/"),
            "As-Task": "false",
            "Content-Type": "application/octet-stream",
        },
        method="PUT",
    )
    try:
        with open_with_retry(req, timeout=600) as response:
            body = response.read()
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"AList upload {path} HTTP {exc.code}: {exc.read()[:500]!r}") from exc
    result = json.loads(body or b"{}")
    if result.get("code", 200) not in (0, 200):
        raise RuntimeError(f"AList upload {path} failed: {result}")

def raw_url(path):
    result = api("fs/get", {"path": path, "password": ""})
    value = (result.get("data") or {}).get("raw_url")
    if not value or not value.startswith("https://"):
        raise RuntimeError(f"AList did not return a public HTTPS raw_url for {path}")
    return value

if not IPA.is_file() or IPA.stat().st_size < 1_000_000:
    raise RuntimeError("IPA is missing or unexpectedly small")

version_dir = f"{ROOT}/versions/{VERSION}-{BUILD}"
mkdir(ROOT)
mkdir(f"{ROOT}/versions")
mkdir(version_dir)

ipa_path = f"{version_dir}/HLSDownloader.ipa"
manifest_path = f"{version_dir}/manifest.plist"
upload(ipa_path, IPA)
ipa_raw = raw_url(ipa_path)

# AList's /i/ OTA endpoint encodes encodeURIComponent(raw_url) + "/" + basename.
encoded = urllib.parse.quote(ipa_raw, safe="") + "/HLSDownloader.ipa"
token = base64.b64encode(encoded.encode()).decode()
ota_url = f"itms-services://?action=download-manifest&url={BASE}/i/{token}.plist"

manifest = {
    "items": [{
        "assets": [{"kind": "software-package", "url": ipa_raw}],
        "metadata": {
            "bundle-identifier": BUNDLE_ID,
            "bundle-version": str(BUILD),
            "kind": "software",
            "title": TITLE,
        },
    }]
}
manifest_file = Path("build/manifest.plist")
manifest_file.parent.mkdir(parents=True, exist_ok=True)
manifest_file.write_bytes(plistlib.dumps(manifest, fmt=plistlib.FMT_XML))
upload(manifest_path, manifest_file)
manifest_raw = raw_url(manifest_path)

latest = {
    "version": VERSION,
    "build": BUILD,
    "releaseNotes": NOTES,
    "ipa": ipa_raw,
    "manifest": manifest_raw,
    "otaUrl": ota_url,
    "publishedAt": datetime.now(timezone.utc).isoformat(),
}
latest_file = Path("build/latest.json")
latest_file.write_text(json.dumps(latest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

# Publish latest only after the IPA and manifest uploads and HTTPS raw URL checks pass.
upload(f"{ROOT}/latest.json", latest_file)

# Keep the two newest version folders. Cleanup is best-effort and never rolls back publication.
try:
    listing = api("fs/list", {"path": f"{ROOT}/versions", "password": "", "page": 1, "per_page": 100, "refresh": True})
    entries = (listing.get("data") or {}).get("content") or []
    dirs = [e.get("name", "") for e in entries if e.get("is_dir") and re.fullmatch(r"\\d+\\.\\d+\\.\\d+-\\d+", e.get("name", ""))]
    dirs.sort(key=lambda name: int(name.rsplit("-", 1)[-1]), reverse=True)
    for name in dirs[2:]:
        try:
            api("fs/remove", {"dir": f"{ROOT}/versions", "names": [name]})
        except Exception as cleanup_error:
            print(f"WARNING: could not remove old version {name}: {cleanup_error}", file=sys.stderr)
except Exception as cleanup_error:
    print(f"WARNING: version retention cleanup skipped: {cleanup_error}", file=sys.stderr)

with OUT.open("a", encoding="utf-8") as handle:
    handle.write(f"ota_url={ota_url}\n")
    handle.write(f"latest_url={BASE}/d/iOS-HLS-Downloader/latest.json\n")
print(f"Published {VERSION} ({BUILD})")
print(f"OTA={ota_url}")
