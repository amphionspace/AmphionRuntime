"""OpenAI 兼容 Chat Completions 后端（公司 AI 接口 Sub2API、DeepSeek、通义、火山方舟等），标准库实现，带工具循环。
环境变量：由 config.json 的 llm.api_key_env 指定密钥变量名，llm.base_url 指定地址。密钥不打印。
网关（Sub2API 一类）会把请求转给不同上游，个别上游不支持 function calling：首次带 tools 被拒时自动关掉工具重试一次，
改为只凭 diff 与提示里的上下文给结论（见 [`review`] 里的 tools_supported）。"""
import json
import os
import time
import urllib.error
import urllib.request

from tools_fs import TOOLS, run_tool, strip_fence

OPENAI_TOOLS = [{"type": "function", "function": {"name": t["name"], "description": t["description"],
                                                  "parameters": t["input_schema"]}} for t in TOOLS]


def _post(base_url, key, payload):
    req = urllib.request.Request(base_url.rstrip("/") + "/chat/completions", data=json.dumps(payload).encode(),
                                 headers={"content-type": "application/json", "authorization": "Bearer " + key})
    for attempt in range(4):
        try:
            with urllib.request.urlopen(req, timeout=600) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            body = e.read().decode(errors="replace")[:500]
            if e.code in (429, 500, 502, 503) and attempt < 3:
                time.sleep(5 * (attempt + 1))
                continue
            raise RuntimeError("LLM API %s: %s" % (e.code, body))
    raise RuntimeError("LLM API 重试耗尽")


def list_models(base_url, api_key_env):
    """GET {base_url}/models，返回模型 id 列表。网关聚合多上游时模型 id 不固定，换网关或换额度前先用它查。"""
    key = os.environ.get(api_key_env)
    if not key:
        raise RuntimeError("缺少 %s" % api_key_env)
    req = urllib.request.Request(base_url.rstrip("/") + "/models",
                                 headers={"authorization": "Bearer " + key})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            body = json.load(r)
    except urllib.error.HTTPError as e:
        raise RuntimeError("列模型失败 %s: %s" % (e.code, e.read().decode(errors="replace")[:300]))
    items = body.get("data") if isinstance(body, dict) else body
    return [m.get("id") for m in (items or []) if isinstance(m, dict) and m.get("id")]


def probe(model, base_url, api_key_env, max_tokens=800):
    """拿一个最小评审任务试一个模型：能不能用、支不支持工具、输出是不是合法 JSON、耗时与用量。

    选型用：网关上的型号我们没有先验知识，用同一个任务横向比，别靠猜。请求故意很小，不烧额度。
    """
    key = os.environ.get(api_key_env)
    if not key:
        raise RuntimeError("缺少 %s" % api_key_env)
    system = "你是代码评审助手。只输出 JSON：{\"findings\": [{\"level\": \"阻断|建议|提醒\", \"title\": \"...\"}]}，不要解释。"
    user = ("下面的改动把超时从 30 秒改成 0，请判断有没有问题。\n"
            "```diff\n- const TIMEOUT_MS = 30000;\n+ const TIMEOUT_MS = 0;\n```")
    payload = {"model": model, "max_tokens": max_tokens, "temperature": 0,
               "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}],
               "tools": OPENAI_TOOLS}
    out = {"model": model, "tools": "支持", "ok": False, "json": False, "note": ""}
    started = time.time()
    try:
        resp = _post(base_url, key, payload)
    except RuntimeError as error:
        if not _tools_rejected(error):
            out["note"] = str(error)[:160]
            out["seconds"] = round(time.time() - started, 1)
            return out
        out["tools"] = "不支持"
        payload.pop("tools")
        try:
            resp = _post(base_url, key, payload)
        except RuntimeError as again:
            out["note"] = str(again)[:160]
            out["seconds"] = round(time.time() - started, 1)
            return out
    out["seconds"] = round(time.time() - started, 1)
    choice = (resp.get("choices") or [{}])[0]
    message = choice.get("message") or {}
    content = strip_fence(message.get("content") or "")
    usage = resp.get("usage", {})
    out.update(ok=True, finish=choice.get("finish_reason"),
               input=usage.get("prompt_tokens"), output=usage.get("completion_tokens"),
               calls=len(message.get("tool_calls") or []))
    try:
        data = json.loads(content)
        out["json"] = isinstance(data, dict) and "findings" in data
        out["note"] = "findings %d 条" % len(data.get("findings") or []) if out["json"] else "JSON 里没有 findings"
    except json.JSONDecodeError:
        out["note"] = ("输出不是 JSON：" + content[:80].replace("\n", " ")) if content else "返回空内容"
    return out


