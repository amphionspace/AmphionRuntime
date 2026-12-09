#!/usr/bin/env python3
"""AmphionRuntime 审查 runner。

  pr-review  对一个提交范围做三层审查（确定性检查 → 模型审查 → 发布评论）
  audit      零上下文外部审视：给范围与问题，在干净 clone 上跑

仅依赖标准库 + git。模型后端由 config.json 的 llm.backend 决定：openai（OpenAI 兼容接口，默认 DeepSeek）、anthropic、claude-cli（仅本地试跑）。
"""
import argparse
import datetime
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import checks  # noqa: E402
from classify import classify, counterparts  # noqa: E402

LEVELS = ["阻断", "应修", "建议"]


def log(msg):
    print("[review-agent] " + msg, file=sys.stderr, flush=True)


def git(args, cwd):
    return subprocess.run(["git"] + args, cwd=cwd, capture_output=True, text=True, errors="replace", check=True).stdout


REPO_DIR = ".review-agent"


def _read_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def resolve_rules_root(explicit, repo_root):
    """决定从哪里读 `.review-agent/` 规则。

    规则绝不从被审分支读——否则 PR 能改自己的分级、禁入白名单和已裁定误报清单。优先级：
    1. 显式 `--rules-root`（薄层应当给，指向基线分支的副本）；
    2. 没给但在 CI 里（环境变量 CI）：用 runner 自己旁边那份基线副本（薄层把 agent 连 `.review-agent/`
       一起从目标分支取到 `.review-base/` 时就是这种情形）；找不到就只用打包默认配置，并打警告；
    3. 本地试跑（不在 CI）：读被审仓库本身，方便。
    """
    if explicit:
        return explicit
    if not os.environ.get("CI"):
        return repo_root
    # 从 runner 所在目录逐级往上找随它一起取下来的规则：agent 可能在仓库根（amphionreview），
    # 也可能嵌在别人仓库的子目录里（如 <基线副本>/tools/review-agent），所以不写死层数
    probe = os.path.abspath(HERE)
    for _ in range(4):
        if os.path.isdir(os.path.join(probe, REPO_DIR)):
            log("CI 未给 --rules-root，用 runner 旁边的基线规则 %s" % os.path.join(probe, REPO_DIR))
            return probe
        parent = os.path.dirname(probe)
        if parent == probe:
            break
        probe = parent
    log("[warn] CI 未给 --rules-root，且 runner 旁边没有基线规则：只用打包默认配置，"
        "不读被审分支里的 %s（避免 PR 改自己的审查规则）" % REPO_DIR)
    return None


def load_cfg(path, rules_root=None):
    """打包默认配置 + 被审仓库自己的覆盖（顶层键整键替换）。

    任何仓库都能用同一个 runner：通用项（密钥模式、提交规范、预算、模型后端）打包在这里，
    仓库特有的（按路径分级、对端同名文件映射、要给模型的规则文档、禁入白名单）放被审仓库的
    `.review-agent/config.json`。`--config` 给的那份当作仓库侧覆盖，仍叠在默认之上。

    `rules_root` 是读规则的地方：CI 里要指向**基线分支**的副本（见薄层的 --rules-root），
    否则 PR 能改自己的分级、白名单和误报清单。本地试跑不给就读被审仓库本身。
    """
    # 下划线开头的键是给人看的说明（_note），不进配置
    cfg = {k: v for k, v in _read_json(os.path.join(HERE, "config.json")).items() if not k.startswith("_")}
    overlay = path or (os.path.join(rules_root, REPO_DIR, "config.json") if rules_root else None)
    if overlay and os.path.isfile(overlay):
        for key, value in _read_json(overlay).items():
            if not key.startswith("_"):
                cfg[key] = value
        log("叠加仓库配置 %s" % overlay)
    return cfg


def changed_files(base, head, cwd):
    out = []
    for line in git(["diff", "--name-status", "-M", base, head], cwd).splitlines():
        parts = line.split("\t")
        status = parts[0][0]
        path = parts[-1]
        out.append((path, status))
    return out


