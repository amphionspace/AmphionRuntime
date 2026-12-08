#!/usr/bin/env python3
"""角色身份分配的轨道级模拟：按 9.92 s 块切开 Sortformer 轨道，逐块分配身份，和真值比。

## 为什么要按块切

真机的身份分配不是对「一句话」打分，而是对**按块切开的分割轨道切片**打分：鸿蒙 / 安卓都按
9.92 s 的块喂 Sortformer，一条跨块的轨道会被切成多段，每段单独算嵌入再并入已有身份。用人工句段
去模拟会偏乐观（段更长、更干净），所以要用这个脚本。11-30 就是它先给出了「换 ERes2Net 做角色身份
看起来更好」的假象，真机回放才推翻（单人录音 #77/#35 被拆成两个角色）——**所以本脚本的结论必须
再上真机验证，不能单独作为换模型的依据**。

## 部署口径

- `MERGE_THRESHOLD = 0.50`：并入已有身份所需的最小余弦。
- `DISTINCT_IDENTITY_FLOOR = 0.40`：落在 [0.40, 0.50) 的段并入最相近身份，避免同一人被拆成多个
  身份（缺陷 #77）。低于 0.40 且还没到 `max_speakers` 才开新身份。

## 怎么用

```
.venv-speaker/bin/python3 asr/tools/speaker/identity_chunk_sim.py \
  --model shared/models/asr/dingqiao/campplus.onnx \
  --sf-root ~/amphion-evidence/20261127-harmony-cases/replay/sf \
  --rttm-root ~/amphion-evidence/20261123-device-params/corpus/diar

# 加一个否决模型，扫「主模型落在并入带时要第二个模型也认」的变体
  --veto-model shared/models/asr/dingqiao/eres2net.onnx
```

`--sf-root` 下每个用例要有同名的 `<stem>.wav` 与 `<stem>.npy`：`.npy` 是 Sortformer 的逐帧后验，
形状 `[帧数, 4]`、100 fps，由真机回放产出（`run_device_stress.py` 的分割模式），**不在任何已发布
数据集里**，18 个合计约 1.4 MB，要我单独给。音频本身大部分在 test-eval 的 diarization 两个集里，
清单 `cases/identity_chunk_cases.json` 标了每条的数据集与样本 id。

## 怎么读结果

每个用例一格 `<身份数>人<准确率>`，`✓` 表示身份数与真值人数相同。两列汇总：`人数对` 是多少个用例
数对了人，`均准` 是帧级（按段加权）身份准确率，用匈牙利最优映射对齐假设身份与真值说话人。
**单人用例（issue77_single、issue35_single）必须是 1 人**——它们是换模型时最容易踩的回归。
"""
import argparse
import json
import os
import wave

CHUNK_SEC = 9.92
MERGE_THRESHOLD = 0.50
DISTINCT_IDENTITY_FLOOR = 0.40


def read_wav(path):
    import numpy as np
    with wave.open(path) as w:
        x = np.frombuffer(w.readframes(w.getnframes()), "<i2")
        if w.getnchannels() > 1:
            x = x.reshape(-1, w.getnchannels())[:, 0]
    return x.astype(np.float32) / 32768.0


def read_rttm(path):
    out = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            t = line.split()
            if len(t) >= 8 and t[0] == "SPEAKER":
                out.append((float(t[3]), float(t[3]) + float(t[4]), t[7]))
    return out


def tracks_of(posterior, tracks=4, active=0.5, min_piece=0.5):
    """逐帧后验 → 按 9.92 s 块切开的轨道片段 [(起, 止, 轨道号)]。"""
    out = []
    for k in range(tracks):
        act = posterior[:, k] > active
        i = 0
        while i < len(act):
            if not act[i]:
                i += 1
                continue
            j = i
            while j < len(act) and act[j]:
                j += 1
            a, b = i / 100.0, j / 100.0
            for c in range(int(a // CHUNK_SEC), int((b - 1e-6) // CHUNK_SEC) + 1):
                s, e = max(a, c * CHUNK_SEC), min(b, (c + 1) * CHUNK_SEC)
                if e - s >= min_piece:
                    out.append((s, e, k))
            i = j
    return sorted(out)


def truth_of(a, b, spans):
    """与本片段重叠最多的真值说话人。"""
    best, overlap = None, 0.0
    for s, e, who in spans:
        o = max(0.0, min(b, e) - max(a, s))
        if o > overlap:
            overlap, best = o, who
    return best


class Embedder:
    def __init__(self, paths, threads):
        import sherpa_onnx
        self.ex = {}
        for name, path in paths.items():
            cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=path, num_threads=threads, provider="cpu")
            self.ex[name] = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)

    def __call__(self, name, samples):
        import numpy as np
        s = self.ex[name].create_stream()
        s.accept_waveform(16000, samples)
        s.input_finished()
        v = np.array(self.ex[name].compute(s))
        return v / (np.linalg.norm(v) + 1e-9)


