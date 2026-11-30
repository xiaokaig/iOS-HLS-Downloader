#!/usr/bin/env python3
"""通过 Tailscale 把 IPA 分块推送到 Debian 上的 ipa-receiver（断点续传）。

环境变量：
  IPA_UPLOAD_BASE     接收服务地址，默认 http://100.122.31.99:8130
  IPA_UPLOAD_TOKEN    上传凭据（GitHub Secret，勿打印）
  IPA_PATH            构建产出的 IPA 路径
  APP_VERSION / APP_BUILD
  GITHUB_SHA          本次构建的提交，随登记请求写入接收端状态
  RELEASE_NOTES       发布说明（可选）
  RELEASE_NOTES_FILE  发布说明文件（优先于 RELEASE_NOTES）
  GITHUB_OUTPUT       输出 ota_url / latest_url 供后续步骤使用

行为要点：
- 真分块：8 MiB 一片，按服务端 offset 追加；中断后重新登记同一构建，服务端返回
  已接收偏移量，从断点继续（不是重传整个文件）。
- 校验：服务端在 complete 阶段核对总大小与 SHA-256。
- 发布：IPA 校验通过后才发布；发布失败可单独重试，无需重新编译。
- 不删除任何旧版本目录/文件；不含旧脚本里的 retention 清理逻辑。
"""
import hashlib
import json
import os
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

BASE = (os.environ.get("IPA_UPLOAD_BASE") or "http://100.122.31.99:8130").rstrip("/")
TOKEN = os.environ["IPA_UPLOAD_TOKEN"]
VERSION = os.environ["APP_VERSION"]
BUILD = int(os.environ["APP_BUILD"])
COMMIT = (os.environ.get("GITHUB_SHA") or "").strip().lower()
IPA = Path(os.environ["IPA_PATH"])
_notes_file = os.environ.get("RELEASE_NOTES_FILE")
if _notes_file and Path(_notes_file).is_file():
    NOTES = Path(_notes_file).read_text(encoding="utf-8").strip()[:500]
else:
    NOTES = os.environ.get("RELEASE_NOTES", "")[:500]
OUT = Path(os.environ["GITHUB_OUTPUT"])

CHUNK = 4 * 1024 * 1024
TIMEOUT = 30
# 连接进入黑洞时 send 也可能长时间不返回，统一给套接字一个硬超时兜底。
socket.setdefaulttimeout(TIMEOUT)