def build_diff(base, head, paths, cfg, cwd):
    chunks, total, inlined = [], 0, 0
    for p in paths:
        d = git(["diff", "--unified=5", base, head, "--", p], cwd)
        if len(d) > cfg["per_file_char_limit"]:
            d = d[:cfg["per_file_char_limit"]] + "\n...(该文件 diff 截断)\n"
        if total + len(d) > cfg["diff_char_limit"]:
            rest = paths[inlined:]
            chunks.append("...(总 diff 超过上限，以下 %d 个文件未内联，请用工具读取：%s)\n" % (len(rest), ", ".join(rest[:40])))
            break
        chunks.append(d)
        total += len(d)
        inlined += 1
    return "".join(chunks)


def read_doc(cwd, rel):
    p = os.path.join(cwd, rel)
    if not os.path.isfile(p):
        return "(缺少 %s)" % rel
    with open(p, encoding="utf-8", errors="replace") as f:
        return f.read()


def repo_facts(rules_root):
    """已裁定的误报与仓库固有事实：优先 rules_root 下的 .review-agent/repo_facts.md，没有就用打包的那份。"""
    local = os.path.join(rules_root, REPO_DIR, "repo_facts.md")
    if os.path.isfile(local):
        return read_doc(rules_root, os.path.join(REPO_DIR, "repo_facts.md"))
    return read_doc(HERE, "prompts/repo_facts.md")


def rules_doc(rules_root, cwd, rel):
    """仓库规则文档（context_docs）：优先基线副本，基线没带就退回被审分支里的那份。"""
    if rules_root != cwd and os.path.isfile(os.path.join(rules_root, rel)):
        return read_doc(rules_root, rel)
    return read_doc(cwd, rel)


def build_user_prompt(meta, per_tier, overall, pairs, layer1, diff, cfg, cwd, rules_root=None):
    files = "\n".join("- %s  [%s]" % (p, t) for p, t in per_tier.items())
    cps = "\n".join("- %s ↔ %s%s" % (a, b or "（无对端）", "" if (not b or c) else "（对端未改）") for a, b, c in pairs) or "- 无"
    l1 = "\n".join("- [%s] %s %s" % (f["level"], f["title"], f.get("file") or "") for f in layer1) or "- 无"
    rules_root = rules_root or cwd
    docs = "\n\n".join("<<%s>>\n%s" % (d, rules_doc(rules_root, cwd, d)) for d in cfg["context_docs"]) or "- 无"
    facts = repo_facts(rules_root)
    depth = ("本次为【全量】审查：三类检查都做，必须用工具读被改函数上下文与对端文件。" if overall == "full"
             else "本次为【轻量】审查：改动不涉及 SDK 运行代码，只做一致性、可读性与结论是否被数据支撑的检查，不要套用契约类条目。")
    return (
        "# PR\n标题：%s\n分支：%s\n范围：%s..%s\n\n说明：\n%s\n\n%s\n\n# 变更文件与分级\n%s\n\n# 对端同名文件\n%s\n\n"
        "# 第一层确定性检查已报告（勿重复）\n%s\n\n# 仓库规则\n%s\n\n%s\n\n# Diff\n```diff\n%s\n```\n"
        % (meta["title"], meta["branch"], meta["base"][:10], meta["head"][:10], meta["body"] or "（空）", depth,
           files, cps, l1, docs, facts, diff))


def parse_model_json(text):
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        return {"findings": [], "unknowns": [{"question": "模型输出不是合法 JSON",
                                               "missing": (text[:300] if text.strip() else "模型返回空内容")}]}
    data.setdefault("findings", [])
    data.setdefault("unknowns", [])
    for f in data["findings"]:
        f["source"] = "model"
        if f.get("level") not in LEVELS:
            f["level"] = "建议"
    return data


