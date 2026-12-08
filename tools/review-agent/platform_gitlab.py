"""GitLab 适配器：读取 MR 元数据、汇总评论（note）原地更新、高置信阻断项行内 discussion。标准库实现。
环境变量：GITLAB_TOKEN（项目 Access Token，api scope；CI_JOB_TOKEN 不能发评论），GITLAB_API_URL 或 CI_API_V4_URL（默认 https://gitlab.com/api/v4）。"""
import json
import os
import urllib.error
import urllib.parse
import urllib.request

API = (os.environ.get("GITLAB_API_URL") or os.environ.get("CI_API_V4_URL") or "https://gitlab.com/api/v4").rstrip("/")


def _pid(project):
    return urllib.parse.quote(str(project), safe="")


def _req(method, path, body=None):
    token = os.environ.get("GITLAB_TOKEN")
    if not token:
        raise RuntimeError("缺少 GITLAB_TOKEN")
    req = urllib.request.Request(API + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={"PRIVATE-TOKEN": token, "content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raise RuntimeError("GitLab API %s %s: %s" % (method, path, e.read().decode(errors="replace")[:400]))


def pr_info(project, iid):
    mr = _req("GET", "/projects/%s/merge_requests/%s" % (_pid(project), iid))
    refs = mr.get("diff_refs") or {}
    return {"title": mr.get("title") or "", "body": mr.get("description") or "", "branch": mr.get("source_branch") or "",
            "base_sha": refs.get("base_sha"), "head_sha": refs.get("head_sha") or mr.get("sha"),
            "draft": bool(mr.get("draft") or mr.get("work_in_progress")),
            "author": (mr.get("author") or {}).get("username", ""),
            "fork": mr.get("source_project_id") != mr.get("project_id"),
            "diff_refs": refs}


def upsert_summary(project, iid, marker, body):
    mine, page = [], 1
    while True:
        batch = _req("GET", "/projects/%s/merge_requests/%s/notes?per_page=100&page=%d&sort=asc" % (_pid(project), iid, page))
        mine += [n for n in batch if marker in (n.get("body") or "")]
        if len(batch) < 100 or page >= 20:
            break
        page += 1
    if mine:
        _req("PUT", "/projects/%s/merge_requests/%s/notes/%s" % (_pid(project), iid, mine[-1]["id"]), {"body": body})
        return "updated"
    _req("POST", "/projects/%s/merge_requests/%s/notes" % (_pid(project), iid), {"body": body})
    return "created"


def post_inline(project, iid, head_sha, items, changed_paths, extra=None):
    """items: [(file, line, text)]。行号按 head_sha 计算，必须与 MR 当前 diff_refs.head_sha 一致，否则会错位，此时只保留汇总。
    extra 为 pr_info 的返回值（含 diff_refs）。失败不阻断主流程。"""
    refs = (extra or {}).get("diff_refs") or {}
    if not (refs.get("base_sha") and refs.get("start_sha") and refs.get("head_sha")):
        return 0
    if refs["head_sha"] != head_sha:
        print("[warn] MR head 已变化（%s → %s），跳过行内评论" % (head_sha[:10], refs["head_sha"][:10]))
        return 0
    n = 0
    for f, l, t in items:
        if f not in changed_paths or not l:
            continue
        try:
            # old_path 必须一起给：GitLab 的 text 位置要求「改前/改后」两个路径都在，只给 new_path 会 400。
            # 只给 new_line、不给 old_line，GitLab 就按「这是新增行」处理；改名的文件这里会落在新名字上，
            # 定位不到时下面按失败处理、只保留汇总评论。
            _req("POST", "/projects/%s/merge_requests/%s/discussions" % (_pid(project), iid), {
                "body": t, "position": {"position_type": "text", "base_sha": refs["base_sha"], "start_sha": refs["start_sha"],
                                        "head_sha": refs["head_sha"], "old_path": f, "new_path": f, "new_line": int(l)}})
            n += 1
        except RuntimeError as e:
            print("[warn] GitLab 行内评论失败：%s" % e)
    return n
