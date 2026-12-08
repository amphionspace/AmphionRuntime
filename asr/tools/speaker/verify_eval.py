#!/usr/bin/env python3
"""机主识别（目标声纹）评估：任意几个嵌入模型在同一批用例上的逐段 / 逐窗分数，以及判定规则穷举。

## 它回答什么

给一批标好「机主段 / 非机主段」的录音和注册样本，算出每一段对注册模板的最高余弦相似度，然后穷举
阈值与融合规则，看**有没有哪条规则能收下全部机主段、同时拒掉全部非机主段**。11-30 我们用它证明
了「换第二个声纹模型救不了 #87」：36 条融合规则里，能拦住非机主报号段（ERes2Net 0.49 / CAM++ 0.30）
的规则都会同时拒掉机主自己的句尾（0.38 / 0.26）和 #97 的短指令。

部署口径（解读分数要用这些）：机主门限 `TargetSpeakerConfig.threshold = 0.35`；未确认目标时的
final 门 `UNCONFIRMED_SPEAKER_FINAL_MIN_SCORE = 0.45`。

## 怎么用

```
# 用现网两个模型跑自带用例
.venv-speaker/bin/python3 asr/tools/speaker/verify_eval.py \
  --model eres2net=shared/models/asr/dingqiao/eres2net.onnx \
  --model campplus=shared/models/asr/dingqiao/campplus.onnx \
  --data-root <评测集下载目录> --out /tmp/verify_scores.json

# 加一个候选模型横向对比（名字随便起，列会跟着多）
  --model cand=/path/to/candidate.onnx
```

`--data-root` 指向 test-eval 数据集的下载目录；用例清单默认是同目录 `cases/owner_verify_cases.json`，
里面每份音频都标了数据集、样本 id 与文件名。清单里 `registered: false` 的条目不在已发布数据集里，
此时脚本会按 `local_hint` 去 `--evidence-root`（默认 `~/amphion-evidence`）取；两处都没有就跳过该
用例并在最后列出来。

## 怎么读结果

- 每段给「整段分数」和「1.5 s 滑窗（步 0.5）的最大 / 最小」。真机的句级门禁看的是窗口分，
  整段分数只在注册和离线评分时有意义，所以两个都要看。
- 规则表里 `漏拒` 是本该收下却被拒的机主段，`放过` 是本该拒掉却收下的非机主段。**两列同时为空的
  规则才是可用的**；一条都没有就说明在这批用例上该模型（或模型组合）没有可用工作点。
"""
import argparse
import itertools
import json
import os
import wave


def read_wav(path):
    import numpy as np
    with wave.open(path) as w:
        if w.getframerate() != 16000:
            raise SystemExit("%s 不是 16 kHz" % path)
        x = np.frombuffer(w.readframes(w.getnframes()), "<i2")
        if w.getnchannels() > 1:
            x = x.reshape(-1, w.getnchannels())[:, 0]
    return x.astype(np.float32) / 32768.0


def resolve(entry, data_root, evidence_root):
    """用例清单里的一个文件条目 → 本机路径；取不到返回 None 与原因。"""
    if entry.get("registered") and data_root:
        dataset = entry.get("dataset", "")
        direct = os.path.join(data_root, dataset.split("@")[0], entry["file"])
        if os.path.isfile(direct):
            return direct, None
        for root, _, files in os.walk(data_root):
            if entry["file"] in files:
                return os.path.join(root, entry["file"]), None
    hint = entry.get("local_hint")
    if hint and evidence_root:
        p = os.path.join(evidence_root, hint)
        if os.path.isfile(p):
            return p, None
    if entry.get("registered"):
        return None, "数据集里没找到 %s（%s）" % (entry["file"], entry.get("dataset", ""))
    return None, "未登记且 %s 不存在" % (hint or "没有 local_hint")