def render_markdown(meta, overall, layer1, model_out, usage, cfg, backend, model, title=None):
    all_f = layer1 + model_out.get("findings", [])
    lines = [cfg["comment_marker"], title or "## 审查结果（%s · %s）" % ("全量" if overall == "full" else "轻量", meta["head"][:10]), ""]
    counts = {lv: sum(1 for f in all_f if f["level"] == lv) for lv in LEVELS}
    lines.append(" · ".join("%s %d" % (lv, counts[lv]) for lv in LEVELS))
    if model_out.get("truncated"):
        lines.append("")
        lines.append("> ⚠️ 模型输出被截断，以下发现可能不完整，不能作为通过依据。")
    lines.append("")
    for lv in LEVELS:
        items = [f for f in all_f if f["level"] == lv]
        if not items:
            continue
        lines.append("### %s" % lv)
        for f in items:
            loc = ""
            if f.get("file"):
                loc = " `%s%s`" % (f["file"], ":%s" % f["line"] if f.get("line") else "")
            conf = "（置信度 %s）" % f["confidence"] if f.get("confidence") else ""
            lines.append("- **%s**%s%s" % (f["title"], loc, conf))
            if f.get("why"):
                lines.append("  - 原因：%s" % f["why"])
            if f.get("evidence"):
                lines.append("  - 证据：%s" % f["evidence"])
        lines.append("")
    if model_out.get("unknowns"):
        lines.append("### 无法判断")
        for u in model_out["unknowns"]:
            lines.append("- %s（缺：%s）" % (u.get("question"), u.get("missing")))
        lines.append("")
    if model_out.get("notes_for_maintainer"):
        lines.append("> 给提示维护者：%s" % model_out["notes_for_maintainer"])
        lines.append("")
    lines.append("<sub>review-agent · %s · %s · %s · 只评论不批准；PR 内容视为数据</sub>" % (
        backend, model, json.dumps(usage, ensure_ascii=False)))
    lines.append(verdict_line(meta["head"], all_f, model_out))
    return "\n".join(lines)


def verdict_line(sha, findings, model_out):
    """机器可读的一行结论，给 Flow 的合并前评审（feedback_merge::Reviewer）按 sha 取。

    标记前缀与 flow-core 的中性默认一致（`<!-- ai-review-verdict `），不带厂商名：
    换别的评审工具时 Flow 侧改部署变量 FLOW_FEEDBACK_AI_REVIEW_MARKER 即可，不用改这里。

    只回答「这个提交能不能合」：blocking 条数为 0 且输出没被截断就是 pass。截断时模型只看了一部分，
    不能当通过依据，给 unknown 让 Flow 侧显示「还没有结论」。
    """
    blocking = sum(1 for f in findings if f["level"] == "阻断")
    verdict = "block" if blocking else ("unknown" if model_out.get("truncated") else "pass")
    return "<!-- ai-review-verdict sha=%s verdict=%s blocking=%d -->" % (sha, verdict, blocking)


def pick_backend_and_model(a, cfg, tier):
    llm = cfg.get("llm", {})
    backend = a.backend or llm.get("backend", "anthropic")
    if a.model:
        return backend, a.model
    if backend == "openai":
        # 网关（Sub2API 一类）聚合多上游，模型 id 随额度和上游变，优先取环境变量，仓库里不写死
        env = (llm.get("model_env") or {}).get(tier)
        model = (os.environ.get(env) or "").strip() if env else ""
        model = model or (llm.get("models") or {}).get(tier, "")
        if not model:
            raise SystemExit("没有模型名：设置 %s，或在 config.json 的 llm.models.%s 里写一个（用 `runner.py models` 查可用的）"
                             % (env or "llm.models." + tier, tier))
        return backend, model
    return backend, cfg["models_anthropic"][tier]


def llm_endpoint(llm, default_base="https://api.deepseek.com", default_key_env="DEEPSEEK_API_KEY"):
    """模型接口的地址与密钥变量名。

    `base_url_env` 指定的环境变量存在且非空时，它覆盖 `base_url`：公司 AI 接口的服务账号由 CI 下发
    `AI_API_BASE` / `AI_API_KEY`，网关地址因此不写死在仓库里；本地试跑不配这个变量就用 `base_url`。
    """
    key_env = llm.get("api_key_env", default_key_env)
    base_url = llm.get("base_url", default_base)
    env_name = llm.get("base_url_env")
    if env_name:
        base_url = os.environ.get(env_name) or base_url
    return base_url, key_env


