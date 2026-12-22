#!/usr/bin/env python3
"""逐 token 声学打分：同一段音频上，正确写法与误识写法，模型更相信哪一个？

## 为什么需要它

一个词在端侧识别不出来，可能是两种完全不同的情况：

1. **差一点**——正确写法的声学分只略低于误识写法。这种可以靠热词加分、加宽 beam、候选重排救回来。
2. **模型明确更相信错的**——正确写法的声学分显著低。这种在解码侧**没有任何办法**：加分、加宽
   beam、声学门槛、候选重排、二次校验、关键词检测，全都要向同一个声学模型要分。

区分这两种的唯一办法是直接看声学分。`get_result_all().ys_probs` 给的是**只含声学模型**的逐 token
对数概率（不含热词加分、不含语言模型），所以可以用它直接比。

2026-12-02 我们用它定了「警务术语在端侧救不回来」这个结论：

| 音频 | 正确写法 | 误识写法 | 差距 |
|:-|:-|:-|:-|
| PTT「拘传」 | 拘传 −8.67 | 渔船 −2.57 | 正确写法低 6.1 nats |
| PTT「缉枪」 | 缉枪 | 一瞧 | 更大，12 分热词加分也翻不过 |
| #99「倪凯」 | 倪凯 | 你开 | 更大，同上 |

差 6 nats 意味着声学模型给正确写法的概率低了约 450 倍。所以这类问题只能靠补训声学模型解决。

## 怎么用

```
# 单条
python3 acoustic_probe.py --model-dir <v1.4.0 目录> --wav a.wav --word 拘传

# 只看音频里的一段（秒）
python3 acoustic_probe.py --model-dir <目录> --wav a.wav --word 拘传 --begin 7.3 --end 12.5

# 批量：清单每行「wav<TAB>正确写法」或「wav<TAB>起<TAB>止<TAB>正确写法」，# 开头是注释
python3 acoustic_probe.py --model-dir <目录> --pairs cases.tsv
```

依赖 `sherpa_onnx`（pip 版即可）与 numpy。模型目录里要有 `tokens.txt`、`encoder.int8.onnx`、
`decoder.onnx`、`joiner.onnx`、`bbpe.vocab`。本机装在 `.venv-speaker`：

```
.venv-speaker/bin/python3 asr/tools/hotwords/acoustic_probe.py --model-dir \
  build/amphion-offline-asr-model-zh-en-20261110/models/zh-en/v1.4.0 --wav a.wav --word 拘传
```

某些环境下 `sherpa_onnx` 的 onnxruntime 动态库要先预加载（装在非标准前缀时），用
`--pypkg <site-packages 目录>` 指定。

## 怎么读结果

- `命中=是`：高分热词下模型输出了正确写法，说明只差加分能解决；**差距越接近 0，越是「差一点」**。
- `命中=否`：连 12 分热词都压不过去，解码侧无解。此时 `差距` 的绝对值就是要靠训练补多少。
- 差距为正且命中：正确写法本来声学分就不低，很可能是 beam 太窄或上下文问题，不是模型能力问题。

- **两次解码逐字相同、差距正好 0.00**：热词连 beam 都没进去（首字加分被补丁 0037 封顶在 1.0，
  不够把它从剪枝里救出来）。这比「进了 beam 但分不够」更糟，同样只能靠训练。

两次解码的 token 序列长度不同时，只比对前 N 个 token（N 取两边较短的那个，最多 6），因为争议
通常在词首；想看全句就加 `--tokens 0`。

## 数值随构建变，只能同构建内横向比

`ys_probs` 的绝对值取决于 onnxruntime 版本与构建方式。同一段「拘传」音频：12-02 的主机实验构建
（静态链接 onnxruntime）给 −8.67 对 −2.57（差 6.1），12-08 的 pip sherpa 1.12.32 给 −8.15 对 −2.66
（差 5.49）。**结论（正确写法明显更低）不变，但不要跨构建比绝对值**；要对比就在同一个构建里跑
基线和候选。基线结果见同目录的 `acoustic_probe_baseline.md`。
"""
import argparse
import ctypes
import glob
import os
import sys
import tempfile
import wave


def preload_onnxruntime(pypkg):
    """非标准前缀装的 sherpa_onnx 要先把 onnxruntime 动态库 RTLD_GLOBAL 预加载，否则缺符号。"""
    if not pypkg:
        return
    sys.path.insert(0, pypkg)
    for pattern in ("libonnxruntime*.dylib", "libonnxruntime*.so*"):
        for lib in glob.glob(os.path.join(pypkg, "sherpa_onnx", "lib", pattern)):
            try:
                ctypes.CDLL(lib, mode=ctypes.RTLD_GLOBAL)
            except OSError:
                pass


def read_wav(path, begin=None, end=None):
    import numpy as np
    with wave.open(path) as w:
        if w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise SystemExit("%s 不是 16 位单声道 wav" % path)
        rate = w.getframerate()
        samples = np.frombuffer(w.readframes(w.getnframes()), "<i2").astype(np.float32) / 32768.0
    lo = int((begin or 0) * rate)
    hi = int(end * rate) if end else None
    return rate, samples[lo:hi]