def check_sha(path, want12):
    import hashlib
    if not want12:
        return None
    got = hashlib.sha256(open(path, "rb").read()).hexdigest()[:12]
    return None if got == want12 else "sha256 不符：期望 %s 实得 %s" % (want12, got)


class Embedder:
    def __init__(self, models, threads):
        import sherpa_onnx
        self.ex = {}
        for name, path in models.items():
            cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=path, num_threads=threads, provider="cpu")
            self.ex[name] = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)
        self.names = list(models)

    def __call__(self, name, samples):
        import numpy as np
        s = self.ex[name].create_stream()
        s.accept_waveform(16000, samples)
        s.input_finished()
        e = np.array(self.ex[name].compute(s))
        return e / (np.linalg.norm(e) + 1e-9)


def windows(x, a, b, width=1.5, hop=0.5):
    """[a, b) 上的滑窗；整段短于 width 时只给整段一次。"""
    if b - a < width:
        yield x[int(a * 16000):int(b * 16000)]
        return
    t = a + width
    while t <= b + 1e-6:
        yield x[int(max(a, t - width) * 16000):int(min(b, t) * 16000)]
        t += hop


def score_case(emb, case, wav_path, enroll_paths):
    import numpy as np
    x = read_wav(wav_path)
    tpl = {n: [emb(n, read_wav(p)) for p in enroll_paths] for n in emb.names}
    rows = []
    for label, segs in (("owner", case.get("owner") or []), ("other", case.get("other") or [])):
        for a, b in segs:
            seg = x[int(a * 16000):int(b * 16000)]
            if seg.size < 1600:
                continue
            r = {"label": label, "begin": a, "end": b, "dur": round(b - a, 2)}
            for n in emb.names:
                e = emb(n, seg)
                r[n] = round(max(float(np.dot(t, e)) for t in tpl[n]), 3)
                ws = [max(float(np.dot(t, emb(n, w))) for t in tpl[n]) for w in windows(x, a, b) if w.size >= 8000]
                r[n + "_win_max"] = round(max(ws), 3) if ws else None
                r[n + "_win_min"] = round(min(ws), 3) if ws else None
            rows.append(r)
    return rows


def build_rules(names):
    """单模型阈值 + 两模型的且 / 或 / 均值 / 取小。模型多于两个时只对前两个做组合。"""
    rules = []
    for n in names:
        for t in (0.25, 0.30, 0.35, 0.40, 0.45):
            rules.append(("%s≥%.2f" % (n, t), lambda r, n=n, t=t: r[n] >= t))
    if len(names) >= 2:
        a, b = names[0], names[1]
        for ta, tb in itertools.product((0.30, 0.35, 0.40), (0.25, 0.30, 0.35, 0.40)):
            rules.append(("%s≥%.2f 且 %s≥%.2f" % (a, ta, b, tb),
                          lambda r, ta=ta, tb=tb, a=a, b=b: r[a] >= ta and r[b] >= tb))
        for ta, tb in itertools.product((0.35, 0.40, 0.45), (0.30, 0.35, 0.40)):
            rules.append(("%s≥%.2f 或 %s≥%.2f" % (a, ta, b, tb),
                          lambda r, ta=ta, tb=tb, a=a, b=b: r[a] >= ta or r[b] >= tb))
        for t in (0.30, 0.35, 0.40):
            rules.append(("mean(%s,%s)≥%.2f" % (a, b, t),
                          lambda r, t=t, a=a, b=b: (r[a] + r[b]) / 2 >= t))
        for t in (0.25, 0.30, 0.35):
            rules.append(("min(%s,%s)≥%.2f" % (a, b, t),
                          lambda r, t=t, a=a, b=b: min(r[a], r[b]) >= t))
    return rules


