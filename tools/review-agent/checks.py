"""第一层：确定性检查，不用模型。每条发现统一为 dict(level, title, file, line, why, evidence)。"""
import fnmatch
import re
import subprocess

from classify import _match

MAX_SCAN_CHARS = 2_000_000  # 单文件 diff 超过此字符数时按行截断，并记录一条"未扫描完"的发现


def _git(args, cwd):
    return subprocess.run(["git"] + args, cwd=cwd, capture_output=True, text=True, errors="replace").stdout


def rules_doc(cfg):
    """规则出处的文件名：取 context_docs 第一项，没有就写「仓库规则」。别的仓库不一定有 AGENTS.md。"""
    docs = cfg.get("context_docs") or []
    return docs[0] if docs else "仓库规则"


def finding(level, title, file=None, line=None, why="", evidence=""):
    return {"level": level, "title": title, "file": file, "line": line, "why": why, "evidence": evidence,
            "source": "check"}


def check_forbidden_files(changed, cfg):
    out = []
    allow = set(cfg.get("forbidden_allowlist", []))
    for path, status in changed:
        if status == "D" or path in allow:
            continue
        for g in cfg["forbidden_globs"]:
            if _match(path, g) or fnmatch.fnmatch(path, g):
                out.append(finding("阻断", "二进制 / 音视频 / 密钥类文件进入 Git", path, None,
                                   "%s：临时产物、客户音频、签名私钥不进入 Git；产物走 bundle 或交付包" % rules_doc(cfg),
                                   "匹配规则 %s" % g))
                break
    return out


def check_secrets(changed, cfg, base, head, cwd):
    out = []
    pats = {k: re.compile(v) for k, v in cfg["secret_patterns"].items()}
    for path, status in changed:
        if status == "D":
            continue
        diff = _git(["diff", "--unified=0", base, head, "--", path], cwd)
        if len(diff) > MAX_SCAN_CHARS:
            diff = diff[:MAX_SCAN_CHARS].rsplit("\n", 1)[0]
            out.append(finding("建议", "文件 diff 过大，凭证扫描只覆盖前 %d 字符" % MAX_SCAN_CHARS, path, None,
                               "超大 diff 未全量扫描", "请人工确认该文件不含凭证"))
        lineno = None
        for raw in diff.splitlines():
            m = re.match(r"^@@ -\d+(?:,\d+)? \+(\d+)", raw)
            if m:
                lineno = int(m.group(1))
                continue
            if raw.startswith("+") and not raw.startswith("+++"):
                for name, pat in pats.items():
                    if pat.search(raw):
                        out.append(finding("阻断", "疑似凭证字串：%s" % name, path, lineno,
                                           "%s：不泄露凭证" % rules_doc(cfg), "新增行命中模式，内容不回显"))
                        break
                if lineno is not None:
                    lineno += 1
    return out


def check_branch_and_commits(branch, base, head, cfg, cwd):
    out = []
    if branch and not any(branch.startswith(p) for p in cfg["branch_prefixes"]):
        out.append(finding("应修", "分支名不符合前缀约定", None, None,
                           "%s：分支用 %s 等前缀和小写连字符" % (rules_doc(cfg), " ".join(cfg["branch_prefixes"][:3])), "分支 %s" % branch))
    if branch and re.search(r"[A-Z_ ]", branch.split("/", 1)[-1]):
        out.append(finding("建议", "分支名含大写、下划线或空格", None, None, "约定为小写连字符", "分支 %s" % branch))
    subjects = [s for s in _git(["log", "--format=%s", "--no-merges", "%s..%s" % (base, head)], cwd).splitlines() if s]
    conv = re.compile(r"^(%s)(\([^)]+\))?!?: .+" % "|".join(cfg["conventional_types"]))
    brands = cfg["brand_words"]
    for s in subjects:
        if not conv.match(s):
            out.append(finding("应修", "提交信息不符合 Conventional Commits", None, None,
                               "%s：提交使用 Conventional Commits" % rules_doc(cfg), "提交标题「%s」" % s[:80]))
        low = s.lower()
        hit = [b for b in brands if re.search(r"(?<![a-z])%s(?![a-z])" % re.escape(b), low)]
        if hit:
            out.append(finding("应修", "提交标题含 AI/工具品牌词", None, None,
                               "%s：不在分支名、提交或 PR 标题中加入 AI/工具品牌" % rules_doc(cfg), "提交标题「%s」命中 %s" % (s[:80], hit)))
    return out


def check_pr_metadata(title, body, overall_tier, cfg, changed_paths=()):
    out = []
    low = (title or "").lower()
    hit = [b for b in cfg["brand_words"] if re.search(r"(?<![a-z])%s(?![a-z])" % re.escape(b), low)]
    if hit:
        out.append(finding("应修", "PR 标题含 AI/工具品牌词", None, None, "%s：PR 标题不加入 AI/工具品牌" % rules_doc(cfg), "命中 %s" % hit))
    if overall_tier == "full":
        text = body or ""
        positive = re.sub(r"(未|没有|无|尚未|不|没)\s*(做|跑|经|进行)?\s*(测试|验证|回归|真机)", " ", text)
        has_verify = re.search(r"验证|真机|回归|测试|smoke|unit ?test|verif", positive, re.I)
        sync = cfg.get("platform_sync") or {}
        keywords = sync.get("keywords") or ""
        has_platform = bool(keywords) and bool(re.search(keywords, text, re.I))
        if not text.strip():
            out.append(finding("应修", "PR 说明为空，而本次改动命中全量审查范围（SDK 运行代码、构建脚本或 CI）", None, None,
                               "%s：改动须完成验证，并在 PR 中写明" % rules_doc(cfg), "正文为空"))
        else:
            if not has_verify:
                out.append(finding("应修", "PR 说明未写验证方式", None, None,
                                   "%s：先写清目标、不变量及范围，修改须完成验证" % rules_doc(cfg), "正文未出现验证/真机/回归/测试等字样"))
            # 多端同名逻辑要说明是否同步：只有被审仓库在 .review-agent/config.json 里配了 platform_sync 才查
            prefixes = tuple(sync.get("paths") or ())
            if prefixes and not has_platform and any(p.startswith(prefixes) for p in changed_paths):
                out.append(finding("建议", sync.get("title") or "PR 说明未写受影响平台", None, None,
                                   sync.get("rule") or "多端同名逻辑需说明是否同步；只改一端要写原因",
                                   sync.get("evidence") or "正文未出现约定的平台关键词"))
    return out


def check_counterparts(pairs):
    out = []
    for path, cp, cp_changed in pairs:
        if cp and not cp_changed:
            out.append(finding("建议", "另一端存在同名文件但本次未改动", path, None,
                               "双端同名逻辑应同步；若本次只需改一端，请在 PR 说明中写明原因", "对端文件 %s" % cp))
    return out


def run_all(changed, cfg, base, head, cwd, branch, pr_title, pr_body, overall_tier, pairs):
    out = []
    out += check_forbidden_files(changed, cfg)
    out += check_secrets(changed, cfg, base, head, cwd)
    out += check_branch_and_commits(branch, base, head, cfg, cwd)
    out += check_pr_metadata(pr_title, pr_body, overall_tier, cfg, [p for p, _ in changed])
    out += check_counterparts(pairs)
    return out
