"""本地试跑后端：调用已登录的 Claude Code CLI（claude -p），只开只读工具。CI 不用这个后端。"""
import json
import os
import subprocess
import tempfile

from tools_fs import strip_fence


def review(system, user, model, max_turns, max_tokens, repo_root, log, budget_usd=2.0):
    with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False, encoding="utf-8") as f:
        f.write(system)
        sys_path = f.name
    cmd = ["claude", "-p", "--output-format", "json", "--system-prompt-file", sys_path,
           "--allowedTools", "Read,Grep,Glob,LS",
           "--disallowedTools", "Bash,Edit,Write,MultiEdit,NotebookEdit,WebFetch,WebSearch,Agent,Task", "--max-turns", str(max_turns), "--max-budget-usd", str(budget_usd)]
    alias = {"claude-opus-5": "opus", "claude-sonnet-5": "sonnet", "claude-fable-5-1": "opus"}
    if model:
        cmd += ["--model", alias.get(model, model)]
    env = dict(os.environ)
    env.pop("CLAUDECODE", None)
    r = subprocess.run(cmd, input=user, cwd=repo_root, capture_output=True, text=True, env=env, timeout=1800)
    os.unlink(sys_path)
    if r.returncode != 0 and not r.stdout.strip():
        raise RuntimeError("claude CLI 失败：%s" % r.stderr[-800:])
    data = json.loads(r.stdout)
    log("claude-cli cost=%s turns=%s" % (data.get("total_cost_usd"), data.get("num_turns")))
    return strip_fence(data.get("result") or ""), {"cost_usd": data.get("total_cost_usd"), "turns": data.get("num_turns")}
