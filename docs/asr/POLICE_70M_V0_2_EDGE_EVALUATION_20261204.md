# 端侧候选模型 police-70m 0.2.0（Flow AF-336）接入与真机对比评测

**日期**：2026-12-04 　**结论**：**暂不替换 1.4.0**。70M 在速度、内存上收益明确（CPU 时间约 −25%～−35%，RSS 约 −110 MiB，包体 58 vs 144 MiB），
但在鼎桥基线真人 PTT 警务指令录音（test-eval 已发布，166 条，四轮人工复核版本结论一致）和客户复测录音上错误率约为 1.4.0 的 **两倍**，与算法侧「警务 V6 0.68% 对 2.25%」的结论相反。
算法侧只在合成/评测集上评过（档案自述），没有真人录音。建议算法侧用 test-eval 上的真人集（police-cmd 166/137 条 + 客户复测 65 条，引用见第 6 节）复评后再议转正。

证据目录：`~/amphion-evidence/20261204-police-70m-v0.2/`（本机）。

## 1. 候选包

| 项 | 1.4.0（现产，179M） | 0.2.0（候选，70M） |
|:-|:-|:-|
| 源包 | `edge-transducer-enc-int8-dec-fp32-join-fp32-chunk32-lc256-1.4.0.tar.gz`，SHA-256 `0f46f694…` | 同名 `…-0.2.0.tar.gz`，60,798,374 B，SHA-256 `5b34a981…`（与 Flow 档案一致） |
| 模型 ID | `amphion-zh-en-police-179m` | `amphion-zh-en-police-70m` |
| encoder / decoder / joiner | INT8 161 MB / FP32 17 MB / FP32 16 MB | INT8 70 MB / FP32 5 MB / FP32 4 MB |
| 词表 | BBPE 8000 | **BBPE 2000**（`tokens.txt` 24 965 B，自带 `bbpe.vocab`） |
| 来源 | COS `candidate/police-179m-v1.4/…` | COS `candidate/police-70m-v0.2/…`，`package-index.json` 核对一致 |

热词：两端 SDK 在运行时用包内 `bbpe.vocab`（sherpa ssentencepiece 文本词表）把热词切成 token，不预编码，换包即生效；
宿主侧 A/B 显示 370 条预置热词对 70M 同样起作用（去掉热词 CER 38.3% → 加上 28.7%），不是编码问题。
预置热词池 370 条（`hotwords.json` terms→plate→station 去重）SHA-256 `b45d189b…`，与算法侧评测用表完全一致。

## 2. 接入方式（代码改动，均已在本仓库）

- 模型身份策略改为**可切换**：`delivery/harmony-dingqiao/delivery/verify_dingqiao_model_md5.py` 源包名由写死 `…-1.4.0.tar.gz` 改为同架构正则
  （`enc-int8-dec-fp32-join-fp32-chunk32-lc256-<semver>`），新增策略 `dingqiao_police70m_model_md5.json`。
- 鸿蒙：`verify_demo_inputs.sh` 读 `DINGQIAO_MODEL_MD5_POLICY`；安卓 Demo：`-PdingqiaoModelMd5Policy=<json>`。
- 出包：`ZH_EN_DIR=<70m 目录> bash asr/tools/08_pack_{sdk,harmony}_assets.sh --zh-en-only` → 鸿蒙 `DINGQIAO_MODEL_MD5_POLICY=… build_install_smoke.sh`，
  安卓 `gradlew … -PdingqiaoModelMd5Policy=…`。两端资产目录是共享的，出完候选后要重新 pack 1.4.0 恢复（本轮已恢复，两台机也装回 1.4.0）。
- SDK 逐字节装载正常：ORT 转换、manifest v2、9 个模型资产校验、HAP/APK 身份校验全部通过；两端冷加载、识别、端点、收尾均无错误（下表 errors=0）。

## 3. 识别结果与服务器侧一致性

服务器侧参考：宿主 `sherpa-onnx` 1.12.32（pip 上游，算法侧用 1.13.1）+ SDK 同配置（`modified_beam_search`、`max_active_paths 8`、370 热词 @1.0、
`bbpe` 建模单元、20 ms 分块、补 1 s 静音），脚本 `host/host_decode.py`。设备侧为 SDK Demo 实机回放（20 ms 实时喂入）。

