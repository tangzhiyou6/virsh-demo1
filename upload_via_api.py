#!/usr/bin/env python3
"""通过 GitHub API（api.github.com 可直连，github.com 的 DNS 被劫持）把本地提交原样上传。

原理：Git 的对象是内容寻址的——blob/tree 的 sha 完全由内容决定，
commit 的 sha 由 tree + author/committer(名字/邮箱/时间) + message 决定。
所以逐字段照抄本地提交，就能在远端得到 *同一个* commit sha，本地与远端不会分叉。
"""
import base64
import json
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone

REPO = "tangzhiyou6/virsh-demo1"
WORK = "/Volumes/Samsung/virsh-demo1"


def git(*args):
    return subprocess.run(["git", "-C", WORK, *args], capture_output=True, text=True, check=True).stdout


def gh_api(method, path, payload=None):
    cmd = ["gh", "api", "--method", method, path, "-H", "Accept: application/vnd.github+json"]
    if payload is not None:
        cmd += ["--input", "-"]
    r = subprocess.run(cmd, input=json.dumps(payload) if payload is not None else None,
                       capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"gh api {method} {path} 失败:\n{r.stderr[:800]}")
    return json.loads(r.stdout) if r.stdout.strip() else {}


raw = git("cat-file", "-p", "HEAD")
head_sha = git("rev-parse", "HEAD").strip()
tree_sha = git("rev-parse", "HEAD^{tree}").strip()
msg = raw.split("\n\n", 1)[1].rstrip("\n")

ident = {}
for role in ("author", "committer"):
    m = re.search(rf"^{role} (.+) <(.+)> (\d+) ([+-]\d{{4}})$", raw, re.M)
    if not m:
        sys.exit(f"无法解析 {role} 行")
    name, email, ts, tz = m.group(1), m.group(2), int(m.group(3)), m.group(4)
    sign = 1 if tz[0] == "+" else -1
    off = sign * (int(tz[1:3]) * 60 + int(tz[3:5]))
    dt = datetime.fromtimestamp(ts, timezone(timedelta(minutes=off))).isoformat()
    ident[role] = {"name": name, "email": email, "date": dt}

print(f"本地提交 {head_sha}\n  tree={tree_sha}\n  author={ident['author']}\n  committer={ident['committer']}")

entries = []
for line in git("ls-tree", "-r", "HEAD").splitlines():
    meta, path = line.split("\t", 1)
    mode, typ, sha = meta.split()
    entries.append({"path": path, "mode": mode, "type": typ, "sha": sha})

# GitHub 的 Git Data API 不允许在「空仓库」里创建对象（HTTP 409 Git Repository is empty），
# 先用 Contents API 造一个占位提交，让仓库里有基础对象，随后把 main 强制指回我们的根提交。
try:
    gh_api("GET", f"/repos/{REPO}/git/ref/heads/main")
    print("main 已存在，跳过引导提交")
except SystemExit:
    print("空仓库：先用 Contents API 建一个引导提交 …")
    boot = gh_api("PUT", f"/repos/{REPO}/contents/.bootstrap",
                  {"message": "bootstrap", "content": base64.b64encode(b"init\n").decode()})
    print(f"  引导提交 {boot['commit']['sha'][:12]}")

print(f"\n创建 {len(entries)} 个 blob …")
for e in entries:
    data = open(f"{WORK}/{e['path']}", "rb").read()
    res = gh_api("POST", f"/repos/{REPO}/git/blobs",
                 {"content": base64.b64encode(data).decode(), "encoding": "base64"})
    if res["sha"] != e["sha"]:
        sys.exit(f"! blob sha 不一致 {e['path']}: 本地 {e['sha']} / 远端 {res['sha']}")
    print(f"  ✓ {e['path']:<22} {res['sha'][:12]} ({len(data)} B)")

print("\n创建 tree …")
tree = gh_api("POST", f"/repos/{REPO}/git/trees", {"tree": entries})
print(f"  远端 tree={tree['sha']}")
if tree["sha"] != tree_sha:
    sys.exit(f"! tree sha 不一致：本地 {tree_sha} / 远端 {tree['sha']}")

print("\n创建 commit（parents 为空 = 首个提交）…")
commit = gh_api("POST", f"/repos/{REPO}/git/commits",
                {"message": msg, "tree": tree["sha"], "parents": [],
                 "author": ident["author"], "committer": ident["committer"]})
print(f"  远端 commit={commit['sha']}")
if commit["sha"] != head_sha:
    print(f"  ! 注意 commit sha 与本地不同（{head_sha}），内容一致但历史不共享")

print("\n创建/更新 refs/heads/main …")
try:
    ref = gh_api("PATCH", f"/repos/{REPO}/git/refs/heads/main",
                 {"sha": commit["sha"], "force": True})
except SystemExit:
    ref = gh_api("POST", f"/repos/{REPO}/git/refs", {"ref": "refs/heads/main", "sha": commit["sha"]})
print(f"  ✓ {ref['ref']} -> {ref['object']['sha'][:12]}")

info = gh_api("GET", f"/repos/{REPO}")
print(f"\n仓库 {info['full_name']}  branch={info['default_branch']}  size={info['size']} KB  "
      f"private={info['private']}")
print(f"URL {info['html_url']}")