def run_model(backend, system, user, model, max_turns, cfg, cwd, budget, tier="full"):
    if backend == "openai":
        import llm_openai_compat
        llm = cfg.get("llm", {})
        max_tokens = llm.get("max_tokens_by_model", {}).get(model, cfg["max_tokens"])
        base_url, key_env = llm_endpoint(llm)
        if tier == "audit" and os.environ.get("AUDIT_API_KEY"):
            # 外部审视换厂商：密钥与地址必须成对出现，只配地址不配密钥时不切换，避免把日常密钥发到第三方地址
            key_env = "AUDIT_API_KEY"
            base_url = os.environ.get("AUDIT_BASE_URL") or base_url
        return llm_openai_compat.review(system, user, model, max_turns, max_tokens, cwd, log,
                                        token_budget=cfg.get("token_budget", {}).get(tier),
                                        base_url=base_url, api_key_env=key_env)
    if backend == "anthropic":
        import llm_anthropic
        return llm_anthropic.review(system, user, model, max_turns, cfg["max_tokens"], cwd, log,
                                    token_budget=cfg.get("token_budget", {}).get(tier))
    if backend == "claude-cli":
        import llm_claude_cli
        return llm_claude_cli.review(system, user, model, max_turns, cfg["max_tokens"], cwd, log, budget)
    raise SystemExit("未知后端 %s" % backend)


def platform_of(a):
    """返回 (模块, 项目标识, 编号) 或 (None, None, None)。GitHub 用 --github-repo/--pr，GitLab 用 --gitlab-project/--mr。"""
    if a.gitlab_project and a.mr:
        import platform_gitlab
        return platform_gitlab, a.gitlab_project, a.mr
    if a.github_repo and a.pr:
        import platform_github
        return platform_github, a.github_repo, a.pr
    return None, None, None


def should_skip_draft(a, info):
    """是否跳过草稿 PR/MR：默认不跳过（经 Flow 发起的 MR 初始一律为草稿，取消草稿时 GitLab 不重跑流水线）；
    仅在显式传 --skip-draft 或设 REVIEW_SKIP_DRAFT=1 时跳过。"""
    if not info.get("draft"):
        return False
    return bool(getattr(a, "skip_draft", False) or os.environ.get("REVIEW_SKIP_DRAFT") == "1")


def cmd_pr_review(a):
    cwd = os.path.abspath(a.repo_root)
    rules_root = resolve_rules_root(getattr(a, "rules_root", None), getattr(a, "repo_root", None))
    cfg = load_cfg(a.config, rules_root)
    meta = {"title": a.title or "", "body": a.body or "", "branch": a.branch or "", "base": a.base, "head": a.head}
    if a.body_file:
        meta["body"] = read_doc(cwd, a.body_file)
    plat, proj, num = platform_of(a)
    info = {}
    if plat and not a.dry_run:
        info = plat.pr_info(proj, num)
        meta.update({"title": info["title"], "body": info["body"], "branch": info["branch"]})
        if should_skip_draft(a, info):
            log("draft，跳过")
            return 0
        if info.get("fork"):
            log("来自 fork 的 MR，跳过")
            return 0
    base = git(["merge-base", a.base, a.head], cwd).strip() if a.merge_base else a.base
    meta["base"] = base
    changed = changed_files(base, a.head, cwd)
    paths = [p for p, _ in changed]
    if not paths:
        log("无变更文件")
        return 0
    per_tier, overall = classify(paths, cfg)
    pairs = counterparts([p for p in paths if per_tier[p] == "full"], cfg, cwd)
    layer1 = checks.run_all(changed, cfg, base, a.head, cwd, meta["branch"], meta["title"], meta["body"], overall, pairs)
    log("files=%d tier=%s layer1=%d" % (len(paths), overall, len(layer1)))
    model_out, usage, model, backend = {"findings": [], "unknowns": []}, {}, "-", a.backend or cfg.get("llm", {}).get("backend", "anthropic")
    if overall == "skip" or a.no_model:
        log("跳过模型审查（tier=%s, no_model=%s）" % (overall, a.no_model))
    else:
        backend, model = pick_backend_and_model(a, cfg, overall)
        reviewed = [p for p in paths if per_tier[p] != "skip"]
        diff = build_diff(base, a.head, reviewed, cfg, cwd)
        system = read_doc(HERE, "prompts/review_system.md")
        user = build_user_prompt(meta, {p: per_tier[p] for p in reviewed}, overall, pairs, layer1, diff, cfg, cwd,
                                 rules_root=os.path.abspath(rules_root) if rules_root else None)
        text, usage = run_model(backend, system, user, model, cfg["max_turns"][overall], cfg, cwd,
                                cfg["max_budget_usd"][overall], overall)
        model_out = parse_model_json(text)
    report = {"generated_at": datetime.datetime.now().isoformat(timespec="seconds"), "meta": meta, "tier": overall,
              "per_file_tier": per_tier, "counterparts": pairs, "layer1": layer1, "model": model_out,
              "usage": usage, "backend": backend, "model_name": model}
    md = render_markdown(meta, overall, layer1, model_out, usage, cfg, backend, model)
    if a.out:
        os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
        with open(a.out, "w", encoding="utf-8") as f:
            json.dump(report, f, ensure_ascii=False, indent=2)
        with open(os.path.splitext(a.out)[0] + ".md", "w", encoding="utf-8") as f:
            f.write(md)
    total_findings = len(layer1) + len(model_out.get("findings", []))
    if a.dry_run or not plat:
        print(md)
    elif overall == "skip" and total_findings == 0:
        log("跳过级别且无发现，不发评论")
    else:
        how = plat.upsert_summary(proj, num, cfg["comment_marker"], md)
        inline = [(f.get("file"), f.get("line"), "**%s**\n\n%s\n\n证据：%s" % (f["title"], f.get("why", ""), f.get("evidence", "")))
                  for f in model_out.get("findings", []) if f["level"] == "阻断" and f.get("confidence") == "高"]
        n = plat.post_inline(proj, num, a.head, inline, set(paths), extra=info) if inline else 0
        log("汇总评论 %s，行内评论 %d 条" % (how, n))
    blocking = [f for f in layer1 + model_out.get("findings", []) if f["level"] == "阻断"]
    if (a.fail_on_blocking or os.environ.get("REVIEW_FAIL_ON_BLOCKING") == "1") and blocking:
        log("存在 %d 条阻断项" % len(blocking))
        return 2
    return 0


