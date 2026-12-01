"""变更分级与对端文件映射。纯函数，无副作用，便于单测。"""
import fnmatch
import glob as globmod
import os
import re


def _match(path, glob):
    if glob.endswith("/**"):
        root = glob[:-3]
        return fnmatch.fnmatchcase(path, root) or fnmatch.fnmatchcase(path, root + "/*")
    if "**" in glob:
        return fnmatch.fnmatch(path, glob) or fnmatch.fnmatch(path, glob.replace("**/", ""))
    return fnmatch.fnmatch(path, glob) or fnmatch.fnmatch(os.path.basename(path), glob)


def tier_of(path, cfg):
    for tier in cfg["tiers"]:
        if any(_match(path, g) for g in tier["globs"]):
            return tier["name"]
    return cfg.get("default_tier", "light")


def classify(paths, cfg):
    """返回 {path: tier} 与整体级别（有 full 即 full；全 skip 即 skip；否则 light）。"""
    per = {p: tier_of(p, cfg) for p in paths}
    tiers = set(per.values())
    if "full" in tiers:
        overall = "full"
    elif tiers and tiers <= {"skip"}:
        overall = "skip"
    else:
        overall = "light"
    return per, overall


def counterparts(paths, cfg, repo_root="."):
    """给每个变更文件找另一端同名文件；返回 [(path, counterpart_path, counterpart_changed)]。"""
    out = []
    changed = set(paths)
    for p in paths:
        for rule in cfg.get("counterparts", []):
            m = re.match(rule["from"], p)
            if not m:
                continue
            root = rule["search_root"]
            for i, g in enumerate(m.groups(), 1):
                root = root.replace("{%d}" % i, g or "")
            stem = m.group(rule["stem"])
            suffixes = rule.get("alt_suffixes", [])
            for suf in suffixes:
                if stem.endswith(suf):
                    stem = stem[: -len(suf)]
            names = {stem} | {stem + suf for suf in suffixes}
            found = None
            roots = sorted(globmod.glob(os.path.join(repo_root, root))) if any(ch in root for ch in "*?[") else [os.path.join(repo_root, root)]
            for abs_root in roots:
                if not os.path.isdir(abs_root):
                    continue
                for dirpath, _, files in os.walk(abs_root):
                    for f in files:
                        if os.path.splitext(f)[0] in names and os.path.splitext(f)[1] in rule["exts"]:
                            found = os.path.relpath(os.path.join(dirpath, f), repo_root)
                            break
                    if found:
                        break
                if found:
                    break
            out.append((p, found, bool(found and found in changed)))
    return out
