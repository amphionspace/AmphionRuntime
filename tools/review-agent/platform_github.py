"""GitHub 适配器：读取 PR 元数据、发布/更新一条带标记的汇总评论、对高置信阻断项发行内评论。标准库实现。"""
import json
import os
import urllib.error
import urllib.request

API = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")


def _req(method, path, body=None):
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if not token:
        raise RuntimeError("缺少 GITHUB_TOKEN")
    req = urllib.request.Request(API + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"authorization": "Bearer " + token, "accept": "application/vnd.github+json",
                                          "content-type": "application/json", "x-github-api-version": "2022-11-28"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raise RuntimeError("GitHub API %s %s: %s" % (method, path, e.read().decode(errors="replace")[:400]))


def pr_info(repo, number):
    pr = _req("GET", "/repos/%s/pulls/%s" % (repo, number))
    return {"title": pr.get("title") or "", "body": pr.get("body") or "", "branch": pr["head"]["ref"],
            "base_sha": pr["base"]["sha"], "head_sha": pr["head"]["sha"], "draft": pr.get("draft", False),
            "author": pr["user"]["login"]}


def upsert_summary(repo, number, marker, body):
    mine, page = [], 1
    while True:
        batch = _req("GET", "/repos/%s/issues/%s/comments?per_page=100&page=%d" % (repo, number, page))
        mine += [c for c in batch if marker in (c.get("body") or "")]
        if len(batch) < 100 or page >= 20:
            break
        page += 1
    if mine:
        _req("PATCH", "/repos/%s/issues/comments/%s" % (repo, mine[-1]["id"]), {"body": body})
        return "updated"
    _req("POST", "/repos/%s/issues/%s/comments" % (repo, number), {"body": body})
    return "created"


def post_inline(repo, number, head_sha, items, changed_paths, extra=None):
    """items: [(file, line, text)]，只对本次 diff 内的文件发行内评论；失败不阻断主流程。"""
    comments = [{"path": f, "line": int(l), "side": "RIGHT", "body": t} for f, l, t in items if f in changed_paths and l]
    if not comments:
        return 0
    try:
        _req("POST", "/repos/%s/pulls/%s/reviews" % (repo, number),
             {"commit_id": head_sha, "event": "COMMENT", "body": "", "comments": comments})
        return len(comments)
    except RuntimeError as e:
        print("[warn] 行内评论失败，仅保留汇总：%s" % e)
        return 0