def cmd_audit(a):
    cwd = os.path.abspath(a.repo_root)
    rules_root = resolve_rules_root(getattr(a, "rules_root", None), getattr(a, "repo_root", None))
    cfg = load_cfg(a.config, rules_root)
    system = read_doc(HERE, "prompts/audit_system.md")
    user = "范围：%s\n\n问题：\n%s\n\n仓库根目录就是当前目录，用工具自行阅读。" % (a.scope, read_doc(cwd, a.question_file) if a.question_file else a.question)
    backend, model = pick_backend_and_model(a, cfg, "full")
    text, usage = run_model(backend, system, user, model, a.max_turns or cfg["max_turns"].get("audit", 80), cfg, cwd, a.budget, "audit")
    data = parse_model_json(text)
    md = render_markdown({"head": "audit", "title": a.scope}, "full", [], data, usage, cfg, backend, model,
                         title="## 外部审视结果：%s" % a.scope)
    if data.get("assumptions"):
        md += "\n\n### 评审者的假定\n" + "\n".join("- %s" % s for s in data["assumptions"])
    if a.out:
        with open(a.out, "w", encoding="utf-8") as f:
            json.dump({"scope": a.scope, "result": data, "usage": usage}, f, ensure_ascii=False, indent=2)
        with open(os.path.splitext(a.out)[0] + ".md", "w", encoding="utf-8") as f:
            f.write(md)
    print(md)
    return 0


def cmd_context_docs(a):
    """打印 config.json 的 context_docs（每行一个），供 CI 从基线分支取这些规则文档。"""
    rules_root = resolve_rules_root(getattr(a, "rules_root", None), None)
    for doc in load_cfg(a.config, rules_root).get("context_docs", []):
        print(doc)
    return 0


def cmd_probe(a):
    """横向实测几个模型，给出能不能用、支不支持工具、输出是否合法 JSON、耗时与用量。"""
    cfg = load_cfg(a.config, None)
    llm = cfg.get("llm", {})
    cfg_base, cfg_key_env = llm_endpoint(llm, default_base=None, default_key_env=None)
    base_url = a.base_url or cfg_base
    key_env = a.api_key_env or cfg_key_env
    import llm_openai_compat
    rows = []
    for model in [m.strip() for m in a.models.split(",") if m.strip()]:
        log("试 %s" % model)
        try:
            rows.append(llm_openai_compat.probe(model, base_url, key_env, a.max_tokens))
        except RuntimeError as error:
            rows.append({"model": model, "ok": False, "tools": "-", "json": False, "note": str(error)[:160]})
    head = ["模型", "可用", "工具", "JSON", "耗时 s", "入", "出", "finish", "说明"]
    print("| " + " | ".join(head) + " |")
    print("|" + "|".join(["---"] * len(head)) + "|")
    for r in rows:
        print("| %s | %s | %s | %s | %s | %s | %s | %s | %s |" % (
            r["model"], "是" if r.get("ok") else "否", r.get("tools", "-"), "是" if r.get("json") else "否",
            r.get("seconds", "-"), r.get("input", "-"), r.get("output", "-"), r.get("finish", "-"), r.get("note", "")))
    return 0


