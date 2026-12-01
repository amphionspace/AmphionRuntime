"""给模型的三个只读工具：read_file / grep / list_dir。限制在仓库根目录内。"""
import os
import re
import subprocess

TOOLS = [
    {"name": "read_file", "description": "读取仓库内文本文件的一段，返回带行号的内容。",
     "input_schema": {"type": "object", "properties": {
         "path": {"type": "string"}, "start_line": {"type": "integer", "minimum": 1},
         "end_line": {"type": "integer", "minimum": 1}}, "required": ["path"]}},
    {"name": "grep", "description": "在仓库内按正则搜索（git grep -n），可限定路径前缀。最多返回 200 行。",
     "input_schema": {"type": "object", "properties": {
         "pattern": {"type": "string"}, "path": {"type": "string"}}, "required": ["pattern"]}},
    {"name": "list_dir", "description": "列出目录内容（git 跟踪的文件）。",
     "input_schema": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}},
]


def _safe(root, path):
    r = os.path.realpath(root)
    p = os.path.realpath(os.path.join(r, path or "."))
    if os.path.commonpath([r, p]) != r:
        raise ValueError("路径越出仓库")
    return p


def run_tool(root, name, args):
    try:
        if name == "read_file":
            p = _safe(root, args["path"])
            if not os.path.isfile(p):
                return "文件不存在：%s" % args["path"]
            with open(p, encoding="utf-8", errors="replace") as f:
                lines = f.readlines()
            s = max(1, int(args.get("start_line") or 1))
            e = min(len(lines), int(args.get("end_line") or s + 199), s + 399)
            return "".join("%d\t%s" % (i, lines[i - 1]) for i in range(s, e + 1)) or "(空)"
        if name == "grep":
            cmd = ["git", "grep", "-n", "-I", "-E", "-e", args["pattern"], "--"]
            if args.get("path"):
                _safe(root, args["path"])
                cmd.append(args["path"])
            r = subprocess.run(cmd, cwd=root, capture_output=True, text=True, errors="replace")
            if r.returncode > 1:
                return "grep 执行失败（请检查正则或路径）：%s" % r.stderr.strip()[:300]
            out = r.stdout.splitlines()
            return "\n".join(out[:200]) + ("\n...(截断，共 %d 行)" % len(out) if len(out) > 200 else "") or "(无匹配)"
        if name == "list_dir":
            r = subprocess.run(["git", "ls-files", "--", args.get("path") or "."], cwd=root, capture_output=True, text=True)
            seen = []
            prefix = (args.get("path") or "").rstrip("/")
            for line in r.stdout.splitlines():
                rest = line[len(prefix) + 1:] if prefix and line.startswith(prefix + "/") else line
                head = rest.split("/", 1)[0] + ("/" if "/" in rest else "")
                if head not in seen:
                    seen.append(head)
            return "\n".join(seen[:300]) or "(空)"
        return "未知工具 %s" % name
    except Exception as e:  # noqa: BLE001
        return "工具错误：%s" % e


def strip_fence(text):
    m = re.search(r"\{.*\}", text, re.S)
    return m.group(0) if m else text