def assign(cap, pieces, merge_top, veto, veto_gate):
    """逐段分配身份，返回 (身份数, 逐段身份)。pieces 是 [{模型名: 嵌入}]。"""
    import numpy as np
    cents, counts, ids = [], [], []
    for e in pieces:
        best, score = -1, -1.0
        for i, c in enumerate(cents):
            s = float(c["main"] @ e["main"])
            if s > score:
                score, best = s, i
        veto_score = float(cents[best]["veto"] @ e["veto"]) if (veto is not None and best >= 0 and "veto" in e) else -1.0
        use_veto = veto is not None and best >= 0 and (veto_gate is None or len(cents) <= veto_gate)
        top = merge_top if use_veto else MERGE_THRESHOLD
        if best >= 0 and score >= top:
            k = best
        elif best >= 0 and score >= DISTINCT_IDENTITY_FLOOR and \
                ((not use_veto) or veto_score >= veto or len(cents) >= cap):
            k = best
        elif len(cents) < cap:
            cents.append({m: e[m].copy() for m in e})
            counts.append(0)
            k = len(cents) - 1
        else:
            k = best
        for m in e:
            cents[k][m] = cents[k][m] * counts[k] + e[m]
            cents[k][m] /= np.linalg.norm(cents[k][m]) + 1e-9
        counts[k] += 1
        ids.append(k)
    return len(set(ids)), ids


def accuracy(truth, ids):
    import numpy as np
    from scipy.optimize import linear_sum_assignment
    T, H = sorted(set(truth)), sorted(set(ids))
    m = np.zeros((len(T), len(H)))
    for t, h in zip(truth, ids):
        m[T.index(t), H.index(h)] += 1
    r, c = linear_sum_assignment(-m)
    return m[r, c].sum() / len(truth)


def load_case(emb, case, sf_root, rttm_root, window=3.0):
    import numpy as np
    stem = case["stem"]
    wav, npy = os.path.join(sf_root, stem + ".wav"), os.path.join(sf_root, stem + ".npy")
    if not (os.path.isfile(wav) and os.path.isfile(npy)):
        return None, "缺 %s.wav 或 %s.npy" % (stem, stem)
    ref = case["reference"]
    if ref["kind"] == "rttm":
        p = os.path.join(rttm_root or "", ref["file"])
        if not os.path.isfile(p):
            return None, "缺 RTTM %s" % ref["file"]
        spans = read_rttm(p)
    else:
        spans = [(a, b, who) for a, b, who in ref["spans"]]
    x = read_wav(wav)
    posterior = np.load(npy).astype(np.float32)
    pieces, truth = [], []
    for a, b, _ in tracks_of(posterior):
        who = truth_of(a, b, spans)
        if who is None:
            continue
        # 片段中间最多取 window 秒算嵌入：与真机一致，避免边界噪声
        d = min(b - a, window)
        mid = a + (b - a - d) / 2
        seg = x[int(mid * 16000):int((mid + d) * 16000)]
        pieces.append({name: emb(name, seg) for name in emb.ex})
        truth.append(who)
    if not pieces:
        return None, "没有与真值重叠的轨道片段"
    return (case["max_speakers"], pieces, truth), None


def main():
    ap = argparse.ArgumentParser(description="角色身份分配的轨道级模拟")
    ap.add_argument("--model", required=True, help="主模型（现网是 campplus.onnx）")
    ap.add_argument("--veto-model", help="否决模型；给了才扫混合否决变体")
    ap.add_argument("--cases", default=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                    "cases", "identity_chunk_cases.json"))
    ap.add_argument("--sf-root", required=True, help="放 <stem>.wav 与 <stem>.npy 的目录")
    ap.add_argument("--rttm-root", help="RTTM 真值目录（清单里 kind=rttm 的用例需要）")
    ap.add_argument("--only", action="append", help="只跑这些用例名")
    ap.add_argument("--threads", type=int, default=4)
    a = ap.parse_args()

    paths = {"main": a.model}
    if a.veto_model:
        paths["veto"] = a.veto_model
    for p in paths.values():
        if not os.path.isfile(p):
            raise SystemExit("模型不存在：%s" % p)
    emb = Embedder(paths, a.threads)

    spec = json.load(open(a.cases, encoding="utf-8"))
    data, skipped = {}, []
    for name, case in spec["cases"].items():
        if a.only and name not in a.only:
            continue
        got, why = load_case(emb, case, a.sf_root, a.rttm_root)
        if got:
            data[name] = got
        else:
            skipped.append((name, why))
    if not data:
        print("没有可跑的用例")
        for n, w in skipped:
            print("  跳过 %s：%s" % (n, w))
        return

    variants = [("%s 0.50/0.40（现网）" % os.path.basename(a.model).replace(".onnx", ""),
                 MERGE_THRESHOLD, None, None)]
    if a.veto_model:
        for top in (0.50, 0.55):
            for veto in (0.25, 0.30, 0.35):
                for gate in (None, 1, 2):
                    variants.append(("top%.2f veto%.2f gate%s" % (top, veto, "∞" if gate is None else "≤%d" % gate),
                                     top, veto, gate))

    import numpy as np
    names = list(data)
    print("%-30s %7s %7s | %s" % ("变体", "人数对", "均准", " ".join("%9s" % n[:9] for n in names)))
    for vname, top, veto, gate in variants:
        oks, accs, cells = 0, [], []
        for n in names:
            cap, pieces, truth = data[n]
            k, ids = assign(cap, pieces, top, veto, gate)
            acc = accuracy(truth, ids)
            ok = k == len(set(truth))
            oks += ok
            accs.append(acc)
            cells.append("%d人%3.0f%s" % (k, acc * 100, "✓" if ok else " "))
        print("%-30s %3d/%-3d %6.1f%% | %s" % (vname, oks, len(names), 100 * np.mean(accs),
                                               " ".join("%9s" % c for c in cells)))
    if skipped:
        print("\n跳过的用例：")
        for n, w in skipped:
            print("  %s：%s" % (n, w))
    print("\n提醒：本脚本只是主机模拟。换模型前必须再跑真机回放，单人用例（issue77_single / "
          "issue35_single）必须仍是 1 人——11-30 就是主机看好、真机把单人拆成两角色。")


if __name__ == "__main__":
    main()