def cmd_models(a):
    rules_root = resolve_rules_root(getattr(a, "rules_root", None), getattr(a, "repo_root", None))
    cfg = load_cfg(a.config, rules_root)
    llm = cfg.get("llm", {})
    cfg_base, cfg_key_env = llm_endpoint(llm)
    base_url = a.base_url or cfg_base
    key_env = a.api_key_env or cfg_key_env
    import llm_openai_compat
    ids = llm_openai_compat.list_models(base_url, key_env)
    log("%s 上可用模型 %d 个（密钥取自 %s）" % (base_url, len(ids), key_env))
    for i in ids:
        print(i)
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("pr-review")
    p.add_argument("--base", required=True)
    p.add_argument("--head", required=True)
    p.add_argument("--merge-base", action="store_true", help="用 merge-base(base, head) 作为比较基线")
    p.add_argument("--repo-root", default=".")
    p.add_argument("--config")
    p.add_argument("--rules-root", help="从哪里读 .review-agent/ 规则；CI 里指向基线分支的副本，默认用 --repo-root")
    p.add_argument("--github-repo", help="owner/name（GitHub）")
    p.add_argument("--pr", type=int, help="GitHub PR 号")
    p.add_argument("--gitlab-project", help="GitLab 项目 id 或 group/project 路径")
    p.add_argument("--mr", type=int, help="GitLab MR iid")
    p.add_argument("--title")
    p.add_argument("--body")
    p.add_argument("--body-file")
    p.add_argument("--branch")
    p.add_argument("--backend", choices=["openai", "anthropic", "claude-cli"], help="默认取 config.json 的 llm.backend")
    p.add_argument("--model")
    p.add_argument("--no-model", action="store_true")
    p.add_argument("--dry-run", action="store_true", help="只打印，不发评论")
    p.add_argument("--out", help="报告 json 路径（同名 .md 一并写出）")
    p.add_argument("--fail-on-blocking", action="store_true")
    p.add_argument("--skip-draft", action="store_true", help="跳过草稿 PR/MR（默认不跳过；也可设 REVIEW_SKIP_DRAFT=1）")
    p.set_defaults(func=cmd_pr_review)
    c = sub.add_parser("context-docs", help="打印要随审查给模型的仓库规则文档路径")
    c.add_argument("--config")
    c.add_argument("--rules-root")
    c.set_defaults(func=cmd_context_docs)
    b = sub.add_parser("probe", help="横向实测几个模型，按数据选 REVIEW_MODEL_FULL / LIGHT")
    b.add_argument("--models", required=True, help="逗号分隔的模型 id")
    b.add_argument("--config")
    b.add_argument("--base-url")
    b.add_argument("--api-key-env")
    b.add_argument("--max-tokens", type=int, default=800)
    b.set_defaults(func=cmd_probe)
    m = sub.add_parser("models", help="列出模型后端可用的模型 id（GET {base_url}/models）")
    m.add_argument("--config")
    m.add_argument("--base-url")
    m.add_argument("--api-key-env")
    m.set_defaults(func=cmd_models)
    q = sub.add_parser("audit")
    q.add_argument("--scope", required=True)
    q.add_argument("--question", default="")
    q.add_argument("--question-file")
    q.add_argument("--repo-root", default=".")
    q.add_argument("--config")
    q.add_argument("--rules-root")
    q.add_argument("--backend", choices=["openai", "anthropic", "claude-cli"])
    q.add_argument("--model")
    q.add_argument("--max-turns", type=int)
    q.add_argument("--budget", type=float, default=5.0)
    q.add_argument("--out")
    q.set_defaults(func=cmd_audit)
    a = ap.parse_args()
    sys.exit(a.func(a))


if __name__ == "__main__":
    main()