逐句归一化文本（去标点）与宿主完全相同的比例：

| 集 | 平台 | 1.4.0 | 0.2.0 |
|:-|:-|:-|:-|
| 警务真人 human01（166 条） | 安卓 BRA-AL00 | 143/166 | 136/166 |
| 警务真人 human01（83 条载体子集） | 鸿蒙 Mate 80 | 71/83 | 69/83 |
| AISHELL-3 热词 60 条 | 安卓 | 52/60 | — |

两个模型的一致率相当；不一致的都是 beam 擦边句（ORT 版本、端侧警务后处理/ITN 如 `E 警保`→`e警保`），**没有 70M 特有的集成异常**。

## 4. 精度（CER %，越低越好；括号为整句全对率）

宿主侧（服务器口径），两模型同配置：

| 测试集 | 条数 | 1.4.0 | 0.2.0 |
|:-|-:|:-|:-|
| 警务 PTT 真人 police-cmd human01（166 条全集） | 166 | 15.29（71.1%） | **28.65**（53.6%） |
| 警务 PTT 真人 police-cmd human02（同 166 条，复核第 2 轮） | 166 | 15.11（71.1%） | **28.65**（53.6%） |
| 警务 PTT 真人 police-cmd human03（第 3 轮，去 14 条听不清） | 152 | 12.57（75.0%） | **26.10**（57.2%） |
| 警务 PTT 真人 police-cmd human04（第 4 轮，再去 15 条；ae 登记版） | 137 | 11.37（76.6%） | **23.58**（60.6%） |
| AISHELL-3 热词 60 条 | 60 | 3.53（73.3%） | 5.15（61.7%） |
| 警务 V6 验收集 · 合成 TTS（算法侧口径集） | 3773 | 1.32（93.2%） | **0.09**（99.4%）—— 与算法侧档案 0.09% 一致 |
| 警务 UI 指令 · 合成 | 553 | 1.53（91.1%） | 1.46（90.8%） |
| 警务鲁棒集 · 合成加噪 | 320 | 5.12（40.3%） | 3.91（49.4%） |
| 客户复测录音 jyjy-customer-retest（真人，11-18） | 65 | 16.36（70.8%） | **26.06**（55.4%） |
| 安卓多采集源真人集 source-types（11-18） | 78 | 17.72（46.2%） | 17.72（53.8%） |

**真人集口径补正（12-04）**：human01～human04 **不是四位录音人**，而是 test-eval（EvalHub）上同一批 166 条鼎桥基线 PTT 录音
（`asr/dingqiao-asr-police-cmd`，来源 dingqiao-eval-dataset-20260930，smartChatPtt 录音）的四轮人工复核版本：02 在 01 上复听 5 条，
03 去掉 14 条听不清（152），04 再去 15 条（137）；同 ID 音频逐字节相同。真人 PTT 去重后为 166 + 客户复测 65 = 231 条，不是 621 条。
每版只有 39～46 条参考经人工核验，其余为按《警言警语 V6.0》机器对齐的参考。只看人工核验样本，差距更大：

| 测试集（仅人工核验样本，宿主） | 条数 | 1.4.0 | 0.2.0 |
|:-|-:|:-|:-|
| police-cmd human01 | 46 | 31.85 | **53.33** |
| police-cmd human04 | 39 | 15.25 | **31.36** |
| 客户复测 customer-retest | 30 | 18.33 | **33.33** |
| source-types（通用句，非警务术语） | 75 | 17.74 | 17.79 |

**读法**：合成集上 0.2.0 全面领先，且验收集 0.09% 与算法侧档案逐字相同，说明算法侧结论在合成/TTS 分布上成立；
一到真人录音（police-cmd 真人 PTT + 客户复测录音）就反转为 1.4.0 的约两倍错误率，错的恰是情指中心、处警反馈、缉枪、见警率这类
警务术语。70M 警务微调很可能过拟合了合成 V6 分布。

真机：

