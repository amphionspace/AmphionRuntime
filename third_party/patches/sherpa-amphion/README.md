# sherpa-onnx Amphion patches (v1.13.1)

Upstream submodule stays pinned at **k2-fsa/sherpa-onnx tag v1.13.1** (`f3b1a9da`).
Amphion-specific JNI is applied on top via `git am`:

| Patch | Purpose |
|-------|---------|
| `0001-*` | `TextRewriteFst` JNI — 警务域 FST 后处理 |
| `0002-*` | WeTextProcessing vendor + `WetextItn` JNI — 中文 ITN |
| `0003-*` | ITN token reorder：「两点五八万」→ `2.58万` |
| `0004-*` | Harmony HAR 只构建 arm64-v8a，避免未产出的 x86_64 native lib 破坏命令行构建 |
| `0005-*` | Harmony recognizer 创建异常转为 ArkTS 异常，避免无效模型触发 SIGABRT |
| `0006-*` | Harmony online stream 增加显式幂等释放与存活计数，避免依赖 ArkTS GC 导致会话级泄漏 |
| `0007-*` | Harmony 冷启动优化：已知模型跳过重复探测、API 11+ rawfile64 mmap + ORT 直载、Zipformer2 多 lane 建图，以及 ASR/标点异步工厂与可配置预热；当前 `zhen` 配置跳过 eager warmup |
| `0008-*` | Harmony 模型显式卸载、异步句柄安全释放，以及 prepack 生命周期控制 |
| `0009-*` | Harmony 声纹 extractor 的 N-API 异步工厂、后台静音预热与幂等显式释放，避免阻塞 ArkTS 音频链路并保证卸载回收 |
| `0010-*` | Android 识别无需解压的 ORT 资源，降低首次模型准备的文件复制开销 |
| `0011-*` | Android 直接 mmap 未压缩 ORT 资源，避免首次启动重复落盘 |
| `0012-*` | 共享 WeText 在标识符数字串中兼容 ASR 的“么/幺”同音输出，并向 Harmony HAR 暴露同一 ITN 实现 |
| `0013-*` | Harmony online decode 增加后台异步入口；recognizer/stream handle 使用共享租约，保证 cancel/unload 与在途 decode 不发生悬空访问 |
| `0014-*` | Harmony N-API 在 UTF-8 字符串转换边界计算热词 buffer 字节数，避免 ArkTS UTF-16 长度截断中文热词 |
| `0016-*` | native endpoint 返回按规则优先级判定的 reason，并通过 Harmony 内部 binding 暴露，避免 Runtime 用累计 PCM 猜测 Rule3 |
| `0017-*` | Rule3 final 使用 native checkpoint 冻结已发布路径并保留连续 encoder/decoder context，避免边界丢 token 或重复 token |
| `0018-*` | Rule3 checkpoint 压缩历史 token 后保留长度归一化偏移，确保 modified beam search 的后续路径排序与 continuous 一致 |
| `0019-*` | Harmony speaker embedding 增加带 extractor/stream 租约的异步计算入口，避免在 ArkTS 音频链路同步执行 ONNX |
| `0020-*` | Android JNI 暴露 native endpoint reason 与 Rule3 checkpoint，使 Android session 使用与 Harmony 相同的长音频上下文保留策略 |
| `0021-*` | Harmony speaker embedding 候选评分合并为单个异步批次，在同一 extractor 锁内顺序计算，减少重复任务排队与锁竞争 |
| `0022-*` | endpoint rule 使用负的最短句长作为显式禁用值，使 long 模式不再依靠有限时长 guard 规避 Rule3 |
| `0023-*` | long 模式按所有存活 beam 的共同 token/frame 前缀做内部压缩；保留未决候选与 encoder/LM/context 状态，不制造周期 endpoint/final，并向 Harmony/Android 暴露内部调用入口 |
| `0024-*` | C API 暴露 metadata-free pyannote powerset 解码，与 Android/Harmony 的 10 秒说话人片段语义一致，供 iOS 直接复用公共模型 |
| `0025-*` | Android 上游构建脚本显式传递 `CFLAGS` / `CXXFLAGS`，确保首次干净构建也应用可复现路径映射 |
| `0026-*` | Harmony online decode 增加单 chunk 异步入口，供 final 补尾按实际 encoder readiness 推进且不阻塞 UI |
| `0028-*` | 主动 VAD 切句前，在临时 encoder/decoder 状态上检查待处理真实帧；补齐的右上下文不进入 token 解码或公共结果。发现未决语音时按 PCM 时钟复查，等待自然解码提交后才允许销毁旧流；JNI、C API 和 Harmony 异步入口保持同一语义 |
| `0030-*` | 在已选中的 WeText tagger 路径上保留原文到转换单元的来源范围；新增 C API / Harmony 对齐元数据，既有 Normalize 输出不变，无法明确映射时返回空来源范围 |
| `0036-*` | modified beam search 给停在未完成热词前缀上的假设设 1 s（25 帧）blank 上限，到期结算回退扣分、回到根节点并在回根前停发加分；避免调用方热词 3.0 时解码器"宁可沉默"把后续整段数字删掉，最多损失约 1 s；命中的热词与未标注预置池行为不变 |
| `0037-*` | 热词短语首个 token 的加分封顶 1.0（逐词分数引入前的历史档），其后每个 token 保持调用方分数且扣下的额度不补发；首字加分不再随分数放大，避免单个字被凭空劫持（`三思 :30` 曾把 `幺三幺幺二三四五六七八` 变成 `幺三三`），预置池 1.0 与单字热词行为不变 |
| `0038-*` | Android 端所有 ORT session 设置 `session.force_spinning_stop=1`：`Run` 返回后 worker 不再空转等待，`Run` 期间的自旋与线程数不变；与 Harmony `0029` 相同。EC521S 实测 SDK 进程 CPU 降约 30%、整机功耗降约 0.15 W，识别时延不变 |
| `0039-*` | 保留 `0037` 首 token 加分上限 1.0 防劫持，同时在 `ContextState::end_score` 记录整词满额分，整条热词匹配完成时补发首 token 被扣留的 `(score - 1.0)`；不改共享前缀节点的 `token_score`/`node_score`，保证前缀重叠短语无双倍补发、中途放弃或 `Finalize` 零泄漏，恢复两字热词应得权重 |
| `0040-*` | Android ASR provider 内联选项：`AmphionCpuIds=<ids>` 让解码线程在首块解码时绑到指定核，块解码不再从降频的小核起步；`OnlineRecognizer.pinCurrentThread`（JNI）把调用方自有的其他线程绑到同一组核，SDK 用它绑会话的回调线程与后处理线程（息屏时只绑解码线程会让下游留在被限频的小核上、收尾反而更慢）。ORT 的 `intra_op_thread_affinities` 在 Android 上被忽略（bionic 没有 pthread 亲和属性），所以不用。`AmphionAllowSpinning=1` 不设 `0038` 的 `force_spinning_stop`，省掉 transducer 搜索里每次短 `Run` 的 worker 唤醒。不带这两个键时行为不变；SDK 只在识别出中/大核并绑核时才开启自旋。BRA-AL00 实测（2 线程）：亮屏首包 −60 ms 左右、尾包 440→286 ms、进程 CPU −11%；息屏尾包约 2.2 s→0.67 s；final 逐位一致 |
| `0041-*` | Harmony 构建脚本：设置了 `SHERPA_ONNXRUNTIME_LIB_DIR/INCLUDE_DIR` 时用调用方自编的 ONNX Runtime 编译、链接并打包，不再下载预编译 1.16.3；不设时行为不变。用于对 1.24.3 头文件编译 C API |
| `0042-*` | Harmony `AmphionCpuPolicy=performance-cores`：没有显式 `AmphionCpuIds` 时，系统配置核数 ≥ 8 则使用 4 号及以后的核（排除 Kirin 980 起编号最低的 4 个能效核），否则不绑核；用配置核数而不是当前线程掩码，因为创建识别器的线程本身可能被限制（实测只有 0-7）。HarmonyOS 不让应用读 cpufreq/拓扑，只能按此约定；显式 `AmphionCpuIds` 优先 |
| `0043-*` | 首字预览流贪心解码：流选项 `amphion.preview_greedy=1` 的单流解码改用识别器内额外建的 greedy 解码器，首块前把结果重置为 greedy 假设并忽略热词图；`GetResult` 去前导空白用同一解码器。正式流不带该选项时行为不变。Harmony 新增 `setOnlineStreamOption` NAPI 与 `OnlineStream.setOption`（Android 已有 JNI `setOption`）。预览只求早出字，结果会被正式 partial 替换 |
| `0044-*` | 预览流单独的空白惩罚：带 `amphion.preview_greedy=1` 的流若再设流选项 `amphion.preview_blank_penalty`（正浮点），其单流 greedy 解码改用该惩罚扣减 blank logit，让首字预览在很少的音频上也吐出字。正式流不带该选项，行为不变 |
| `0045-*` | Android JNI 暴露 WeText 对齐元数据：`WetextItn.normalizeWithAlignment` 返回规整文本与扁平化的 (sourceBegin, sourceEnd, textBegin, textEnd) UTF-16 偏移，口径同 0030 的 C API / Harmony；`normalize` 不变，空 spans 表示无法明确映射 |

Apply automatically from the Harmony `04_build_harmony_so.sh` entry point (Android also applies the same series from its native build flow):

```bash
bash asr/tools/apply_sherpa_patches.sh
```

**Do not** bump `third_party/sherpa-onnx` to a local-only commit in the parent repo.
If you need a git fork instead of patches, push branch `amphion-patched` to a company
mirror and update `.gitmodules` URL — never point at SHAs that only exist on one laptop.
