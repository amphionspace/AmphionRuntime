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


def review(system, user, model, max_turns, max_tokens, repo_root, log, token_budget=None):
    """token_budget：累计 input+output token 上限，超出后停止调用工具，要求直接给结论。"""
    messages = [{"role": "user", "content": user}]
    usage = {"input": 0, "input_cache_hit": 0, "output": 0, "billable": 0}

    def add_usage(u):
        hit = u.get("cache_read_input_tokens", 0)
        usage["input"] += u.get("input_tokens", 0) + hit + u.get("cache_creation_input_tokens", 0)
        usage["input_cache_hit"] += hit
        usage["output"] += u.get("output_tokens", 0)
        usage["billable"] += u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0) + u.get("output_tokens", 0)
    for turn in range(max_turns):
        if token_budget and usage["billable"] > token_budget:
            log("token 预算 %d 已用尽" % token_budget)
            break
        resp = _post({"model": model, "max_tokens": max_tokens, "system": system, "tools": TOOLS, "messages": messages})
        add_usage(resp.get("usage", {}))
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
    # 轮数或预算耗尽：要求直接给结论（历史里有 tool 块，必须仍带 tools 定义）
    messages.append({"role": "user", "content": "工具轮数已用完，请基于已读到的内容直接输出最终 JSON。"})
    resp = _post({"model": model, "max_tokens": max_tokens, "system": system, "tools": TOOLS,
                  "tool_choice": {"type": "none"}, "messages": messages})
    add_usage(resp.get("usage", {}))
    text = "".join(c.get("text", "") for c in resp.get("content", []) if c.get("type") == "text")
    return strip_fence(text), usage
