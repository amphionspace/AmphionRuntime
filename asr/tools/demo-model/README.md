# asr/tools/demo-model/

这个目录的所有内容（包括 manifest.json / tokens.txt / export_meta.json 等元数据）都不入库。

## 当前中英模型：Police 1.4.0（仅 encoder INT8）

Android/Harmony 打包默认使用上游原包目录
`amphion-zh-en-police-179m-1.4.0-chunk32-lc256-edge-transducer/`。
源包位置和身份固定在
[模型策略](../../../delivery/harmony-dingqiao/delivery/dingqiao_zh_en_model_md5.json)。
按以下命令恢复；`tools/assets/sync.py fetch all` 不包含它。

源包已于 2026-12-02 从华为云 OBS 迁到腾讯云 COS：OBS 桶 `cuhk-anfeiweng-benchmark` 所在账号欠费，
能列目录但下载返回 HTTP 403（InArrearOrInsufficientBalance），旧地址已经拉不下来。两边对象逐字节相同
（151,346,484 字节，SHA-256 `0f46f694…`，同目录另有 `.sha256`）。

```bash
mkdir -p .cache/asr-police-v1.4
ab pull 'icefall-checkpoints-1373259071:icefall/amphion/zh_en/checkpoints/candidate/police-179m-v1.4/onnx/chunk32-lc256/1.4.0/dist/edge-transducer-enc-int8-dec-fp32-join-fp32-chunk32-lc256-1.4.0.tar.gz' \
  .cache/asr-police-v1.4/edge-transducer-enc-int8-dec-fp32-join-fp32-chunk32-lc256-1.4.0.tar.gz
printf '%s  %s\n' \
  0f46f694ee4858f6959b598bd8eb338750b0f1025e39442313db12eb10af36b7 \
  .cache/asr-police-v1.4/edge-transducer-enc-int8-dec-fp32-join-fp32-chunk32-lc256-1.4.0.tar.gz | shasum -a 256 -c -
# 仅在校验成功后解压；已有不同内容时先保留历史候选。
tar -xzf .cache/asr-police-v1.4/edge-transducer-enc-int8-dec-fp32-join-fp32-chunk32-lc256-1.4.0.tar.gz -C asr/tools/demo-model
bash asr/tools/08_pack_harmony_assets.sh --zh-en-only
bash asr/tools/08_pack_sdk_assets.sh --zh-en-only
```

直接使用包内 `encoder.int8.onnx`，不再本地量化。decoder、joiner 和词表也保持原包内容。
两端分别转换为匹配各自 ORT 版本的运行产物。原本地量化脚本
`prepare_police_1_4_int8.py` 仅用于追溯已被否决的历史候选，不参与当前构建。

运行期资源名 `encoder.int8.ort` / `joiner.int8.ort`（Android 加 `.mp3`）沿用历史名称。
encoder 为 INT8，joiner 仍为 FP32，实际身份以打包 manifest 的 `source_name`、源哈希及
[模型策略](../../../delivery/harmony-dingqiao/delivery/dingqiao_zh_en_model_md5.json)为准。

SDK-only ZIP 的 320 MiB 门禁保持不变，须以完整组包产物验证。
精度对照和 Android/Harmony 真机验收均通过后才允许交付，转换或加载成功不能替代验收。

## 为什么

第一性原理：

1. 元数据必须与权重严格配对（sha256 一致）。如果元数据走 git、权重走 CDN，任一侧 bump 都会让另一侧立刻失配 —— 这种"git 已更新但权重还没刷"的中间态没有任何降级方案，调用方只能崩。
2. `manifest.files[].url` 在产线里通常是 `file:///` 私人路径或内部 CDN 域名，留在 git 历史里会泄露内部目录结构与服务发现信息。
3. 模型每次重训都会 bump 全量 sha256，元数据持续写入 git 历史会让 clone / blame 都越来越慢，且这部分历史的"可读价值"为零。

## 怎么填充

### 方式一：拉官方 sherpa-onnx 中英 demo 模型

```bash
bash asr/tools/00_fetch_demo_model.sh           # 仅 prepare
bash asr/tools/00_fetch_demo_model.sh push      # prepare + push 到设备
```

产物落到 `demo-model/zipformer_L_zh_en/`，manifest.json 带 `"lang": "zh-en"`，与 `decode_offline.py` / `decode_streaming.py` 默认 `--model-dir` 以及 sample app MainActivity 的 lang 路由一致。

粤英 (yue-en) 上游没有公开 demo，需自有训练后用方式二填到 `demo-model/yueen/`（`08_pack_sdk_assets.sh` 与 `08_pack_harmony_assets.sh` 的默认目录）。

### 方式二：用自己训练的 ONNX 模型

把训练流水线导出的 `encoder.onnx` / `decoder.onnx` / `joiner.onnx` / `tokens.txt` 放到 `demo-model/<model_id>/` 下，然后跑：

```bash
bash asr/tools/00_push_my_model.sh
```

该脚本会自动构造 `manifest.json`（计算 sha256、填 `model_type` / `lang` / `sample_rate` 等）并按 ModelImporter 约定的路径 push 到设备。

### 方式三：从内部 CDN 拉

工程师内部使用，参见 `docs/eval/WORKFLOW.md`「工程师手册」section。

## 目录命名约定

`demo-model/<model_id>/` 中的 `<model_id>` 字面进 `manifest.json` 的 `model_id` 字段；与 SDK 的 `ModelManager.listLocal()` 强耦合。下游代码默认认这两个名字（与 `manifest.lang` 字段一一对应）：

| 目录 | manifest.lang |
| --- | --- |
| zipformer_L_zh_en | zh-en |
| yueen | yue-en |

如果你换了 model_id，需要同步改 `asr/android/samples/public-demo/src/main/java/com/amphion/asr/sample/MainActivity.kt` 里的 lang 路由逻辑。