| 集 / 平台 | 1.4.0 | 0.2.0 |
|:-|:-|:-|
| 警务真人 human01 · 安卓 | 13.53（74.1%） | **26.36**（58.4%） |
| 警务真人 human01（83 条）· 鸿蒙 | 13.42（75.9%） | **26.51**（59.0%） |
| AISHELL-3 60 条 · 安卓 | 5.15（68.3%） | 7.07（56.7%） |
| AISHELL-3 12 条 · 鸿蒙 | 2.50 | 2.50 |

典型错例（真人集，两端一致）：情指中心→「停止中心／林子中心」，处警反馈→「不仅反馈」，缉枪→「一枪／机枪」，见警率→「因警力／应勤」，
摸排→「OR PAIN」，e警保→「一警保」。这些都是 1.4.0 在热词下能命中的警务术语。

## 5. 实时率、时延、内存、功耗

| 指标 | 安卓 BRA-AL00 1.4.0 | 安卓 0.2.0 | 鸿蒙 Mate 80 1.4.0 | 鸿蒙 0.2.0 |
|:-|:-|:-|:-|:-|
| RTF（解码/音频，均值 / p95） | 0.93 / 1.02 | **0.80 / 0.87** | —（Demo 不打 UTTERANCE） | — |
| CPU 时间 / 音频时长（功耗代理） | 1.50 | **0.97**（−35%） | 单核等效 122% | **93%**（−24%） |
| 首结果时延 p50 / p95 | 1688 / 1760 ms | 1602 / 1676 ms | 1146 / 1326 ms（语音起→首结果） | 1007 / 1172 ms |
| finish→last p50 / p95 | — | — | 423 / 558 ms | **216 / 337 ms** |
| 进程 RSS 峰值 | 550 MB | **440 MB** | 417 MiB | **299 MiB** |
| 电池功率均值（插 USB，仅相对） | — | — | −426 mW | −345 mW |
| 原生流残留 / 错误 | 0 / 0 | 0 / 0 | 0 / 0 | 0 / 0 |

安卓 CPU 为宿主采样 `/proc/<pid>/stat` 的 utime+stime 累计；鸿蒙为载体 1 Hz 采样。两台机都插着 USB，电池电流不可当绝对功耗，只作同条件相对比较
（与 10-26 四川话候选评测口径相同）。AISHELL-3 语料上安卓 CPU 时间 1.23 → 0.83（−33%），结论一致。

## 6. 判定与建议

1. **不转正、不随 0.3.32/0.3.14 交付。** 真人警务指令上 CER 翻倍、术语命中显著下降，客户场景（警务指令 PTT）正是它最差的地方；速度/内存收益不足以抵消。
2. **复评请求（已评论到 AF-336）**：真人集均已在 test-eval（EvalHub）发布并自动登记到 ae，请算法侧直接取用复评 0.2.0 与 1.4.0：
   `asr/dingqiao-asr-police-cmd@20261020-jyjy-v6-human04`（137 条；`…-human01` 为 166 条全集）、`asr/dingqiao-jyjy-customer-retest@v1-20261118`（65 条）、
   `asr/dingqiao-android-source-types@v1-20261118`（78 条）；ae 登记 `evalhub/asr.dingqiao-asr-police-cmd@v1-20261028`、
   `evalhub/asr.dingqiao-jyjy-customer-retest@v1-20261118`、`evalhub/asr.dingqiao-android-source-types@v1-20261118`（`ae eval-sets list --project evalhub` 可列）；
   原件在 COS `anfeiweng-audiollm-resource-1373259071:amphion-eval/datasets/asr/<ID@版本>/`（dataset.yaml、manifest.jsonl、audio/、files.json）。
   人工核验条数有限（39～46 / 30 / 75），复评时按 `annotation.status` 分开报；若合成 V6 上 0.2.0 领先而真人上落后，说明 V6 微调数据与真人分布有差，需要补真人数据或做数据增广。
3. 接入链路已打通并可复用：换策略文件 + `ZH_EN_DIR` 即可对任何同架构候选出包测评；本次所有产物（70M HAP/APK、报告、逐句文本）在证据目录。
4. 「记录仪亮度调到最暗」误识为「最亮」的已知问题本轮语料未覆盖，未验证。
