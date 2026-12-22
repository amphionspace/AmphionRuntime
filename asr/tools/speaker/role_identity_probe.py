#!/usr/bin/env python3
"""角色身份（voiceprint 模式 SpeakerIdentityAssigner）离线复现脚本（对应问题清单第 8 条）。

## 功能

1. 复现端侧角色身份分配逻辑（每段取中间 <=3.0 s 提取声纹嵌入，单位归一化后按质心余弦匹配）：
   - **当前线上规则（12-02 口径，`--mode overlap`）**：
     - `>= 0.50` 直接并入；
     - `[0.40, 0.50)` 并入带仅当「与最相近身份已分配轨道时间重叠 >= 50%」或「本段 <= 1.0 s」时并入，
       否则在 `cap` 内开新身份；
   - **旧规则对照（`--mode legacy`）**：`[0.40, 0.50)` 无条件并入最相近身份；
   - **可选双模型混合否决（传 `--veto-model`）**：在 `[0.40, top)` 带内由第二模型做否决对照。
2. 支持两种输入粒度：
   - **参考发言段模式**（RTTM 或 `--segments` JSON）：快速定位声纹模型本身在跨人/同人上的余弦分离度；
   - **Sortformer 9.92 s 块轨道模式**（附 `--probs <npy>`）：按 9.92 s 块切活跃轨道（>0.5、>=0.5 s），
     最贴近真机切分输入。
3. 自动输出每场录音的「同人 / 跨人两两余弦统计」与「匈牙利最优映射段级归属准确率」。

## 用法示例

```bash
# 1) 单场 WAV + RTTM（默认同时输出 overlap 线上口径与同/跨人相似度统计）
python3 asr/tools/speaker/role_identity_probe.py \
  --model shared/models/asr/dingqiao/campplus.onnx \
  --wav meeting.wav --rttm meeting.rttm --cap 4

# 2) 单场 WAV + 简易片段参数（格式 start-end:spk，可复现 #29/#36 三人短句）
python3 asr/tools/speaker/role_identity_probe.py \
  --model shared/models/asr/dingqiao/campplus.onnx \
  --wav issue29_1124.wav --cap 3 \
  --seg 2.56-10.29:赵明 --seg 11.40-16.77:孙丽 --seg 17.32-23.17:周强

# 3) 批量 JSON 清单（可选每条带 probs 字段切 9.92 s 块轨道）
# JSON 格式: [{"name": "case1", "wav": "a.wav", "cap": 3,
#              "segments": [[2.56, 10.29, "A"], ...], "rttm": null, "probs": null}]
python3 asr/tools/speaker/role_identity_probe.py \
  --model shared/models/asr/dingqiao/campplus.onnx \
  --veto-model shared/models/asr/dingqiao/eres2net.onnx \
  --manifest cases.json --out identity_results.json
```

依赖：`sherpa_onnx`、`numpy`（可选 `scipy` 加速匈牙利匹配，无 scipy 时自动回退纯 Python）。
"""

from __future__ import annotations

import argparse
import itertools
import json
import wave
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

import numpy as np

TARGET_SR = 16000
EMBED_MAX_SECONDS = 3.0
MERGE_THRESHOLD = 0.50
DISTINCT_FLOOR = 0.40
OVERLAP_MIN_RATIO = 0.50
SHORT_SEGMENT_SECONDS = 1.0
SORTFORMER_CHUNK_SECONDS = 9.92


def read_wav_16k_mono(path: Path) -> np.ndarray:
    with wave.open(str(path), "rb") as w:
        sr = w.getframerate()
        sw = w.getsampwidth()
        ch = w.getnchannels()
        if sr != TARGET_SR or sw != 2:
            raise SystemExit(f"{path}: 需要 16 kHz / 16-bit PCM WAV（实为 {sr} Hz, {sw * 8}-bit）")
        raw = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2")
        if ch > 1:
            raw = raw.reshape(-1, ch)[:, 0]
        return raw.astype(np.float32) / 32768.0


