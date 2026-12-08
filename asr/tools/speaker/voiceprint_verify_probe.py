#!/usr/bin/env python3
"""机主识别（目标声纹）离线复现与候选模型对比脚本（对应问题清单第 6、7 条）。

## 功能

1. 支持直接读取 EvalHub/COS 规范的 `target-speaker` 数据集目录（含 `manifest.jsonl`、
   `audio/`、`enroll/`），或读取自定义 `--cases` JSON 清单，或命令行直接传入单条 `--wav` 与
   多份 `--enroll`。
2. 对每个标注片段计算：
   - 整段对注册模板的最大余弦相似度；
   - 1.5 s 滑窗（步长 0.5 s，最小 0.5 s）的最大/最小余弦相似度（贴近端侧流式确认窗）；
   - 可选 `--segment-templates`：复现端侧 2.0 s 窗 / 1.0 s 步分段模板（跳过 RMS < -35 dBFS
     静音块），用于对比整文件模板 vs 分段模板对短指令（如 #97）与非机主短段的影响。
3. 同时传入两个 `--model name=path` 并加 `--rule-sweep` 时，穷举 36 条单阈值/与/或/均值/
   最小值融合规则，直接复现「双模型规则融合无解」结论。

## 用法示例

```bash
# 1) 直接评测从 COS 拉下来的 target-speaker 数据集
python3 asr/tools/speaker/voiceprint_verify_probe.py \
  --model eres2net=shared/models/asr/dingqiao/eres2net.onnx \
  --model campplus=shared/models/asr/dingqiao/campplus.onnx \
  --dataset-dir /path/to/dingqiao-shortcmd-1111@v1-20261208 \
  --segment-templates

# 2) 单条音频 + 三份注册样本 + 手动片段（格式 start-end，可重复传）
python3 asr/tools/speaker/voiceprint_verify_probe.py \
  --model eres2net=shared/models/asr/dingqiao/eres2net.onnx \
  --wav test.wav \
  --enroll near.wav --enroll mid.wav --enroll far.wav \
  --owner 1.36-5.97 --owner 6.48-8.05 \
  --other 9.0-11.33 --other 12.52-15.09

# 3) 批量 JSON 清单 + 36 条双模型融合规则扫描
# JSON 格式: [{"case": "c1", "wav": "a.wav", "enroll": ["n.wav", "m.wav", "f.wav"],
#              "owner": [[1.3, 5.9]], "other": [[9.0, 11.3]]}]
python3 asr/tools/speaker/voiceprint_verify_probe.py \
  --model eres2net=shared/models/asr/dingqiao/eres2net.onnx \
  --model campplus=shared/models/asr/dingqiao/campplus.onnx \
  --cases cases.json --rule-sweep --out scores.json
```

依赖：`sherpa_onnx`、`numpy`。
"""

from __future__ import annotations

import argparse
import itertools
import json
import math
import wave
from pathlib import Path
from typing import Dict, List, Sequence, Tuple

import numpy as np

TARGET_SR = 16000
SEG_WIN_S = 2.0
SEG_HOP_S = 1.0
SEG_MIN_RMS_DBFS = -35.0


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


def rms_dbfs(x: np.ndarray) -> float:
    if x.size == 0:
        return -120.0
    rms = float(np.sqrt(np.mean(x * x)))
    if rms <= 1e-9:
        return -120.0
    return 20.0 * math.log10(rms)


def make_segment_slices(x: np.ndarray) -> List[np.ndarray]:
    """与端侧 SpeakerEnroller.enrollSegmentTemplates 同口径：2 s 窗 / 1 s 步，跳过 < -35 dBFS。"""
    win = int(SEG_WIN_S * TARGET_SR)
    hop = int(SEG_HOP_S * TARGET_SR)
    if x.size <= win:
        return [x] if rms_dbfs(x) >= SEG_MIN_RMS_DBFS else []
    slices: List[np.ndarray] = []
    pos = 0
    while pos + win <= x.size:
        chunk = x[pos : pos + win]
        if rms_dbfs(chunk) >= SEG_MIN_RMS_DBFS:
            slices.append(chunk)
        pos += hop
    return slices


