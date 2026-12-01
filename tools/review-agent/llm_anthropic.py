"""Anthropic Messages API 后端，标准库实现，带工具循环。密钥只从环境变量读取，不打印。"""
import json
import os
import time
import urllib.error
import urllib.request

from tools_fs import TOOLS, run_tool, strip_fence

API = os.environ.get("ANTHROPIC_BASE_URL", "https://api.anthropic.com").rstrip("/") + "/v1/messages"


def _post(payload):
    key = os.environ.get("ANTHROPIC_API_KEY")
    if not key:
        raise RuntimeError("缺少 ANTHROPIC_API_KEY")
    req = urllib.request.Request(API, data=json.dumps(payload).encode(), headers={
        "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01"})
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=300) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            body = e.read().decode(errors="replace")[:500]
            if e.code in (429, 500, 502, 503, 529) and attempt < 3:
                time.sleep(5 * (attempt + 1))
                continue
            raise RuntimeError("Anthropic API %s: %s" % (e.code, body))
    raise RuntimeError("Anthropic API 重试耗尽")


def review(system, user, model, max_turns, max_tokens, repo_root, log):
    messages = [{"role": "user", "content": user}]
    usage = {"input": 0, "output": 0}
    for turn in range(max_turns):
        resp = _post({"model": model, "max_tokens": max_tokens, "system": system, "tools": TOOLS, "messages": messages})
        u = resp.get("usage", {})
        usage["input"] += u.get("input_tokens", 0)
        usage["output"] += u.get("output_tokens", 0)
        content = resp.get("content", [])
        messages.append({"role": "assistant", "content": content})
        if resp.get("stop_reason") != "tool_use":
            text = "".join(c.get("text", "") for c in content if c.get("type") == "text")
            return strip_fence(text), usage
        results = []
        for c in content:
            if c.get("type") == "tool_use":
                out = run_tool(repo_root, c["name"], c.get("input") or {})
                log("tool %s %s -> %d chars" % (c["name"], json.dumps(c.get("input"), ensure_ascii=False)[:120], len(out)))
                results.append({"type": "tool_result", "tool_use_id": c["id"], "content": out[:60000]})
        messages.append({"role": "user", "content": results})
    # 轮数耗尽：要求直接给结论
    messages.append({"role": "user", "content": "工具轮数已用完，请基于已读到的内容直接输出最终 JSON。"})
    resp = _post({"model": model, "max_tokens": max_tokens, "system": system, "messages": messages})
    text = "".join(c.get("text", "") for c in resp.get("content", []) if c.get("type") == "text")
    return strip_fence(text), usage