def _tools_rejected(error):
    """网关/上游不支持 function calling 的 400：报文措辞各家不同，按关键词认。"""
    text = str(error).lower()
    return "llm api 400" in text and any(w in text for w in ("tool", "function call", "function_call"))


def review(system, user, model, max_turns, max_tokens, repo_root, log, token_budget=None,
           base_url="https://api.deepseek.com", api_key_env="DEEPSEEK_API_KEY"):
    key = os.environ.get(api_key_env)
    if not key:
        raise RuntimeError("缺少 %s" % api_key_env)
    messages = [{"role": "system", "content": system}, {"role": "user", "content": user}]
    usage = {"input": 0, "input_cache_hit": 0, "output": 0, "billable": 0}
    tools_on = True
    # 网关后面的上游可能不支持 function calling；被拒一次后整轮不再带 tools 字段
    tools_supported = True
    for turn in range(max_turns + 1):
        if turn == max_turns or (token_budget and usage["billable"] > token_budget):
            if tools_on:
                log("轮数或 token 预算耗尽，要求直接给结论")
                messages.append({"role": "user", "content": "工具轮数已用完，请基于已读到的内容直接输出最终 JSON。"})
                tools_on = False
            else:
                break
        payload = {"model": model, "max_tokens": max_tokens, "messages": messages, "temperature": 0}
        if tools_supported:
            payload["tools"] = OPENAI_TOOLS
            if not tools_on:
                payload["tool_choice"] = "none"
        try:
            resp = _post(base_url, key, payload)
        except RuntimeError as error:
            if not (tools_supported and _tools_rejected(error)):
                raise
            log("接口拒绝了 tools（%s），关掉工具只凭 diff 给结论" % str(error)[:120])
            tools_supported = tools_on = False
            payload.pop("tools", None)
            payload.pop("tool_choice", None)
            messages.append({"role": "user", "content": "这个接口不支持工具调用，请只凭上面的 diff 与上下文输出最终 JSON。"})
            payload["messages"] = messages
            resp = _post(base_url, key, payload)
        u = resp.get("usage", {})
        hit = u.get("prompt_cache_hit_tokens", 0)
        usage["input"] += u.get("prompt_tokens", 0)
        usage["input_cache_hit"] += hit
        usage["output"] += u.get("completion_tokens", 0)
        # 预算按"未命中缓存的输入 + 输出"计，缓存命中的重复上下文不计（DeepSeek 等按命中/未命中分别计价）
        usage["billable"] += u.get("prompt_cache_miss_tokens", u.get("prompt_tokens", 0) - hit) + u.get("completion_tokens", 0)
        choice = resp["choices"][0]
        msg = choice["message"]
        calls = msg.get("tool_calls") or []
        finish = choice.get("finish_reason")
        if finish == "length":
            log("finish_reason=length：输出被 max_tokens=%d 截断" % max_tokens)
            if not (msg.get("content") or "").strip():
                return json.dumps({"findings": [], "unknowns": [{"question": "模型输出被截断，没有得到结论",
                                   "missing": "finish_reason=length，max_tokens=%d 已用尽（含思考 token）；请换模型或调大 llm.max_tokens_by_model" % max_tokens}]},
                                  ensure_ascii=False), usage
        assistant = {"role": "assistant", "content": msg.get("content") or ""}
        if calls:
            assistant["tool_calls"] = calls
        messages.append(assistant)
        if not calls or not tools_on:
            content = strip_fence(msg.get("content") or "")
            log("最终答复 finish_reason=%s content=%d chars" % (finish, len(content)))
            if finish == "length":
                note = {"question": "模型输出在 max_tokens=%d 处被截断，结论可能不完整" % max_tokens, "missing": "调大 llm.max_tokens_by_model 或缩小 PR"}
                try:
                    data = json.loads(content)
                    data["truncated"] = True
                    data.setdefault("unknowns", []).append(note)
                    return json.dumps(data, ensure_ascii=False), usage
                except (json.JSONDecodeError, AttributeError):
                    return json.dumps({"findings": [], "unknowns": [note, {"question": "截断前的片段", "missing": content[:300]}]}, ensure_ascii=False), usage
            return content, usage
        for c in calls:
            try:
                args = json.loads(c["function"].get("arguments") or "{}")
            except json.JSONDecodeError:
                args = {}
            out = run_tool(repo_root, c["function"]["name"], args)
            log("tool %s %s -> %d chars" % (c["function"]["name"], json.dumps(args, ensure_ascii=False)[:120], len(out)))
            messages.append({"role": "tool", "tool_call_id": c["id"], "content": out[:60000]})
    return "", usage