def parse_model_specs(specs: Sequence[str]) -> Dict[str, Path]:
    models: Dict[str, Path] = {}
    for spec in specs:
        if "=" in spec:
            name, path_str = spec.split("=", 1)
        else:
            p = Path(spec)
            name, path_str = p.stem, spec
        p = Path(path_str)
        if not p.is_file():
            raise SystemExit(f"模型文件不存在: {p}")
        models[name.strip()] = p
    if not models:
        raise SystemExit("至少需要传入一个 --model")
    return models


def parse_span(text: str) -> Tuple[float, float]:
    parts = text.split("-", 1)
    if len(parts) != 2:
        raise SystemExit(f"时间段格式应为 start-end（秒），收到: {text}")
    a, b = float(parts[0]), float(parts[1])
    if b <= a:
        raise SystemExit(f"时间段结束必须大于开始: {text}")
    return a, b


def load_cases_from_dataset(dataset_dir: Path) -> List[dict]:
    manifest = dataset_dir / "manifest.jsonl"
    if not manifest.is_file():
        raise SystemExit(f"找不到 manifest.jsonl: {manifest}")
    cases: List[dict] = []
    for line in manifest.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        item = json.loads(line)
        wav_path = dataset_dir / item["audio"]
        spk_audio = item.get("speaker_audio") or {}
        enrolls = [str(dataset_dir / rel) for _, rel in sorted(spk_audio.items())]
        if not enrolls:
            continue
        owner_segs: List[Tuple[float, float]] = []
        other_segs: List[Tuple[float, float]] = []
        segs = (item.get("labels") or {}).get("segments") or []
        for s in segs:
            role = str(s.get("role", "")).lower()
            span = (float(s["start"]), float(s["end"]))
            if role in ("owner", "target"):
                owner_segs.append(span)
            else:
                other_segs.append(span)
        if not owner_segs and not other_segs:
            dur = float(item.get("duration") or 0.0)
            if dur <= 0.0:
                dur = read_wav_16k_mono(wav_path).size / TARGET_SR
            owner_segs.append((0.0, dur))
        cases.append(
            {
                "case": item["id"],
                "wav": str(wav_path),
                "enroll": enrolls,
                "owner": owner_segs,
                "other": other_segs,
            }
        )
    return cases


def load_cases_from_json(cases_path: Path) -> List[dict]:
    raw = json.loads(cases_path.read_text(encoding="utf-8"))
    base = cases_path.parent
    cases: List[dict] = []
    for item in raw:
        wav = Path(item["wav"])
        if not wav.is_absolute():
            wav = base / wav
        enrolls = []
        for ep in item["enroll"]:
            p = Path(ep)
            if not p.is_absolute():
                p = base / p
            enrolls.append(str(p))
        cases.append(
            {
                "case": item["case"],
                "wav": str(wav),
                "enroll": enrolls,
                "owner": [tuple(map(float, seg)) for seg in item.get("owner", [])],
                "other": [tuple(map(float, seg)) for seg in item.get("other", [])],
            }
        )
    return cases


def build_extractors(models: Dict[str, Path], threads: int, provider: str):
    import sherpa_onnx

    extractors = {}
    for name, path in models.items():
        cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(
            model=str(path), num_threads=threads, provider=provider
        )
        extractors[name] = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)
    return extractors


def compute_embedding(extractor, audio: np.ndarray) -> np.ndarray:
    stream = extractor.create_stream()
    stream.accept_waveform(TARGET_SR, audio)
    stream.input_finished()
    vec = np.asarray(extractor.compute(stream), dtype=np.float32)
    return vec / (float(np.linalg.norm(vec)) + 1e-9)