def main():
    ap = argparse.ArgumentParser(description="机主识别逐段/逐窗分数与判定规则穷举")
    ap.add_argument("--model", action="append", required=True, metavar="名字=路径",
                    help="可给多个；名字会成为输出里的列名")
    ap.add_argument("--cases", default=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                    "cases", "owner_verify_cases.json"))
    ap.add_argument("--data-root", help="test-eval 数据集的下载目录")
    ap.add_argument("--evidence-root", default=os.path.expanduser("~/amphion-evidence"),
                    help="未登记文件的兜底目录（清单里的 local_hint 相对它）")
    ap.add_argument("--only", action="append", help="只跑这些用例名，可给多个")
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--no-sha-check", action="store_true", help="不校验 sha256（换了音频版本时用）")
    ap.add_argument("--out", help="把逐段分数写成 JSON")
    a = ap.parse_args()

    models = {}
    for item in a.model:
        if "=" not in item:
            raise SystemExit("--model 要写成 名字=路径，收到 %r" % item)
        name, path = item.split("=", 1)
        if not os.path.isfile(path):
            raise SystemExit("模型不存在：%s" % path)
        models[name] = path

    spec = json.load(open(a.cases, encoding="utf-8"))
    cases = spec["cases"] if "cases" in spec else spec
    emb = Embedder(models, a.threads)

    rows, skipped = [], []
    for name, case in cases.items():
        if a.only and name not in a.only:
            continue
        wav, why = resolve(case["wav"], a.data_root, a.evidence_root)
        enroll, bad = [], None
        for e in case["enroll"]:
            p, w = resolve(e, a.data_root, a.evidence_root)
            if not p:
                bad = w
                break
            enroll.append(p)
        if not wav or bad:
            skipped.append((name, why or bad))
            continue
        if not a.no_sha_check:
            problems = [m for m in [check_sha(wav, case["wav"].get("sha256_12"))] if m]
            for p, e in zip(enroll, case["enroll"]):
                m = check_sha(p, e.get("sha256_12"))
                if m:
                    problems.append("%s %s" % (os.path.basename(p), m))
            if problems:
                skipped.append((name, "；".join(problems)))
                continue
        for r in score_case(emb, case, wav, enroll):
            r["case"] = name
            rows.append(r)

    if not rows:
        print("没有可跑的用例")
        for name, why in skipped:
            print("  跳过 %s：%s" % (name, why))
        return

    cols = emb.names
    head = "%-16s %-6s %-13s" % ("case", "label", "区间")
    for n in cols:
        head += " %8s %8s %8s" % (n[:8], n[:5] + "窗高", n[:5] + "窗低")
    print(head)
    for r in rows:
        line = "%-16s %-6s %5.1f-%5.1f" % (r["case"], r["label"], r["begin"], r["end"])
        for n in cols:
            line += " %8.3f %8.3f %8.3f" % (r[n], r[n + "_win_max"] or 0, r[n + "_win_min"] or 0)
        print(line)

    own = [r for r in rows if r["label"] == "owner"]
    oth = [r for r in rows if r["label"] == "other"]
    print("\n=== 判定规则（整段分数）：机主收下 / 总，非机主拒掉 / 总 ===")
    usable = []
    for name, f in build_rules(cols):
        miss = ["%s@%s" % (r["case"], r["begin"]) for r in own if not f(r)]
        leak = ["%s@%s" % (r["case"], r["begin"]) for r in oth if f(r)]
        print("%-28s 机主 %d/%d  非机主拒 %d/%d  漏拒:%s  放过:%s"
              % (name, len(own) - len(miss), len(own), len(oth) - len(leak), len(oth),
                 ",".join(miss) or "无", ",".join(leak) or "无"))
        if not miss and not leak:
            usable.append(name)
    print("\n两列都为空（可用工作点）：%s" % (", ".join(usable) if usable else "一条都没有"))
    if skipped:
        print("\n跳过的用例：")
        for name, why in skipped:
            print("  %s：%s" % (name, why))
    if a.out:
        json.dump(rows, open(a.out, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
        print("\n逐段分数已写 %s" % a.out)


if __name__ == "__main__":
    main()