def request(method, path, body=None, headers=None, attempts=3):
    url = BASE + path
    last = None
    for attempt in range(attempts):
        req = urllib.request.Request(url, data=body, method=method)
        req.add_header("Authorization", "Bearer " + TOKEN)
        req.add_header("User-Agent", "publish-alist/2.0")
        for key, value in (headers or {}).items():
            req.add_header(key, value)
        try:
            with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
                raw = resp.read()
                return resp.status, json.loads(raw.decode() or "{}")
        except urllib.error.HTTPError as exc:
            payload = exc.read()
            try:
                parsed = json.loads(payload.decode() or "{}")
            except Exception:
                parsed = {"error": payload[:200].decode("utf-8", "replace")}
            # 4xx（鉴权/校验/偏移冲突）不重试，交给上层处理
            if 400 <= exc.code < 500:
                return exc.code, parsed
            last = "HTTP %d: %s" % (exc.code, parsed)
        except Exception as exc:
            last = "%s: %s" % (type(exc).__name__, exc)
        delay = min(2 ** attempt, 4)
        print("retry in %ds (%d/%d) after: %s" % (delay, attempt + 1, attempts, last),
              file=sys.stderr)
        time.sleep(delay)
    raise RuntimeError("giving up after %d attempts: %s" % (attempts, last))


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for block in iter(lambda: fh.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def upload_chunks(upload_id, received, size):
    while received < size:
        with open(IPA, "rb") as fh:
            fh.seek(received)
            chunk = fh.read(CHUNK)
        end = received + len(chunk) - 1
        status, payload = request(
            "PUT", "/v1/ipas/%s/chunk?offset=%d" % (upload_id, received), chunk,
            {"Content-Type": "application/octet-stream",
             "Content-Range": "bytes %d-%d/%d" % (received, end, size)})
        if status == 409:
            received = int(payload.get("received", 0))
            print("offset conflict, server at %d" % received)
            continue
        if status != 200 or not payload.get("ok"):
            raise RuntimeError("chunk failed: HTTP %s %s" % (status, payload))
        next_received = int(payload["received"])
        if next_received <= received or next_received > size:
            raise RuntimeError(
                "receiver returned invalid upload offset: %d (previous %d, total %d)"
                % (next_received, received, size))
        received = next_received
        print("  %d/%d (%.1f%%)" % (received, size, 100.0 * received / size))
    return received


def main():
    if not IPA.is_file() or IPA.stat().st_size < 1_000_000:
        raise RuntimeError("IPA missing or unexpectedly small: %s" % IPA)
    if len(COMMIT) != 40 or any(c not in "0123456789abcdef" for c in COMMIT):
        raise RuntimeError("GITHUB_SHA must be a full 40-character hexadecimal SHA-1")
    size = IPA.stat().st_size
    digest = sha256_file(IPA)
    print("IPA %s size=%d sha256=%s commit=%s" % (IPA.name, size, digest, COMMIT[:12]))

    body = json.dumps({
        "version": VERSION,
        "build": BUILD,
        "size": size,
        "sha256": digest,
        "release_notes": NOTES,
        "commit": COMMIT,
    }).encode()

    def register():
        status, payload = request("POST", "/v1/ipas", body,
                                  {"Content-Type": "application/json"})
        if status != 200 or not payload.get("ok"):
            raise RuntimeError("register failed: HTTP %s %s" % (status, payload))
        upload_id = payload["upload_id"]
        if not upload_id:
            raise RuntimeError("register response missing upload_id")
        received = int(payload.get("received", 0))
        print("upload_id=%s resumed_at=%d/%d (reused=%s)"
              % (upload_id, received, size, payload.get("reused")))
        return upload_id, received

    # 链路中途断掉时，重新登记同一构建会拿回服务端已收偏移，从这里续传：
    # 不重传整包，也不会像之前那样一直卡死在一个已经没有响应的连接上。
    upload_id = None
    received = 0
    for outer in range(3):
        try:
            upload_id, received = register()
            received = upload_chunks(upload_id, received, size)
            break
        except Exception as exc:  # noqa: BLE001 - 网络类异常统一重试
            print("upload attempt %d/3 failed at %d/%d: %s"
                  % (outer + 1, received, size, exc), file=sys.stderr)
            if outer == 2:
                raise
            time.sleep(5)
    else:  # pragma: no cover
        raise RuntimeError("upload never completed")

    status, payload = request("POST", "/v1/ipas/%s/complete" % upload_id)
    if status != 200 or not payload.get("ok"):
        raise RuntimeError("verify failed: HTTP %s %s" % (status, payload))
    print("verified sha256=%s" % payload.get("sha256"))

    status, payload = request("POST", "/v1/ipas/%s/publish" % upload_id)
    if status != 200 or not payload.get("ok"):
        raise RuntimeError(
            "publish failed (IPA kept on Debian, retry with "
            "`sudo /opt/ipa-receiver/bin/ipa-receiverctl publish %s`): HTTP %s %s"
            % (upload_id, status, payload))
    # The Debian signing service is the only writer of latest.json and the OTA
    # manifest, so its publish response is the authoritative record. Everything
    # below is asserted against that snapshot; no public URL is fetched here.
    published = payload.get("latest")
    if not isinstance(published, dict) or not published:
        raise RuntimeError("publish response missing latest.json snapshot: %s" % payload)

    published_build = str(published.get("build", "")).strip()
    published_version = str(published.get("version", "")).strip()
    published_commit = str(published.get("commit", "")).strip().lower()
    published_ipa = str(published.get("ipa", "")).strip()
    published_manifest = str(published.get("manifest", "")).strip()
    ota = str(payload.get("ota_url", "")).strip()
    reported_size = payload.get("size")
    reported_sha = str(payload.get("sha256", "")).strip().lower()

    print("publish: dir=%s" % payload.get("version_dir"))
    print("published latest.json: build=%s version=%s commit=%s"
          % (published_build, published_version, published_commit))

    if published_build != str(BUILD):
        raise RuntimeError("published build %r != built %d" % (published_build, BUILD))
    if published_version != VERSION:
        raise RuntimeError("published version %r != %r" % (published_version, VERSION))
    if published_commit != COMMIT:
        raise RuntimeError("published commit %r != %r" % (published_commit, COMMIT))
    if reported_size != size:
        raise RuntimeError("published size %r != built size %d" % (reported_size, size))
    if reported_sha != digest:
        raise RuntimeError("published sha256 %r != built sha256 %s" % (reported_sha, digest))

    expected_dir = "/versions/%s-%d/" % (VERSION, BUILD)
    for label, url in (("ipa", published_ipa), ("manifest", published_manifest)):
        parts = urllib.parse.urlsplit(url)
        if not parts.netloc or expected_dir not in parts.path:
            raise RuntimeError("published %s url is not under %s: %r" % (label, expected_dir, url))
    if not ota.startswith("itms-services://?action=download-manifest&url="):
        raise RuntimeError("published ota url has an unexpected form: %r" % ota)

    latest_url = payload.get("latest_url", "")
    print("OTA=%s" % ota)

    with OUT.open("a", encoding="utf-8") as fh:
        fh.write("published=true\n")
        fh.write("ota_url=%s\n" % ota)
        fh.write("manifest_url=%s\n" % published_manifest)
        fh.write("ipa_url=%s\n" % published_ipa)
        fh.write("latest_url=%s\n" % latest_url)
        fh.write("size=%d\n" % size)
        fh.write("sha256=%s\n" % digest)
        fh.write("latest_build=%s\n" % published_build)
        fh.write("latest_version=%s\n" % published_version)
        fh.write("latest_commit=%s\n" % published_commit)
        fh.write("upload_id=%s\n" % upload_id)
    return 0


if __name__ == "__main__":
    sys.exit(main())