def run_rule_sweep(rows: List[dict], m1: str, m2: str) -> None:
    own = [r for r in rows if r["label"] == "owner"]
    oth = [r for r in rows if r["label"] == "other"]
    if not own or not oth:
        print("\n[rule-sweep] 需要同时包含 owner 与 other 片段才能做规则扫描。")
        return

    def eval_rule(pred):
        acc = [r for r in own if pred(r)]
        rej = [r for r in oth if not pred(r)]
        miss = [f"{r['case']}@{r['begin']:.1f}" for r in own if not pred(r)]
        leak = [f"{r['case']}@{r['begin']:.1f}" for r in oth if pred(r)]
        return len(acc), len(own), len(rej), len(oth), miss, leak

    rules = []
    for t1 in (0.30, 0.35, 0.40, 0.45):
        rules.append((f"{m1}>={t1}", lambda r, t=t1: r[m1] >= t))
    for t2 in (0.25, 0.30, 0.35, 0.40, 0.45):
        rules.append((f"{m2}>={t2}", lambda r, t=t2: r[m2] >= t))
    for t1, t2 in itertools.product((0.30, 0.35, 0.40), (0.25, 0.30, 0.35, 0.40)):
        rules.append((f"{m1}>={t1} AND {m2}>={t2}", lambda r, a=t1, b=t2: r[m1] >= a and r[m2] >= b))
    for t1, t2 in itertools.product((0.35, 0.40, 0.45), (0.30, 0.35, 0.40)):
        rules.append((f"{m1}>={t1} OR {m2}>={t2}", lambda r, a=t1, b=t2: r[m1] >= a or r[m2] >= b))
    for t in (0.30, 0.35, 0.40):
        rules.append((f"mean({m1},{m2})>={t}", lambda r, th=t: (r[m1] + r[m2]) / 2.0 >= th))
    for t in (0.25, 0.30, 0.35):
        rules.append((f"min({m1},{m2})>={t}", lambda r, th=t: min(r[m1], r[m2]) >= th))

    print(f"\n=== 36 条融合规则扫描（整段分，{m1} vs {m2}）===")
    for name, fn in rules:
        a, na, rj, nr, miss, leak = eval_rule(fn)
        print(f"{name:28s} 机主 {a}/{na}  非机主拒 {rj}/{nr}  漏拒:{miss}  放过:{leak}")


