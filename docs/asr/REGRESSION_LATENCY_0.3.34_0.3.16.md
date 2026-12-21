# 鸿蒙 0.3.34 / 安卓 0.3.16 交付候选回归与时延报告

日期：2026-12-13。分支 `perf/asr-latency-engineering`。基线为 main `6fcc5f99`（鸿蒙 0.3.33 SDK、安卓 0.3.15），新包为本分支交付候选：鸿蒙 `8bb2fb0d`、安卓 `8ccf143e`。安卓回归载体按 `b7f9a179` 构建；其后两处 CI 修复（R8 保留 `AsrCpuPlacement`、补丁 0040 同步 Kotlin 参考文件）不改运行逻辑，`libsherpa-onnx-jni.so` 只有源码路径字符串不同，代码段等价，故回归证据沿用。补丁 0040 的这次变更不进入鸿蒙编译。两端各在一台固定测试机上，基线与新包同机、同语料、同参数、交替或背靠背运行。

改动内容与实验过程见 [首包/尾包时延拆分](LATENCY_FIRST_TAIL_PACKET_20261212.md) 第 7 节。

## 结论

| 平台 | 功能回归 | 识别结果 | 时延与算力 |
| --- | --- | --- | --- |
| 安卓 0.3.16 | 无新增失败 | 亮屏 32/32、息屏 6/6 与基线逐字一致 | 尾包普通 −146 ms、机主 −224 ms，首包 −63~76 ms；息屏尾包 −222 ms；CPU 亮屏 −3~11%、息屏 138% → 92% |
| 鸿蒙 0.3.34 | 19 个功能模式 + finish 两个子模式全部 PASS；息屏 32/32 complete | 普通 30/32、机主 30/30、息屏 32/32 一致；PTT 166 条错字率 14.24% → 13.53% | 尾包普通 −71 ms、PTT p50 −63 ms，首包 −43~49 ms；CPU −1~7% |

两端未发现功能或效果回退。鸿蒙息屏无收益也无退化（见下）；低端机未测，是合入前阻断项。

## 安卓 0.3.16

载体：同一 Demo 的 debug + androidTest 包，JNI 与交付包逐字节一致。新包实测回调、解码、后处理线程均绑在 CPU 4–11，基线不限。

### 时延（亮屏，16 条 × 2 遍）

| 场景 | 指标 | 基线 | 新包 |
| --- | --- | --- | --- |
| 普通 | 尾包中位 | 408 ms | **262 ms** |
| 普通 | 首包中位 | 1722 ms | **1646 ms** |
| 普通 | 进程 CPU | — | **−11.4%** |
| 机主 | 尾包中位 | 740 ms | **516 ms** |
| 机主 | 首包中位 | 1709 ms | **1646 ms** |
| 机主 | 进程 CPU | — | **−3.4%** |

识别文本两种模式各 16/16 逐字一致。

### 息屏（32 s 长语音，开始 5 s 后灭屏，3 轮 × 2 遍）

| 指标 | 基线 | 新包 |
| --- | --- | --- |
| 尾包中位 / 均值 | 950 / 947 ms | **728 / 735 ms** |
| 尾包最大 | 1346 ms | **788 ms** |
| 进程 CPU | 138% | **92%** |
| 识别文本 | — | 6/6 逐字一致 |

灭屏状态已确认（`mWakefulness=Asleep`，进程 cpuset `/foreground`）。

### 功能

- #98 客户录音并发压测（5 轮）：机主漏句 0、旁人漏进 0、生命周期全部正确；尾包均值 474 ms、最大 520 ms，与同二进制上一轮（均值 492 ms）一致。
- Demo 仪器化测试 15 类，两个包逐类对照：9 类两边都通过；6 类两边都失败且失败数相同（`DqSdkCornerCaseTest` 1、`DingqiaoFinishFlushRegressionTest` 1、`DingqiaoVadPendingSpeechInstrumentedTest` 1、`DingqiaoVadNativeStateInstrumentedTest` 1、`DqVoiceprintTest` 4、`EncoderIdleGateInstrumentedTest` 1），是载体缺测试素材或参数，与本次改动无关。
- 交付包（`8ccf143e`）从最终 ZIP 解出后静态检查、APK 签名、真机安装均 PASS；包内 Demo 源码独立重编后真机安装、显示“模型已就绪”。

## 鸿蒙 0.3.34

载体：同一 Demo 工程分别打入基线 SDK 和新 SDK 的 release 签名 HAP，每次换包先卸载再安装。

### 时延

| 场景 | 指标 | 基线 | 新包 |
| --- | --- | --- | --- |
| 普通（16 条 × 2 遍） | 尾包中位 / 均值 | 334 / 360 ms | **263 / 287 ms** |
| 普通 | 首包中位 / 均值 | 1621 / 1806 ms | **1572 / 1759 ms** |
| 普通 | 进程 CPU | 104% | **97%** |
| 机主（15 条 × 2 遍） | 首包中位 / 均值 | 1621 / 1822 ms | **1578 / 1778 ms** |
| 机主 | 进程 CPU | 188% | **186%** |
| PTT 真人警务指令 166 条 | 尾包 p50 | 271 ms | **208 ms** |
| PTT | 首包 p50 | 1610 ms | **1567 ms** |
| PTT | 进程 CPU | 102% | **98%** |

