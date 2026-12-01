#!/usr/bin/env python3
"""从方案文档第七节的处置表统计每轮与累计的误报率。用法：python3 metrics.py [docs/engineering/REVIEW_PROGRAM_PLAN_20261130.md]"""
import re
import sys


def parse(text):
    rounds = []
    cur = None
    for line in text.splitlines():
        m = re.match(r"^### (\d{4}-\d{2}-\d{2} .+)$", line)
        if m:
            cur = {"name": m.group(1).strip(), "tier": "全量" if "全量" in line else ("轻量" if "轻量" in line else "-"),
                   "total": 0, "rejected": 0, "partial": 0, "fixed": 0, "blocking": 0, "blocking_rejected": 0}
            rounds.append(cur)
            continue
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
            elif action.startswith("部分"):
                cur["partial"] += 1
            else:
                cur["fixed"] += 1
    return rounds


def report(rounds):
    lines = ["| 轮次 | 级别 | 条目 | 修 | 部分采纳 | 不采纳 | 阻断项 / 其中不采纳 |", "| --- | --- | ---: | ---: | ---: | ---: | --- |"]
    tot = {"total": 0, "fixed": 0, "partial": 0, "rejected": 0, "blocking": 0, "blocking_rejected": 0}
    for r in rounds:
        lines.append("| %s | %s | %d | %d | %d | %d | %d / %d |" % (r["name"], r["tier"], r["total"], r["fixed"], r["partial"], r["rejected"], r["blocking"], r["blocking_rejected"]))
        for k in tot:
            tot[k] += r[k]
    if tot["total"]:
        lines.append("| **累计** | | %d | %d | %d | %d（%.0f%%） | %d / %d |" % (tot["total"], tot["fixed"], tot["partial"], tot["rejected"], 100.0 * tot["rejected"] / tot["total"], tot["blocking"], tot["blocking_rejected"]))
    return "\n".join(lines)


if __name__ == "__main__":
    path = sys.argv[1] if len(sys.argv) > 1 else "docs/engineering/REVIEW_PROGRAM_PLAN_20261130.md"
    print(report(parse(open(path, encoding="utf-8").read())))