def read_rttm(path: Path, min_dur: float = 0.5) -> List[Tuple[float, float, str]]:
    segs: List[Tuple[float, float, str]] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) >= 8 and parts[0] == "SPEAKER":
            start, dur, spk = float(parts[3]), float(parts[4]), parts[7]
            if dur >= min_dur:
                segs.append((start, start + dur, spk))
    return sorted(segs)


def parse_seg_arg(text: str) -> Tuple[float, float, str]:
    if ":" not in text or "-" not in text:
        raise SystemExit(f"--seg 格式应为 start-end:spk，收到: {text}")
    span_str, spk = text.rsplit(":", 1)
    a_str, b_str = span_str.split("-", 1)
    a, b = float(a_str), float(b_str)
    if b <= a:
        raise SystemExit(f"片段结束必须大于开始: {text}")
    return a, b, spk.strip()


def slice_center(audio: np.ndarray, start: float, end: float, max_s: float = EMBED_MAX_SECONDS) -> np.ndarray:
    dur = min(end - start, max_s)
    mid_start = start + (end - start - dur) / 2.0
    lo = max(0, int(round(mid_start * TARGET_SR)))
    hi = min(audio.size, int(round((mid_start + dur) * TARGET_SR)))
    return audio[lo:hi]


def extract_sortformer_chunk_tracks(
    probs: np.ndarray, ref_segs: List[Tuple[float, float, str]], chunk_s: float = SORTFORMER_CHUNK_SECONDS
) -> List[Tuple[float, float, str]]:
    """把 Sortformer 帧概率 [T, K] 按 9.92 s 块切分，并按最大重叠映射参考说话人标签。"""
    tracks: List[Tuple[float, float, int]] = []
    num_slots = probs.shape[1]
    for slot in range(num_slots):
        active = probs[:, slot] > 0.5
        i = 0
        n = len(active)
        while i < n:
            if active[i]:
                j = i
                while j < n and active[j]:
                    j += 1
                a, b = i / 100.0, j / 100.0
                c_lo = int(a // chunk_s)
                c_hi = int((b - 1e-6) // chunk_s)
                for c in range(c_lo, c_hi + 1):
                    s, e = max(a, c * chunk_s), min(b, (c + 1) * chunk_s)
                    if e - s >= 0.5:
                        tracks.append((s, e, slot))
                i = j
            else:
                i += 1
    tracks.sort()
    labeled: List[Tuple[float, float, str]] = []
    for a, b, _ in tracks:
        best_spk: Optional[str] = None
        best_ov = 0.0
        for rs, re, spk in ref_segs:
            ov = max(0.0, min(b, re) - max(a, rs))
            if ov > best_ov:
                best_ov, best_spk = ov, spk
        if best_spk is not None:
            labeled.append((a, b, best_spk))
    return labeled


def hungarian_accuracy(truth: Sequence[str], pred: Sequence[int]) -> float:
    if not truth:
        return 0.0
    t_vals = sorted(set(truth))
    p_vals = sorted(set(pred))
    mat = np.zeros((len(t_vals), len(p_vals)), dtype=np.int64)
    t_idx = {v: i for i, v in enumerate(t_vals)}
    p_idx = {v: i for i, v in enumerate(p_vals)}
    for t, p in zip(truth, pred):
        mat[t_idx[t], p_idx[p]] += 1
    try:
        from scipy.optimize import linear_sum_assignment

        r, c = linear_sum_assignment(-mat)
        return float(mat[r, c].sum()) / len(truth)
    except ImportError:
        # 说话人数通常 <= 8，小矩阵直接穷举排列
        rows, cols = mat.shape
        best = 0
        if rows <= cols:
            for perm in itertools.permutations(range(cols), rows):
                s = sum(int(mat[i, perm[i]]) for i in range(rows))
                if s > best:
                    best = s
        else:
            for perm in itertools.permutations(range(rows), cols):
                s = sum(int(mat[perm[j], j]) for j in range(cols))
                if s > best:
                    best = s
        return best / len(truth)


def max_overlap_ratio(a: float, b: float, spans: Sequence[Tuple[float, float]]) -> float:
    dur = max(b - a, 1e-6)
    best = 0.0
    for sa, sb in spans:
        ov = max(0.0, min(b, sb) - max(a, sa))
        if ov > best:
            best = ov
    return best / dur


def assign_identities(
    embeddings: Sequence[np.ndarray],
    spans: Sequence[Tuple[float, float]],
    cap: int,
    merge_thr: float = MERGE_THRESHOLD,
    floor_thr: float = DISTINCT_FLOOR,
    mode: str = "overlap",
    veto_embeddings: Optional[Sequence[np.ndarray]] = None,
    veto_thr: Optional[float] = None,
    veto_top: float = MERGE_THRESHOLD,
    veto_max_identities: Optional[int] = None,
) -> List[int]:
    cents: List[np.ndarray] = []
    v_cents: List[np.ndarray] = []
    counts: List[int] = []
    assigned_spans: List[List[Tuple[float, float]]] = []
    ids: List[int] = []

    for idx, emb in enumerate(embeddings):
        a, b = spans[idx]
        dur = b - a
        best, sc = -1, -1.0
        for k, cv in enumerate(cents):
            s = float(np.dot(cv, emb))
            if s > sc:
                sc, best = s, k

        use_veto = (
            veto_embeddings is not None
            and veto_thr is not None
            and best >= 0
            and (veto_max_identities is None or len(cents) <= veto_max_identities)
        )
        effective_merge = veto_top if use_veto else merge_thr
        veto_ok = True
        if use_veto:
            ve = float(np.dot(v_cents[best], veto_embeddings[idx]))
            veto_ok = ve >= veto_thr

        if best >= 0 and sc >= effective_merge:
            chosen = best
        elif best >= 0 and sc >= floor_thr:
            if mode == "overlap":
                ov_ratio = max_overlap_ratio(a, b, assigned_spans[best])
                allow_band = (ov_ratio >= OVERLAP_MIN_RATIO or dur <= SHORT_SEGMENT_SECONDS) and veto_ok
            else:
                allow_band = veto_ok
            if allow_band or len(cents) >= cap:
                chosen = best
            else:
                cents.append(emb.copy())
                if veto_embeddings is not None:
                    v_cents.append(veto_embeddings[idx].copy())
                counts.append(0)
                assigned_spans.append([])
                chosen = len(cents) - 1
        elif len(cents) < cap:
            cents.append(emb.copy())
            if veto_embeddings is not None:
                v_cents.append(veto_embeddings[idx].copy())
            counts.append(0)
            assigned_spans.append([])
            chosen = len(cents) - 1
        else:
            chosen = best

        cents[chosen] = cents[chosen] * counts[chosen] + emb
        cents[chosen] /= float(np.linalg.norm(cents[chosen])) + 1e-9
        if veto_embeddings is not None:
            v_cents[chosen] = v_cents[chosen] * counts[chosen] + veto_embeddings[idx]
            v_cents[chosen] /= float(np.linalg.norm(v_cents[chosen])) + 1e-9
        counts[chosen] += 1
        assigned_spans[chosen].append((a, b))
        ids.append(chosen)

    return ids


def pairwise_stats(embeddings: Sequence[np.ndarray], truth: Sequence[str]) -> dict:
    same: List[float] = []
    cross: List[float] = []
    cross_pairs: Dict[str, List[float]] = {}
    n = len(embeddings)
    for i in range(n):
        for j in range(i + 1, n):
            s = float(np.dot(embeddings[i], embeddings[j]))
            if truth[i] == truth[j]:
                same.append(s)
            else:
                cross.append(s)
                pair_key = "-".join(sorted((truth[i], truth[j])))
                cross_pairs.setdefault(pair_key, []).append(s)
    return {
        "same_min": round(min(same), 3) if same else None,
        "same_mean": round(float(np.mean(same)), 3) if same else None,
        "cross_max": round(max(cross), 3) if cross else None,
        "cross_mean": round(float(np.mean(cross)), 3) if cross else None,
        "cross_by_pair": {k: round(max(v), 3) for k, v in sorted(cross_pairs.items())},
    }


def make_extractor(model_path: Path, threads: int, provider: str):
    import sherpa_onnx

    cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(
        model=str(model_path), num_threads=threads, provider=provider
    )
    return sherpa_onnx.SpeakerEmbeddingExtractor(cfg)


def compute_emb(extractor, audio: np.ndarray) -> np.ndarray:
    stream = extractor.create_stream()
    stream.accept_waveform(TARGET_SR, audio)
    stream.input_finished()
    v = np.asarray(extractor.compute(stream), dtype=np.float32)
    return v / (float(np.linalg.norm(v)) + 1e-9)


def load_manifest(path: Path) -> List[dict]:
    base = path.parent
    raw = json.loads(path.read_text(encoding="utf-8"))
    items: List[dict] = []
    for entry in raw:
        wav = Path(entry["wav"])
        if not wav.is_absolute():
            wav = base / wav
        rttm = entry.get("rttm")
        if rttm:
            rp = Path(rttm)
            if not rp.is_absolute():
                rp = base / rp
            segs = read_rttm(rp)
        else:
            segs = [(float(a), float(b), str(k)) for a, b, k in entry.get("segments", [])]
        probs_p = entry.get("probs")
        if probs_p:
            pp = Path(probs_p)
            if not pp.is_absolute():
                pp = base / pp
        else:
            pp = None
        items.append({"name": entry["name"], "wav": wav, "cap": int(entry.get("cap", 4)), "segments": segs, "probs": pp})
    return items


def main() -> None:
    ap = argparse.ArgumentParser(description="角色身份（voiceprint 模式）通用离线复现脚本")
    ap.add_argument("--model", type=Path, required=True, help="主声纹模型 ONNX（端侧现用 campplus.onnx）")
    ap.add_argument("--veto-model", type=Path, help="可选：第二声纹模型 ONNX（用于并入带否决对照）")
    ap.add_argument("--manifest", type=Path, help="批量 JSON 清单")
    ap.add_argument("--wav", type=Path, help="单场 WAV")
    ap.add_argument("--rttm", type=Path, help="单场 RTTM 参考标注")
    ap.add_argument("--seg", action="append", default=[], help="单场参考段 start-end:spk（可重复传）")
    ap.add_argument("--probs", type=Path, help="可选：Sortformer 帧概率 .npy，按 9.92 s 块切轨")
    ap.add_argument("--cap", type=int, default=4, help="最大说话人数上限（默认 4）")
    ap.add_argument("--merge-thr", type=float, default=MERGE_THRESHOLD, help="直接并入门限（默认 0.50）")
    ap.add_argument("--floor-thr", type=float, default=DISTINCT_FLOOR, help="并入带下限（默认 0.40）")
    ap.add_argument("--veto-thr", type=float, default=0.30, help="双模型否决门限（默认 0.30）")
    ap.add_argument("--veto-top", type=float, default=0.55, help="双模型否决带上界（默认 0.55）")
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--provider", default="cpu")
    ap.add_argument("--out", type=Path, help="可选：保存评估结果 JSON")
    args = ap.parse_args()

    if not args.model.is_file():
        raise SystemExit(f"主模型不存在: {args.model}")
    if args.veto_model and not args.veto_model.is_file():
        raise SystemExit(f"否决模型不存在: {args.veto_model}")

    cases: List[dict] = []
    if args.manifest:
        cases.extend(load_manifest(args.manifest))
    if args.wav:
        if args.rttm:
            segs = read_rttm(args.rttm)
        elif args.seg:
            segs = [parse_seg_arg(s) for s in args.seg]
        else:
            raise SystemExit("使用 --wav 时必须提供 --rttm 或至少一个 --seg")
        cases.append({"name": args.wav.stem, "wav": args.wav, "cap": args.cap, "segments": segs, "probs": args.probs})
    if not cases:
        raise SystemExit("请提供 --manifest 或 --wav")

    primary_ex = make_extractor(args.model, args.threads, args.provider)
    veto_ex = make_extractor(args.veto_model, args.threads, args.provider) if args.veto_model else None

    summary: List[dict] = []
    print(f"{'录音':22s} {'真人数':>4s} {'legacy':>14s} {'overlap(现行)':>15s} {'同人min':>7s} {'跨人max':>7s} 跨人最像对")
    for c in cases:
        audio = read_wav_16k_mono(c["wav"])
        segs = c["segments"]
        if c["probs"] is not None:
            probs = np.load(str(c["probs"])).astype(np.float32)
            segs = extract_sortformer_chunk_tracks(probs, segs)
        segs = [s for s in segs if s[1] - s[0] >= 0.5]
        if not segs:
            continue

        spans = [(a, b) for a, b, _ in segs]
        truth = [k for _, _, k in segs]
        embs = [compute_emb(primary_ex, slice_center(audio, a, b)) for a, b in spans]
        v_embs = [compute_emb(veto_ex, slice_center(audio, a, b)) for a, b in spans] if veto_ex else None

        ids_legacy = assign_identities(embs, spans, c["cap"], args.merge_thr, args.floor_thr, mode="legacy")
        ids_overlap = assign_identities(embs, spans, c["cap"], args.merge_thr, args.floor_thr, mode="overlap")
        acc_legacy = hungarian_accuracy(truth, ids_legacy)
        acc_overlap = hungarian_accuracy(truth, ids_overlap)
        stats = pairwise_stats(embs, truth)

        entry = {
            "name": c["name"],
            "true_speakers": len(set(truth)),
            "num_segments": len(segs),
            "legacy": {"pred_speakers": len(set(ids_legacy)), "accuracy": round(acc_legacy, 4)},
            "overlap": {"pred_speakers": len(set(ids_overlap)), "accuracy": round(acc_overlap, 4)},
            "pairwise": stats,
        }
        if v_embs is not None:
            ids_veto = assign_identities(
                embs,
                spans,
                c["cap"],
                args.merge_thr,
                args.floor_thr,
                mode="legacy",
                veto_embeddings=v_embs,
                veto_thr=args.veto_thr,
                veto_top=args.veto_top,
                veto_max_identities=2,
            )
            entry["hybrid_veto"] = {
                "pred_speakers": len(set(ids_veto)),
                "accuracy": round(hungarian_accuracy(truth, ids_veto), 4),
            }

        summary.append(entry)
        smin = f"{stats['same_min']:.3f}" if stats["same_min"] is not None else "  —  "
        cmax = f"{stats['cross_max']:.3f}" if stats["cross_max"] is not None else "  —  "
        top_pairs = ", ".join(f"{k}:{v:.3f}" for k, v in sorted(stats["cross_by_pair"].items(), key=lambda kv: -kv[1])[:3])
        print(
            f"{c['name'][:22]:22s} {len(set(truth)):>4d} "
            f"{len(set(ids_legacy)):>2d}人 {acc_legacy * 100:5.1f}%   "
            f"{len(set(ids_overlap)):>2d}人 {acc_overlap * 100:5.1f}%   "
            f"{smin:>7s} {cmax:>7s} {top_pairs}"
        )

    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"\n[saved] {args.out}")


if __name__ == "__main__":
    main()