机主模式的门禁报告不产出 finish 尾包，机主尾包以安卓及 12-12 计时版本为准（674 → 616 ms）。

### 识别精度

| 项目 | 基线 | 新包 |
| --- | --- | --- |
| PTT 166 条错字率 | 14.24% | **13.53%** |
| PTT 整句全对率 | 73.5% | **74.1%** |
| 普通 32 条文本一致 | — | 30/32 |
| 机主 30 条文本与声纹分数条数一致 | — | 30/30 |

PTT 有 8 条文本不同，多数是新版更对；普通模式的 2 条差异是同一条长会议语音的末尾短句（“对吧？什么？” → “什么样？”），与 12-12 ORT 1.24.3 实验的差异相同，是推理运行库数值差异。

### 功能

- `run_device_stress.py` 19 个模式全部 PASS：burst、paced、vad-begin、vad-begin-silence、voiceprint、voiceprint-fallback、voiceprint-vad-begin、voiceprint-vad-begin-idle、cancel、cancel-full、max-duration、edge、reentrant、start-cancel、start-write、start-write-reload、user-sequence、numeric-edge、finish-shutdown-relicense。
- finish 兼容：`callback-api-reentrant`、`finish-shutdown` PASS。
- 完整包内 Demo 源码独立构建：从最终 ZIP 解出后构建成功；本地补签名配置和授权文件（包内按设计不含）后真机安装、显示“默认中英模型已就绪”，2 条识别冒烟 PASS，文本与回归新包一致。此前两次 INCONCLUSIVE 是本机执行环境问题（Node 忽略 `NODE_PATH` 导致找不到 hvigor 插件；DevEco CLI 打包进程挂起），与包无关。
- 交付门禁（Diagnostics 签名 HAP）：PTT 12/12、机主换人 2/2、长会议角色分离 4/4 PASS（识别人数与 0.3.32 相同，RTF 0.283~0.285）；客户 M1~M5 契约 4/5，M1 缺端点为既有问题。

### 息屏（16 条 × 2 遍，开始 12 s 后 suspend 灭屏）

| 指标 | 基线 | 新包 |
| --- | --- | --- |
| 收到 complete | 32/32 | 32/32 |
| 尾包中位 / 均值 / 最大 | 836 / 883 / 1282 ms | 878 / 900 / 1325 ms |
| 首包中位 | 1829 ms | 1825 ms |
| 进程 CPU | 150% | 151% |
| 识别文本 | — | 32/32 逐字一致 |

逐条配对新包平均 +16 ms（标准差 79 ms，19/32 条变慢），同一包两遍之间的标准差为 78~111 ms，差异在噪声内。灭屏后系统把进程限制在 CPU 0–5（采样确认），性能核绑定不生效，所以息屏既无收益也无退化，与 12-12 结论（尾包中位 874 → 923 ms、均值 912 → 905 ms）一致。

首轮 4 遍全部在第 1 条后被冻结、记为 INCONCLUSIVE，根因是回归脚本卸载重装后 Demo 的麦克风权限变为未授予，占麦失败（hilog `MIC_HOLD|capture error`），系统随即撤销后台录音任务。用 `atm perm -g` 补授权、只覆盖安装后重跑即为上表。首轮失败现场保留。

## 交付候选包

| 包 | 字节 | SHA-256 |
| --- | --- | --- |
| `Amphion-Harmony-ASR-Complete-0.3.34.zip` | 1,950,193,303 | `d1e514cb93fd98467e5193ec1fa4d24e22ddace419cd7db3472be9f6330dbf59` |
| `amphion-harmony-asr-sdk-v0.3.34-20261213.zip` | 393,114,667 | `d02c30c9f78d44e11208c0e16821ee5dc52cdce5bbcacb135997c5f2e218105a` |
| 鸿蒙 `Amphion-ASR-Diagnostics-SDK.zip` | 777,975,148 | `2b492630de82db5d99602fc8fa016b7b9204af0c4d83e5632e63c542d4d81c08` |
| `Amphion-Android-ASR-Complete-0.3.16.zip` | 2,335,181,240 | `2feae45dff0e3ecb994c09cdf6c7b60aca0c58db217db4f9786b264dd2175026` |
| `amphion-dingqiao-v0.3.16-customer-20261214.zip` | 1,167,571,453 | `adfab9b565e9e4d0a004230b8c1ced2ff8d47f8fd4c0a59a783ede621b048540` |

均为本地候选，未发布、未归档。

## 未覆盖与阻断

- 低端机未测（自旋与绑核的 CPU 代价），合入前阻断项。
- 鸿蒙长会议角色分离内存 INCONCLUSIVE（RSS +49.7 MiB，高于 0.3.32 的 24.3 MiB），需要长稳证据另行评估；角色分离 DER 本轮未重测。
- 安卓客户缺陷复测：#100、#97、#92 通过；#102 与 0.3.14 表现相同；issue1 的 0011 本轮未出 OK（0.3.14 曾通过），未排查。
- 未做断网与流量观测。