def make_recognizer(model_dir, words, score, threads):
    import sherpa_onnx
    m = lambda name: os.path.join(model_dir, name)  # noqa: E731
    kw = {}
    tmp = None
    if words:
        tmp = tempfile.NamedTemporaryFile("w", suffix=".txt", encoding="utf-8", delete=False)
        tmp.write("\n".join(words) + "\n")
        tmp.close()
        kw = dict(hotwords_file=tmp.name, hotwords_score=score)
    rec = sherpa_onnx.OnlineRecognizer.from_transducer(
        tokens=m("tokens.txt"), encoder=m("encoder.int8.onnx"), decoder=m("decoder.onnx"),
        joiner=m("joiner.onnx"), num_threads=threads, decoding_method="modified_beam_search",
        max_active_paths=8, modeling_unit="bbpe", bpe_vocab=m("bbpe.vocab"), **kw)
    return rec, tmp.name if tmp else None


def decode(rec, rate, samples):
    import numpy as np
    stream = rec.create_stream()
    stream.accept_waveform(rate, samples)
    # 末尾补一秒静音，让最后一个词走完端点
    stream.accept_waveform(rate, np.zeros(rate, np.float32))
    stream.input_finished()
    while rec.is_ready(stream):
        rec.decode_stream(stream)
    out = rec.get_result_all(stream)
    return out.text, list(out.tokens), list(out.ys_probs)


def probe(model_dir, path, word, begin, end, score, threads, n_tokens):
    rate, samples = read_wav(path, begin, end)
    if not samples.size:
        raise SystemExit("%s 在 %s~%s 这段没有采样点" % (path, begin, end))
    plain, tmp_a = make_recognizer(model_dir, None, 0.0, threads)
    boosted, tmp_b = make_recognizer(model_dir, [word], score, threads)
    try:
        text_a, _, probs_a = decode(plain, rate, samples)
        text_b, _, probs_b = decode(boosted, rate, samples)
    finally:
        for p in (tmp_a, tmp_b):
            if p:
                os.unlink(p)
    n = min(len(probs_a), len(probs_b))
    if n_tokens:
        n = min(n, n_tokens)
    sum_a, sum_b = sum(probs_a[:n]), sum(probs_b[:n])
    return {
        "wav": path, "word": word, "tokens_compared": n,
        "plain_text": text_a, "boosted_text": text_b,
        "plain_sum": sum_a, "boosted_sum": sum_b, "gap": sum_b - sum_a,
        "plain_probs": [round(v, 2) for v in probs_a[:n]],
        "boosted_probs": [round(v, 2) for v in probs_b[:n]],
        "hit": word in text_b,
    }


def report(r):
    print("\n== %s  正确写法「%s」" % (os.path.basename(r["wav"]), r["word"]))
    print("   无热词    「%s」  前 %d token 声学分和 %+.2f  %s"
          % (r["plain_text"], r["tokens_compared"], r["plain_sum"], r["plain_probs"]))
    print("   高分热词  「%s」  前 %d token 声学分和 %+.2f  %s"
          % (r["boosted_text"], r["tokens_compared"], r["boosted_sum"], r["boosted_probs"]))
    print("   差距（正确写法 − 无热词结果）= %+.2f    命中=%s" % (r["gap"], "是" if r["hit"] else "否"))
    if not r["hit"]:
        print("   → 连 %s 分热词都没压过去：解码侧无解，差距的绝对值就是要靠训练补的量" % r.get("score", "高"))


def load_pairs(path):
    cases = []
    with open(path, encoding="utf-8") as f:
        for lineno, line in enumerate(f, 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) == 2:
                cases.append((parts[0], None, None, parts[1]))
            elif len(parts) == 4:
                cases.append((parts[0], float(parts[1]), float(parts[2]), parts[3]))
            else:
                raise SystemExit("%s 第 %d 行要么 2 列要么 4 列：%s" % (path, lineno, line))
    return cases


def main():
    ap = argparse.ArgumentParser(description="比较正确写法与误识写法的逐 token 声学分")
    ap.add_argument("--model-dir", required=True, help="含 tokens.txt / encoder.int8.onnx / bbpe.vocab 的模型目录")
    ap.add_argument("--wav")
    ap.add_argument("--word", help="正确写法（会被当成热词高分加权）")
    ap.add_argument("--begin", type=float, help="只看这一段，起（秒）")
    ap.add_argument("--end", type=float, help="只看这一段，止（秒）")
    ap.add_argument("--pairs", help="批量清单：每行 wav<TAB>写法，或 wav<TAB>起<TAB>止<TAB>写法")
    ap.add_argument("--score", type=float, default=12.0, help="热词分，默认 12.0（远高于上限，用来证明加分无效）")
    ap.add_argument("--threads", type=int, default=2)
    ap.add_argument("--tokens", type=int, default=6, help="只比前几个 token，0 表示整句，默认 6")
    ap.add_argument("--pypkg", help="site-packages 目录，sherpa_onnx 装在非标准前缀时要给")
    a = ap.parse_args()

    preload_onnxruntime(a.pypkg)
    if a.pairs:
        cases = load_pairs(a.pairs)
    elif a.wav and a.word:
        cases = [(a.wav, a.begin, a.end, a.word)]
    else:
        raise SystemExit("要么给 --wav 与 --word，要么给 --pairs")

    worse = 0
    for path, begin, end, word in cases:
        r = probe(a.model_dir, path, word, begin, end, a.score, a.threads, a.tokens)
        r["score"] = a.score
        report(r)
        if not r["hit"]:
            worse += 1
    print("\n共 %d 条，其中 %d 条连 %s 分热词都压不过去（解码侧无解，要靠训练）" % (len(cases), worse, a.score))


if __name__ == "__main__":
    main()
