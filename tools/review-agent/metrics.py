#!/usr/bin/env python3
"""从方案文档第七节的处置表统计每轮与累计的误报率。用法：python3 metrics.py [docs/engineering/REVIEW_PROGRAM_PLAN_20261130.md]

约定：每轮以 `### YYYY-MM-DD …` 开头，其后的表格第二列是处置，取值以下列之一开头：
  修 / 不采纳 / 部分采纳 / 随…修复或派生（计入"派生"）/ 维持（计入"部分采纳"）。其它写法计入"其他"并打印告警。
"不采纳"无论后面是否带"但补一句解释"都算误报。阻断项的识别依据是条目文本含"（阻断）"，写处置表时请把等级写在条目末尾。"""
import re
import sys


def parse(text):
    rounds = []
    cur = None
    for line in text.splitlines():
        m = re.match(r"^### (\d{4}-\d{2}-\d{2} .+)$", line)
        if m:
            cur = {"name": m.group(1).strip(), "tier": "全量" if "全量" in line else ("轻量" if "轻量" in line else "-"),
                   "total": 0, "rejected": 0, "partial": 0, "fixed": 0, "derived": 0, "other": 0, "blocking": 0, "blocking_rejected": 0}
            rounds.append(cur)
            continue
        if re.match(r"^### ", line) and cur is None and "|" not in line:
            sys.stderr.write("[metrics] 警告：标题「%s」没有日期前缀，其下表格不会统计\n" % line[4:].strip())
        if line.startswith("## "):
            cur = None
        if cur and line.startswith("|") and not line.startswith("| ---") and not line.startswith("| 条目"):
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            if len(cells) < 3:
                continue
            item, action = cells[0], cells[1]
            cur["total"] += 1
            is_block = "阻断" in item
            if is_block:
                cur["blocking"] += 1
            if action.startswith("不采纳"):
                cur["rejected"] += 1
                if is_block:
                    cur["blocking_rejected"] += 1
            elif action.startswith("部分") or action.startswith("维持"):
                cur["partial"] += 1
            elif action.startswith("修"):
                cur["fixed"] += 1
            elif action.startswith("随") or "派生" in action:
                cur["derived"] += 1
            else:
                cur["other"] += 1
                sys.stderr.write("[metrics] 警告：无法归类的处置「%s」（%s）\n" % (action[:30], cur["name"][:30]))
    return rounds


def report(rounds):
    lines = ["| 轮次 | 级别 | 条目 | 修 | 部分采纳 | 派生 | 其他 | 不采纳 | 阻断项 / 其中不采纳 |", "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |"]
    tot = {"total": 0, "fixed": 0, "partial": 0, "derived": 0, "other": 0, "rejected": 0, "blocking": 0, "blocking_rejected": 0}
    for r in rounds:
        lines.append("| %s | %s | %d | %d | %d | %d | %d | %d | %d / %d |" % (r["name"], r["tier"], r["total"], r["fixed"], r["partial"], r["derived"], r["other"], r["rejected"], r["blocking"], r["blocking_rejected"]))
        for k in tot:
            tot[k] += r[k]
    if tot["total"]:
        lines.append("| **累计** | | %d | %d | %d | %d | %d | %d（%.0f%%） | %d / %d |" % (tot["total"], tot["fixed"], tot["partial"], tot["derived"], tot["other"], tot["rejected"], 100.0 * tot["rejected"] / tot["total"], tot["blocking"], tot["blocking_rejected"]))
    return "\n".join(lines)


if __name__ == "__main__":
    path = sys.argv[1] if len(sys.argv) > 1 else "docs/engineering/REVIEW_PROGRAM_PLAN_20261130.md"
    print(report(parse(open(path, encoding="utf-8").read())))