def main() -> None:
    ap = argparse.ArgumentParser(description="机主识别（目标声纹）通用离线复现脚本")
    ap.add_argument("--model", action="append", required=True, help="模型规格 name=path.onnx（可传多个）")
    ap.add_argument("--dataset-dir", type=Path, help="EvalHub/COS target-speaker 数据集目录")
    ap.add_argument("--cases", type=Path, help="自定义批量 cases JSON 清单路径")
    ap.add_argument("--wav", type=Path, help="单条待测 WAV（与 --enroll 搭配）")
    ap.add_argument("--enroll", action="append", default=[], help="单条模式下的注册 WAV（可多次传）")
    ap.add_argument("--owner", action="append", default=[], help="机主片段 start-end（秒，可多次传）")
    ap.add_argument("--other", action="append", default=[], help="非机主片段 start-end（秒，可多次传）")
    ap.add_argument("--win-s", type=float, default=1.5, help="滑窗长度（秒，默认 1.5）")
    ap.add_argument("--hop-s", type=float, default=0.5, help="滑窗步长（秒，默认 0.5）")
    ap.add_argument("--segment-templates", action="store_true", help="同时计算端侧 2s/1s 分段模板最大余弦")
    ap.add_argument("--rule-sweep", action="store_true", help="传入 2 个模型时执行 36 条融合规则扫描")
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--provider", default="cpu")
    ap.add_argument("--out", type=Path, help="可选：保存逐段打分 JSON")
    args = ap.parse_args()

    models = parse_model_specs(args.model)
    cases: List[dict] = []
    if args.dataset_dir:
        cases.extend(load_cases_from_dataset(args.dataset_dir))
    if args.cases:
        cases.extend(load_cases_from_json(args.cases))
    if args.wav:
        if not args.enroll:
            raise SystemExit("使用 --wav 时必须至少提供一个 --enroll")
        own = [parse_span(s) for s in args.owner]
        oth = [parse_span(s) for s in args.other]
        if not own and not oth:
            dur = read_wav_16k_mono(args.wav).size / TARGET_SR
            own = [(0.0, dur)]
        cases.append(
            {
                "case": args.wav.stem,
                "wav": str(args.wav),
                "enroll": args.enroll,
                "owner": own,
                "other": oth,
            }
        )
    if not cases:
        raise SystemExit("请指定 --dataset-dir、--cases 或 --wav")

    extractors = build_extractors(models, args.threads, args.provider)
    model_names = list(models.keys())
    rows: List[dict] = []

    for c in cases:
        audio = read_wav_16k_mono(Path(c["wav"]))
        enroll_waves = [read_wav_16k_mono(Path(p)) for p in c["enroll"]]
        whole_tpls: Dict[str, List[np.ndarray]] = {}
        final_tpls: Dict[str, List[np.ndarray]] = {}
        for name in model_names:
            ex = extractors[name]
            wt = [compute_embedding(ex, w) for w in enroll_waves]
            whole_tpls[name] = wt
            if args.segment_templates:
                st = [compute_embedding(ex, sl) for w in enroll_waves for sl in make_segment_slices(w)]
                final_tpls[name] = wt + st

        for label, segs in (("owner", c["owner"]), ("other", c["other"])):
            for a, b in segs:
                lo = max(0, int(round(a * TARGET_SR)))
                hi = min(audio.size, int(round(b * TARGET_SR)))
                seg = audio[lo:hi]
                if seg.size < int(0.3 * TARGET_SR):
                    continue
                row: dict = {
                    "case": c["case"],
                    "label": label,
                    "begin": round(a, 2),
                    "end": round(b, 2),
                    "dur": round(b - a, 2),
                }
                for name in model_names:
                    ex = extractors[name]
                    e = compute_embedding(ex, seg)
                    row[name] = round(max(float(np.dot(t, e)) for t in whole_tpls[name]), 3)
                    if args.segment_templates:
                        row[f"{name}_segtpl"] = round(
                            max(float(np.dot(t, e)) for t in final_tpls[name]), 3
                        )
                    ws: List[float] = []
                    dur = b - a
                    t0 = a + args.win_s
                    while t0 <= b + 1e-6 or (not ws and dur < args.win_s):
                        wlo = max(0, int(round(max(a, t0 - args.win_s) * TARGET_SR)))
                        whi = min(audio.size, int(round(min(b, t0) * TARGET_SR)))
                        win_wav = audio[wlo:whi]
                        if win_wav.size >= int(0.5 * TARGET_SR):
                            we = compute_embedding(ex, win_wav)
                            ws.append(max(float(np.dot(t, we)) for t in whole_tpls[name]))
                        if dur < args.win_s:
                            break
                        t0 += args.hop_s
                    row[f"{name}_win_max"] = round(max(ws), 3) if ws else None
                    row[f"{name}_win_min"] = round(min(ws), 3) if ws else None
                rows.append(row)

    header = [f"{'case':24s}", f"{'label':6s}", f"{'区间(s)':13s}"]
    for name in model_names:
        header.extend([f"{name:8s}", f"{name[:4]}_wmax", f"{name[:4]}_wmin"])
        if args.segment_templates:
            header.append(f"{name[:4]}_seg")
    print(" ".join(header))
    for r in rows:
        cols = [f"{r['case'][:24]:24s}", f"{r['label']:6s}", f"{r['begin']:5.2f}-{r['end']:5.2f}"]
        for name in model_names:
            cols.append(f"{r[name]:8.3f}")
            cols.append(f"{(r[f'{name}_win_max'] or 0.0):9.3f}")
            cols.append(f"{(r[f'{name}_win_min'] or 0.0):9.3f}")
            if args.segment_templates:
                cols.append(f"{r[f'{name}_segtpl']:8.3f}")
        print(" ".join(cols))

    if args.rule_sweep and len(model_names) >= 2:
        run_rule_sweep(rows, model_names[0], model_names[1])

    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(rows, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"\n[saved] {args.out}")


if __name__ == "__main__":
    main()
