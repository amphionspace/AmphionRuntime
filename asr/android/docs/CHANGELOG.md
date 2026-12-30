# CHANGELOG

本 SDK 遵循 SemVer 2.0：MAJOR.MINOR.PATCH。

- MAJOR：公开 API 不向后兼容
- MINOR：新增公开 API 但保持向后兼容
- PATCH：仅 bug 修复，公开 API 与行为不变

## [Unreleased]

## [0.3.22] - 2026-12-25

本版基于 0.3.21（2026-12-23 冻结）重点优化**角色分离换人交接短抖动归属**与**车牌同音字规整覆盖**，识别模型、公开 API 与回调顺序不变，无破坏性变更。

### Fixed

- **角色分离换人尾端短抖动归属（#363，双端同改）**：在 `DiarizationTranscriptState` 中放行 `<= 200 ms` 且紧随其他说话人片段的换人尾端单槽位短抖动归属（`HANDOFF_TAIL_SOLO_FLICKER_MS = 200`），避免因边界帧微抖动误标为未分配；真实句中插话（`> 200 ms` 或无后续换人片段）仍完整保留。
- **车牌同音读法补齐（#363，双端同改）**：在 `plate_readings_v2.csv` 中补齐 `青`（`氢`）、`闽`（`名`）与数字 `7`（`器`、`气`）的安全同音读法映射，不强行合并相互冲突的有效省份简称。

## [0.3.21] - 2026-12-23

本版基于 0.3.20（2026-12-22 冻结）重点优化**数字字母混合热词的解码编排与后处理精准还原**，识别模型、公开 API 与回调顺序不变，无破坏性变更。

### Changed

- **数字字母混合热词解码规整与后处理大小写还原（#361，双端同改）**：
  - **解码热词展开**：新增内部 `HotwordEncoderNormalizer`（`EngineImpl` / `SessionImpl` 编码热词前接入），将传入 `sysGeneralLexicon` 等热词列表中的混合数字字母、版本号小数点（如 `.` 转 `点`）及长数字串规整为贴近解码声学表达的口语分词形式；保留用户原始词表供后处理使用，并在 `proguard-rules.pro` 保留 `HotwordEncoderNormalizer` 类边界以对齐 Release 单测与混淆构建。
  - **后处理混合词还原**：新增 `LexiconMixedTermNormalizer` 接入 `PoliceEnhancePipeline`，结合词表原文将识别输出的谐音或分字结果准确还原为标准数字字母与大小写书写。
  - **真机实测（我方安卓测试机）**：`骁龙8Gen2`、`6G研发`、`5G专网`、`4K高清`、`WiFi6`、`iPhone16`、`Mate70`、`V2X`、`Android Auto`、`USB3.0` 等 10 项混合热词 A/B 均精准命中；预置车牌（`冀R83380`、`辽B88849`、`粤BD12345`）及经 `sysGeneralLexicon` 传入的非预置车牌（`川AF60080`）均准确输出。

## [0.3.20] - 2026-12-22

本版相对 0.3.19（2026-12-18 冻结，未对外发出；若从 0.3.18 升级则一并包含 0.3.19 全部优化）重点优化**角色分离未分配占比与同槽位多人粘连**，并同步完善**机主识别切分停顿对齐与到达前缀安全放行**：识别模型、公开 API 与回调顺序不变，无破坏性变更。

### Changed

- **角色分离降低未分配与解开同槽位多人粘连（#357，双端同改）**：
  - **句内真实换人切分**：`DiarizationTranscriptState` 中仅当句内出现两个不同 Sortformer 槽位切换，且切点两侧各有至少 2 个 token 落在对应非重叠轨道上时在换人点切开并各自归属说话人；同一槽位重映射或单字边界抖动不强切。
  - **换人交接短句与尾字滞后归属**：交接重叠容许上限由单一占比 `30%` 放宽为 `max(30%, 1000 ms)`，并支持无重叠紧接开口的交接归属（重叠标记与次说话人照常发布）；放行句内同槽位 `<= 500 ms` 非重叠短 `UNKNOWN` 碎片（`speakerInferred=true`）；句子前段（`>= 2` 字）全归主说话人且仅句尾 1 个非标点字因发射延迟（`<= 600 ms`）落入下一位说话人轨道时归属主说话人并保留次说话人信息。
  - **Sortformer 独占空洞迟滞补洞**：保持入段阈值 `0.50` 不变，仅在所有槽位均未达 `0.50` 的无人活跃空洞帧上，对概率 `> 0.30` 且领先次高槽位 `>= 0.15` 的主导槽位做双向迟滞扩展与 `<= 200 ms` 孤立空洞桥接。
  - **块边界同槽位续接与声学停顿长轨切分**：`SpeakerIdentityAssigner` 解除满员人数限制，使 `9.92 s` 块边界同槽位续接在满员后依然生效（除非另一人以 `>= 0.15` 显著胜出）；`SpeakerIdentityResolver` 结合环形缓冲 PCM 与 ASR 句子边界 `sentenceBoundaryTimesMs()`，对长度 `>= 2.2 s` 轨道在静音停顿结束点（切分后两侧均 `>= 1.0 s`）切开独立重算声纹，解开同槽位多人粘连。
  - 我方自录三段剧本真机回放（`voiceprint` 模式）：两人室内 `0/38 (0.0%, 字 0.0%)`、两人户外 `1/28 (3.6%, 字 1.9%)`、三人调解未分配句占比 `8/33 (24.2%, 字 15.1%) → 3/29 (10.3%, 字 2.7%)`，完整保留 3 位说话人并与换人对齐。主机离线 DER（客户会议录音）仅迟滞补洞 `15.21% → 14.38%`（`fa=0.9%` 不变），全链路 CAM++ 仿真切分前后均为 `6.46%`。

### Fixed

- **机主识别切分停顿对齐与到达前缀放行（#359）**：
  - `SpeakerTurnFinalizer` 增加到达谷值 `35 ms` pre-roll 与 `< 0.35 s` 晚停顿保护；
  - `SpeakerVerifier` 抽取 `slidingWindowStarts` 并在滑窗打分时补评末尾不足一跳的贴尾窗；
  - `SessionImpl` 对 `contain-on-arrival` 到达前缀补充 `arrivalFloor`（`0.45`）安全放行，避免已达安全门限的机主句被误拒。我方 6 条机主回归语料真机全量通过（`errors=0`、`lastBeforeFinish=0`）。

## [0.3.19] - 2026-12-18

本版相对 0.3.18 是**机主模式尾包优化版**：识别模型、公开 API 与回调顺序不变；识别文字、句子结构、`isLast` 与机主接受/拒绝与 0.3.18 逐条相同，声纹分只有 1e-7 量级的浮点差（多线程累加顺序），无破坏性变更。

### Changed

- **声纹提取 8 线程**：机主识别的声纹提取由 1 线程改为 8 线程，与鸿蒙相同。机主模式下每跳嵌入、换人边界校验、收尾切片与句末打分都与识别串行，单线程时一个 1.5 s 窗的嵌入约 143 ms。
- **句间预热与换人前缀解码挪到后台**：句间重启识别流的预热提前在会话级后台线程备好下一条流，没有可用预热流时走原同步路径；机主掉分时在后台先把安全前缀解码到一条新流上，机主回来不丢弃、前缀变长时只补喂新增段，切分时只补喂剩余样本，交出前按起点、热词、样本数与校验和核对，对不上就从头解码。
- **机主未确认的长句也提前算句末打分窗**：此前说话过程中预算句末打分窗只在机主已确认时运行，旁人说话、机主未确认或离场后的 12～23 s 长句要在端点后现算全部窗，多等 1.2～2.7 s；现在句末要打分的句子都预算，窗与缓存校验不变，分数逐位不变。
- 我方测试机、与鸿蒙相同的时延自测音频（开头安静）：机主命中结束到末句定稿均值 / 中位 / P90 1251 / 915 / 2826 → 630 / 552 / 858 ms，机主未命中 503 / 451 / 684 → 401 / 395 / 497 ms；机主未命中 1965 句中识别结果就绪后超过 1 s 才出句末结果的 23 → 5 句。普通模式不受影响。机主模式瞬时 CPU 占用更高，机主未确认的长句说话期间进程 CPU 均值约高 8%。

### Fixed

- **`AmphionMetrics.endpointToFinalLatencyMs` 口径**：端点时刻此前只在发出 final 后才清零，空端点、被抑制的句子、切分前缀无字时不清；下一句若由 `finish` 收尾、自身没有端点，会从旧端点算起，把整句说话时长算成延迟。现在这些端点不出 final 时即清除，此类句子按文档为 -1；有端点的句子数值不变。

## [0.3.18] - 2026-12-15

本版相对 0.3.17（2026-12-14 冻结，未对外发出，内容一并包含在本版）是**首包、尾包与角色分离优化版**：识别模型不变，句末识别文字逐字不变，回调顺序不变；基础 SDK 新增一个可选结果字段，无破坏性变更。

### Changed

- **首字预览改为占位首字**：检测到开口能量后即用同一识别模型提前解码，VAD 确认开口后发出**第一个字**（拉丁字母或数字开头时取第一个词）作为中间结果（`isFinal=false`），正式中间结果到来后替换；每个会话只在第一句预览一次，之后各句与关闭预览时相同。预览字只求快，**可能与最终结果不同**（如"嗯""对"），句末结果不受影响。我方测试机实测首个识别文字相对开口中位 653 → 360 ms，全部在 500 ms 内。
- **机主模式尾包**：语音进行中提前算好句末声纹打分的滑窗嵌入，句末按窗内容逐位校验后复用；同一段音频的声纹嵌入只算一次，换人切分后不再对机主前缀整句重算。验收集机主组 95 条：句末结果与分数逐条相同，结束到末句定稿中位 1862 → 716 ms。
- **会话末句被语音证据门禁拦下时仍发出空的 `isLast`**：此前 SDK 不发任何末条，对外接口层要等 1.5 s 兜底补发；现在立即收尾。受影响会话结束到末句定稿中位 1984 → 482 ms，文字不变。
- **角色分离**：含号码等被规整（ITN）改写的句子，按改写前后的来源范围对齐后按标点切分逐段归属（与鸿蒙一致），不再整句归"其他角色"；换人瞬间的短暂双人重叠只擦到句尾时，句子归它自己的说话人，重叠标记与次说话人照常发布。自录两人对话三段 3.5～5 分钟录音：其他角色（`speakerIndex=-1`）字数占比 45%～49% → 8%～10%，三人对话 40% → 20%。

### Added

- 基础 SDK `AsrResult` 新增可选字段 `textNormalization`（`AsrTextNormalization` / `AsrTextNormalizationSpan`，与鸿蒙同义）：ITN 规整文本与逐段来源范围，未做 ITN 或无法明确映射时为 `null`。对外公开接口不变。
- **单文件分组授权**：同一个 `amphion-license.lic` 可同时包含 ASR＋TTS 设备与仅 ASR 设备（外层列双能力设备，签名内另附仅 ASR 设备的独立签名声明）。SDK 先核对外层，本机不在外层时再核对仅 ASR 组；仅 ASR 组须与外层同客户、同绑定与期限且两组互斥，否则拒绝。普通授权文件的校验不变。仅 ASR 组设备要求 TTS 返回 6010。0.3.17 及更早版本只识别外层设备，仅 ASR 组设备会报设备未授权（6007）。

## [0.3.17] - 2026-12-14

本版相对 0.3.16（2026-12-13 冻结，未对外发出，内容一并包含在本版）新增**首字预览**：识别模型、公开 API 与回调顺序不变，句末结果逐字不变，无破坏性变更。

### Added

- **首字预览**（默认开启）：VAD 判定开口后，用同一识别模型另建临时 stream，把已到音频补静音、以贪心搜索不带热词（sherpa 补丁 0043）提前解码一次，出字即作为中间结果（`isFinal=false`）回调，正式中间结果到来后替换；正式 stream 出字、句末、结束或取消后本句预览作废。新增启动参数 `enablePartialPreview`（默认 `true`），`enablePartialResult=false` 时一并关闭。
- 我方测试机实测（80 条真人警务指令）：首个识别文字相对开口中位 1126 → 653 ms、P90 1722 → 810 ms，句末结果 80/80 逐字一致；`SPEECH_BEGIN` 中位约 360 ms。开口最频繁的场景进程 CPU 93.5% → 111.7%，外壳温升多约 2 °C。

## [0.3.16] - 2026-12-13

本版相对 0.3.15（2026-12-10 冻结，未对外发出，内容一并包含在本版）是**时延与功耗优化版**：识别模型、公开 API 与回调顺序不变，识别结果逐位不变，无破坏性变更。

### Changed

- **识别线程绑到中核和大核**：启动时按各 CPU 最高频率自动选出比最慢一簇更快的核，把识别解码线程、回调线程和后处理线程绑上去，块解码不再从降频的小核起步。读不到频率或快核不足时不绑核，行为与 0.3.15 相同。
- **恢复推理线程空闲自旋**：仅在绑核生效时开启，省掉解码搜索中每次短推理的线程唤醒。
- 我方测试机实测（同一语料，识别结果逐位一致）：亮屏普通模式结束到末句定稿中位 431 → 285 ms、机主模式 640 → 512 ms，首包约提前 70 ms，进程 CPU 降 4%~12%；息屏结束到末句定稿中位 1216 → 886 ms，进程 CPU 138% → 92%。

## [0.3.15] - 2026-12-10

本版相对 0.3.14 是**缺陷修复与性能收敛版**：识别模型、公开 API 与回调顺序不变，无破坏性变更。同步包含热词首字封顶整词尾字补发、人名模糊纠偏与热词拼音列清洗、角色分离声纹槽位防退化、换人切分主线程优化及 Rule3 长句时间戳回绕修复。

### Fixed

- **离线角色分离（#29 / #36）：声纹模式下预览槽位泄漏与同人多槽重叠退化为未知角色**：修复预览槽位参与后续分配及同一说话人落入多槽重叠时被误判为 `speakerIndex=-1`（其他角色）的问题，多人依次讲话从「角色 1」（`0`）起稳定编号。
- **离线长句 Rule3 时间戳回绕**：`commitRule3Segment` 提交原生 Rule3 分段后，原生段内时间戳归零但此前未同步推进 `streamStartSample`，导致单句连续超过 20 s 触发 Rule3 切句后，后续句子的 `beginTime`/`endTime` 向前回绕约 20 s 并造成离线角色分离映射错位。现已同步推进 `streamStartSample = publicSamplesFed`，长句与会议音频时间戳严格单调递增。
- **机主识别换人切分优化**：`SpeakerTurnFinalizer` 候选排序改为前缀和 $O(1)$ 对比索引（与鸿蒙 0.3.33 对齐），消除长缓冲下重复扫波形开销。
- **热词与人名纠偏**：原生解码器新增热词首字加分封顶并在整词匹配时尾字补发；对齐双端人名模糊纠偏边界并清洗热词词表中的拼音列。

## [0.3.14] - 2026-12-04

本版相对 0.3.13 是**行为修复版**：识别模型、热词、公共接口与回调顺序不变。两处修法针对客户 12-02 安卓语料，
其中角色分离公开句子的契约改为与鸿蒙 0.3.26 起相同（新增字段 `DiarizedUtterance.sourceUtteranceIds`，向后兼容）。
鸿蒙同期 0.3.32 修的是鸿蒙独有的异步解码竞争，安卓无此路径。

### Fixed

- **机主识别收尾切片门随本会话机主下移（客户 12-02 安卓 VR 短指令截尾）**：安卓独有的收尾 1.2 s 切片离场判定此前固定用
  0.45 实测下沿，不看机主是否已确认；客户跨采集路径注册（VR 采集、隔日注册）时机主整句只有 0.41～0.58，句尾切片 0.42～0.45
  被当成换人，保守前缀切在语音中间、后缀整段被拒："警情处理完成，帮我反馈"只剩"警情处理完成"，"选择第一条"整句丢空。现在
  机主自己的确认窗一旦低于 0.45，门限改为"本会话机主最低确认窗 − 0.05"（不低于调用方阈值）；确认窗从未低于 0.45 的标定场景
  不变。保守前缀的"有语音"判定改按 20 ms 帧计时长（≥300 ms），0.1 s 按键声不再算语音。BRA-AL00 客户三条语料 0/5、3/6、6/10 字
  → 全部全文；换人夹具 bug13/bug87 仍拦住。鸿蒙没有这条收尾切片检查，同一音频走 0.35 整句门，本次不改鸿蒙。
- **角色分离公开句子改为"按标点切单元 + 相邻同人合并"，与鸿蒙 0.3.26 起的契约一致（客户 12-02 安卓会议双人大面积 -1）**：
  会议问答衔接没有 ≥vadEnd 的停顿时一条 final 装下"问 + 答"，整句跨两人按契约给 `speakerIndex=-1`；鸿蒙先把 final 按
  `，。！？；` 切成单元逐单元归属再按说话人聚合，安卓此前一条 final 只出一条 utterance，于是 16 句 15 句未分配。现在
  `SpeakerDiarizationResult.utterances` 与鸿蒙相同：标点单元逐单元归属、同一 final 内相邻同人单元合回、相邻 final 的同一已确认
  角色（中间无其他已确认角色发言）合成一项，新增 `DiarizedUtterance.sourceUtteranceIds` 列出来源 final；`-1` 单元不合并；
  `speakerTurns` 不变。`secondarySpeakerIndexes` 对未归属身份保留一个 `-1`（此前被过滤掉，与鸿蒙不一致）。对不回 token 的
  改写句（ITN）不切分。临时 final 的 `speakerIndex` 契约不变（两人同句仍 -1）。**边界**：单元区间延伸到下一单元首 token 的发射
  时刻，换人点落在该间隔里时两端都给 -1；采访者远场、Sortformer 无轨道的句子仍为 -1（客户办公室语料）。

## [0.3.13] - 2026-12-03

本版三处修法与 HarmonyOS 0.3.31 逐字对应，由跨端一致性门禁测试保证两端行为一致。

### Fixed

- **声纹身份并入带加时间判据（客户 #29 / #36 部分）**：`[0.40, 0.50)` 的"同人并入带"原为 #77 兜底，但不同人的 CAM++ 余弦
  也落在 0.43～0.47，新说话人首段被并进别人名下。现在并入需满足其一：与最相近身份已分配轨道的时间重叠 ≥ 本段时长 50%，
  或与某身份已分配的同一槽位段首尾相接（间隔 ≤0.2 s）。短于 1 s 的段仍免除。真机 11 条样本：走访 1→2、调解 2→3、
  调解(VR) 1→3，其余全部不变，零回退。未解决：VOICE_RECOGNITION 采集源仍 1 个角色（跨人相似度被抬到 0.53）；#36 的
  0.8 s 短句仍分不出。
- **机主识别流式确认加下沿（客户 #87）**：机主已发布过 final 之后不再接受低于 0.45 的"机主已确认"，堵住非机主
  0.40～0.41 的擦线漏出；冷启动首句仍按原门槛。客户 11-30 录音漏出 2 处→1 处。未解决：非机主打分 >0.45（实测 0.506）仍漏。
- **VAD 证据电平下沿（客户 #92 第三轮）**：更正 11-18 的定位 —— 真根因是静音期的稀疏 ±1 LSB 抖动（−116.5 dBFS）让 VAD
  误判有语音（1056 窗中 994 窗），门禁把它当独立证据而放行。现在窗口 RMS 低于 1e-5 时不计入独立语音证据。客户录音
  5 条 final/45 字（含 3 条"嗯"）→ 2 条 final/39 字，真人语音一字不少。边界：底噪幻听出实词仍会发布。

### 未改代码的复核结论

- #99 离线热词"倪凯"第二处（句首）不命中：热词链路正常，第二处被高频同音"你开"压住；六条路（权重上限 5.0、短语、单字、
  首 token 放宽、人名后处理、去掉同场景其他热词）均无法在不伤其他识别结果的前提下命中，属离线解码器能力边界。
- 角色分离最短发言时长：0.5/0.8 s 只出 2 个角色，3.5 s 起每句带角色；建议每人每次 ≥2 s，要求每句带标签则 ≥3.5 s。

## [0.3.12] - 2026-11-27

- 基于 0.3.11。识别模型、热词、公共接口与回调顺序不变；本版只改机主识别的句级判定与换人切分，鸿蒙端无对应改动。

- **机主识别句级门限与流式换人检测统一（客户 #102）。** 鼎桥封装把机主阈值设为 −1 只打分，此前流式状态一旦被非机主的
  一跳高分（0.39 ≥ 0.35）误确认，句级门限就退化为 −1，随后 0.29 的非机主片段原样发布。现在句级门限取调用方阈值与
  `speakerVadThreshold`（默认 0.35）的较大者，与鸿蒙 `Runtime` 同一口径。客户录音复测：非机主 5 段全部拒绝（含原漏出的 0.292）。

- **新增"非机主 → 机主"到达侧切分（客户 #102，#100 遗留项）。** 换人检测此前只切"机主 → 非机主"方向；非机主说完、机主
  在 vadEnd 内接话时两人并成一句，整句被机主抬到 0.83 发布，非机主尾巴跟着漏出。现在机主刚被确认、且本句确认之前已有带
  语音的低分窗口时，切在确认窗口附近最后一个 ≥0.25 s 的静音谷（找不到时切在窗口起点并要求前缀语音 ≥1.0 s），前缀按非机主
  `onFinalRejected`，后缀作为机主开新流重放。只在本会话已发布过机主 final 后启用，会话开头短指令（#97）行为不变。
  #100 客户录音回归两种模式通过，且原遗留的机主第二句句首 5 字泄露一并消除。
  **已知限制**：#102 录音里非机主最后 1.2 s"主路开走了"单独打分 0.506（机主起头 0.583），两人停顿约 0.12 s，当前声纹模型
  不可分，仍随机主第二句发布；需更严时可按部署提高 `speakerVadThreshold` 至 0.5~0.55（机主短句历史最低 0.525，会增加误拒）。
  详见 `docs/speaker/OWNER_ARRIVAL_ANDROID_DEVICE_20261124.md`。单测 141/141。

- 评测与 Demo（不影响 SDK 行为）：参数扫描载体 `ScenarioParamSweepInstrumentedTest` 导出角色分离 turns；鼎桥 Demo 新增采集源
  （MIC / VOICE_RECOGNITION / VOICE_COMMUNICATION / LIVE / UNPROCESSED）与 maxSpeakers 1~4 切换按钮，供《语音识别场景划分方案》真机对比。

## [0.3.11] - 2026-11-19

- 基于 0.3.10（客户已收到的版本）。识别模型、热词、公共接口与回调顺序不变。

- **角色分离公开 `speakerCount` 改为跟随声纹身份（客户 #35）。** 单人连续朗读被 Sortformer 放进两个槽位时，全部文字已归角色 1，
  `speakerCount` 却报 2。开启声纹身份时现在数已开出的声纹身份数，关闭时仍数模型槽位。客户 #35 录音两端复测 speakerCount 1，
  文字全部归角色 1；弱尾音末句（−31～−34 dBFS，模型无说话段）仍为「其他角色」，按契约不跨句补全。
  详见 `docs/speaker/DIARIZATION_SINGLE_SPEAKER_ISSUE35_20261118.md`。

- **机主 PTT 短指令 final 声纹分改用"整文件 + 2 s 分段模板"取最大（客户 #97，补齐鸿蒙 0.3.29 的修法）。** 安卓此前只有整文件
  多模板，客户附件"OKOK"（有效语音 0.95 s）在 BRA-AL00 上 final 只有 0.370，对 0.35 门限余量 0.02，与客户"安卓同样的问题"一致。
  现在注册时每份样本按 2 s 窗 / 1 s 步切出分段模板（跳过 −35 dBFS 以下静音块）存 `segment-templates.bin`，final 对整文件 +
  分段模板取最大；流式确认、离场检测与收尾切片仍只用整文件模板，旧档案没有分段模板时退回原行为，**需重新注册一次才生效**。
  同录音 final 0.370 → 0.444，"OK O。"发布；#100 录音回归机主两句仍发布、非机主 14 句仍拒绝，但非机主 final 最高分由 0.282
  升到 0.432（未确认门限 0.45），余量变窄是同尺度比对的固有代价。单测 272/272。
  详见 `docs/speaker/SHORT_COMMAND_FINAL_TEMPLATES_ANDROID_20261118.md`。

- **角色分离：三人依次说话被编成「角色2 / 3 / 4」，带号码的句子落成「其他角色」（客户 #29，两端同修）。** 真机复现两处
  根因：录音开头 1.3 s 的按键/环境声被 Sortformer 报成发言，没有 VAD 语音也没有 ASR token，却第一个到达领走身份 0；
  经 ITN 改写、对不回 token 的句子（数字、电话、证件号）不论声学上只有一个人，一律判 UNKNOWN。现在：分割轨道开身份前
  要有语音证据（区间内有 ASR token，含 600 ms 发射滞后），没有证据的轨道算好嵌入后挂起，证据到了按到达顺序补分配，
  始终没有的保持 -1；文本对不回 token 时整句只有一个已知角色就归属该角色，多人同句、重叠、未知仍为 UNKNOWN。
  BRA-AL00 复测：客户录音 A/B/C = 角色 1/2/3，噪声段 -1 无文字；客户会议录音 816 DER 5.66% 不变、混淆 0.9% → 0.0%、
  漏检 3.9% → 4.8%（无文字的短轨道不再拿身份）。详见 `docs/speaker/DIARIZATION_ROLE_NUMBERING_ISSUE29_20261118.md`。

- **静音/底噪里反复转写出"嗯"（客户 #92 第二轮，两端同修）。** 11-02 加的"非空文本须有独立于识别器的
  语音证据"门禁，只在开机主识别或 Speaker VAD 时才被喂音频（`effectiveSpeechBuffer.observe` 带条件），
  普通转写场景 `processedWindows` 恒为 0 直接放行，等于没修；而普通电平底噪本来就能过 −74 dBFS 的声学
  分支。鸿蒙 Mate 80 用客户真人声 + 四档粉噪（−40～−70 dBFS）复现：57 s 内多出 1～4 个"嗯。/呃。"，全部
  是 VAD 无语音、rule2 端点吐出的单字。现在：`observe` 无条件调用；只由填充词构成（`嗯呃额啊哦噢喔唔诶欸
  哎唉呀哼嘶`，≤4 字，或 um/uh/hmm 等）且本句原生 VAD 从未判出语音的 final 不发布
  （`RESULT_SUPPRESSED reason=filler-without-vad`）；被拦下的非空 final 清空本句保留的 run。真人说的"嗯"
  有 VAD 语音照常发布，有实词的文本不受影响，不设统一字数/时长门槛。安卓 BRA-AL00 复测：同一组文件 7 s 后
  0 条填充词（修前 −70 dB 收尾漏 1 条），真人"喂/嗯"保留，#100 回放不变，单测 134/134。
  详见 `docs/speaker/SILENCE_FILLER_PUBLISH_GATE_20261118.md`。

- **机主识别：机主 → 非机主 → 机主时机主第二次发言丢失（客户 #100）。** 鼎桥安卓机（BRA-AL00）
  按客户参数（`recognizerMode=long`、`vadEnd=1600`、实时喂入）回放客户附件（机主 19 s → 非机主 23 s →
  机主 14 s，非机主与机主之间仅 0.7 s 停顿）复现：仅开机主识别时，非机主与机主并成一句，整句分数
  被稀释到 0.427 后整句被拒；开 Speaker VAD 时机主第二句打 0.754 仍被拒。根因两处，均为鸿蒙 0.3.28
  / 0.3.29 已修、安卓未同步的同名逻辑：
  1. 换人切分后为后缀置上的"离场后待确认"标志只在"发布机主 final 之后"清除，而该标志本身又让
     `svRejectCurrentUtterance` 恒为 true，形成死锁——后缀被拒一次后，机主再说话无论分数多高都被拒。
     现在 stream 重建 / reset（一句话结束）时清除该标志（对应鸿蒙 `restartRejectedSpeakerTurn`）；
     重放的后缀仍按新证据重新打分，非机主 0.1~0.3 仍被拒。
  2. 仅开机主识别时 pre-target 低分窗口不强制端点（11-12 为 #97 短指令引入），非机主连续说话时
     不切句。现在 pre-target 端点在两种模式下一致，但只在该跳窗口带 VAD 语音时触发：静音里的
     pre-target 不端点（短指令说完后的静音不再把这句切掉，#97 不回退），静音里的两跳低分也不构成
     离场（`SpeakerTurnFinalizer.observeScore` 新增 `speechWasActive`，`hasPendingDeparture` /
     `hasPendingFinishDeparture` 要求至少一跳低分窗口带语音；鸿蒙 #98 同一修复）。
  同录音复测：两种模式机主两句均发布（0.722 / 0.754），非机主 23 s 被切成 11 句全部拒绝（最高
  0.282），生命周期无错误；SDK 单测 129/129。**已知限制**：机主紧接非机主开口时，机主这句句首会
  带上非机主最后约 1.5 s（本例 5 个字），这是流式打分延迟的固有泄露；机主第一句被切分后前缀重解码
  耗时 12.4 s（19 s 前缀），两句 final 分别在讲完后约 20 s / 17 s 才回调，该时延问题另立跟踪项，
  本项不处理。客户三份注册样本均长于 8 s（8.26 / 8.44 / 8.90 s），安卓 `registerVoiceprint` 会以
  `VOICEPRINT_SAMPLE_DURATION` 拒绝，复测时裁到 7.9 s；客户 App 如何完成注册待与鼎桥确认。
  复现用例 `DingqiaoCustomerBugEvidenceInstrumentedTest#bug100OwnerReturn_secondOwnerUtteranceIsPublished`
  （录音经 instrumentation 参数外挂），详见 `docs/speaker/OWNER_RETURN_ANDROID_DEVICE_20261117.md`。

## [0.3.9 – 0.3.10] - 2026-10-30 / 2026-11-12

- **鼎桥 Android 实时识别降功耗：停止 ORT 空转，识别线程 4 → 2。** 客户在 EC521S（MT6853）上
  报告识别时机身持续升温。simpleperf 显示 SDK 一半以上的 CPU 时间在 ORT worker 的 `Run` 间空转。
  sherpa 补丁 `0038` 让 Android 端所有 ORT session 设置 `session.force_spinning_stop=1`（与鸿蒙
  `0029` 相同，`Run` 期间的自旋不变）；鼎桥默认 `numThreads` 从 4 改为 2（鸿蒙默认仍为 4）。
  EC521S 插线亮屏、USB 输入功率 2×2 对照，每格 3 段：整机 1.47 W → 1.24 W，SDK 增量功耗降 18%，
  进程 CPU 约 2.7 核 → 1.3 核；12 段识别句数相同，首个 partial 与 endpoint→final 时延不变。
  demo 熄屏后被放进 `/background` cpuset，此时 2 线程与 4 线程吞吐相同（都约 0.35× 实时，这是测试
  载体的既有限制；客户 App 熄屏后仍满核运行，对应亮屏对照）。主要发热仍来自真实推理（约 1.0 W），本项不能消除温升。详见
  `docs/speaker/DIARIZATION_EC521S_LOCK_HEAT_RUN_20261104.md` §17。

- **角色归属：`speakerIndex` 改由声纹身份决定，默认开启；与鸿蒙 0.3.27 对齐。** 客户现场"三个角色
  依次讲话"时 Sortformer 会把不同的人并进同一槽位，且是高置信度误并（第 2 人在本该属于它的槽位上
  最大概率仅 0.030），调阈值、延长发言、全上下文重跑均无效（主机 10 组仅 4 组正确，鸿蒙真机同口径
  10/10 复现）。本版让 Sortformer 只管"何时有人说话"，身份改由 CAM++ 声纹嵌入 + 按到达顺序的增量
  质心决定：同一说话人缓存整个会话，新发言段并入最相似身份（余弦 ≥ 0.50）或新开身份（≤ `maxSpeakers`）。
  嵌入只取每段前 3 s。新增 `SpeakerDiarizationConfig.speakerIdentityMode`（`"voiceprint"` 默认 |
  `"model"` 回退到槽位行为）与 `SpeakerTurn.modelSpeakerIndex`（模型原始槽位，便于现场对比；`"model"`
  模式下与 `speakerIndex` 相同；句级 `DiarizedUtterance` 暂不带）。拼错的 `speakerIdentityMode` 使
  `startListening` 失败，不静默回落。声纹模型 `campplus.onnx`（28.3 MB）随包新增，此前安卓包只带了
  它的 LICENSE；并入阈值 0.50 与全部评测均在 CAM++ 上标定（客户 4 条留一 34/34，换 eres2net 掉到
  30/34），所以不复用机主识别的 eres2net。嵌入能力拿不到时回落到模型槽位、不让会话失败，诊断流记
  `DIARIZATION_IDENTITY_UNAVAILABLE`，调用方从 `modelSpeakerIndex == speakerIndex` 可看出未生效。
  分配器 `SpeakerIdentityAssigner` 与鸿蒙逐条等价（主机参考对拍 `SpeakerIdentityParityTest`），
  时间线 / 环形缓冲 / 身份解析三层与鸿蒙同一组单测期望。**安卓真机（一加 PHK110）客户 4 条录音实时
  对比**：声纹身份 DER 时长加权 **5.63%**（混淆 0.0 / 0.0 / 0.9 / 0.0%），同一次运行的模型槽位 12.02%，
  独立 `model` 臂 12.11%（与 0.3.26 两端真机记录的 12.10% 一致）；工单录音 `111223-816` 混淆 23.5% → 0.9%；
  RTF 0.087~0.099 未抬高。代价：短于 0.5 s 的段不赋身份报 `-1`，漏检略增（最多 +1.6pp）。
  `modelSpeakerIndex` 与 `speakerIndex` 只在重叠区间可能不同（模型侧取排序首个槽位，不套用延续规则）。
  详见 `docs/speaker/ANDROID_VOICEPRINT_IDENTITY_DEVICE_20261105.md`。留一标定 34/34、工单 4/6 仍是
  鸿蒙链路数字；发热对照臂（`DqThermalLongRunTest -e identityMode model`）与 release 构建待下一轮。

- **静音时被转写出"嗯"：非空文本现在必须有独立于识别器的证据才发布。** 客户报在没有人声
  输入时反复转写出"嗯"。机制已定位：识别器在真人声之后的长静音里会吐出零散短 token，
  **与输入电平无关**（同一段近似数字静音，前面放 3 秒真人声就出、放数字零则九个电平全不出，
  原始 −92.7 dBFS 即触发）。原先 `EffectiveSpeechBuffer.resolveFinal` 只在文本为空时才可能
  不发布，非空文本无条件放行；其声学 run 只服务说话人打分，唯一会丢弃无支撑文本的
  `InitialSilenceTracker` 又只管会话开头。现新增一道发布判定：非空文本需有按
  `PUBLISH_RMS_THRESHOLD`（0.0002，≈ −74 dBFS）确认的声学 run，或原生 VAD 确认过的 run
  （新增 `vadConfirmed`，只由 `confirmSpeech()` 置真——`asrSpeechConfirmed` 来自识别器自己，
  用它验证识别器的文本是循环论证）。**不复用 0.01 那条阈值**：实测拿它决定发布会丢掉
  13.3% 的真实远场结果（丁桥 12/90、AISHELL-3 61/500），它继续只服务说话人打分。
  采用值的实测影响为零：丁桥远场 90 段、AISHELL-3 500 条均 0 丢弃，客户那段 42.2 s 近静音
  被丢弃。**已知限制**：丁桥 204 段真实房间静音的最大窗 RMS 中位 −24.4 dBFS，远在安全带
  之上，所以本门禁挡的是近似数字静音、**挡不住普通房间噪声里的幻觉**；客户提供的复现文件
  不是 SDK 实际输入（立体声、左声道全零），故是否覆盖现场仍待客户侧输入转储确认。
  两端同步，阈值与判定逻辑一致。详见 `docs/speaker/SILENCE_FILLER_HALLUCINATION_20261102.md`。
  **真机 A/B（2026-11-02）**：带修复与不带修复两个构建在同一台鸿蒙设备、同一用例上输出逐字相同——修复不损伤真实语音，但**该现象在真机上改前改后都不复现**，所以真机测试不能证明它消除了客户报的现象，只能证明无回归。

- 角色分离（说话人分离）的模型与链路整体更换为 Sortformer-66M-4spk 端到端流式模型，原
  pyannote 分割 + WeSpeaker 嵌入 + PLDA/VBx 聚类（Community-1）链路整体移除，**不保留后备**。
  四张 ONNX 图覆盖全部算法逻辑（含 speaker-cache 状态机），9.92 s 块提交 + 可选块内预览；
  四个槽位是模型自己的到达顺序身份、整个会话稳定，Kotlin 侧不再做任何聚类或重标注。
  与鸿蒙 0.3.26 共用同一份 `sortformer_diarization.cpp`，平台差异只在资产读取、线程 QoS、
  日志与语言绑定。精度（openbench-der-v1，collar 0 / 计重叠 / Hungarian / UEM 受限，客户现场
  4 条录音）：全集 DER **12.10%**，与鸿蒙同口径同录音的 12.10% 一致，逐条 3.01 / 13.56 /
  26.24 / 6.41，与鸿蒙最大差 0.06pp；原 Community 链路在同一口径下为 24.89%。
  一加 PHK110 实测角色分离推理 RTF 0.120。公开接口与回调顺序不变，`speakerIndex=-1` 仍表示
  未定归属。**模型文件与厂商交付不是逐字节相同**，差异与原因见
  `docs/speaker/SORTFORMER_ANDROID_MODEL_DIVERGENCE_20261030.md`。
  **已知未解决**：长会议中段可能出现成片无角色输出（两端共有，见
  `docs/speaker/SORTFORMER_COVERAGE_HOLE_20261030.md`）。
- 主说话人 VAD（Speaker VAD）：目标人确认后出现连续低分窗口时，不再把混入接话人首句的整句当作目标人 final 发出。接入与鸿蒙同一套 `SpeakerTurnFinalizer`：以声学静音谷、分数转折和 ASR token 时间戳生成换人候选，取左右各一个窗长做目标/非目标声纹复核，目标人前缀在新 stream 上重新解码后作为 final 发出，换人点之后的音频重放到新一段并按非目标人走 `onFinalRejected`，直到声纹窗口重新确认目标人。找不到可复核边界时沿用原先的立即 endpoint。主机 aishell3 99 对异说话人无间隙拼接会话（默认 0.35 / 1.5 s / 0.5 s / 连续 2 次）：78.8% 得到切点，平均非目标泄露 1.58 s → 0.37 s，切点误差 p50 −0.10 s（p10 −0.48 s，p90 +0.25 s）；评测脚本 `asr/tools/speaker/16_eval_speaker_turn_split_aishell3.py`。未移植鸿蒙的 pyannote 换人分割辅助判定。公开 API 不变。
- 换人收尾兜底补上两处判断，真机 6 例「机主一段后无间隙接另一人 1.4~1.6 s」从 4 例泄露改为 6 例全部拦住。其一：流式已确认离场但声学解析器要求更多上下文、而音频到此为止时，退机主的保守前缀而不是放行已知混合的整句（此前该入口遇到待处理离场即返回，恰在最该兜底时退出）。其二：收尾那 1.2 s 切片按实测空带下沿 0.45 判离场，不再只按配置阈值——实测同一注册下机主短句最低 0.525（1.0~3.0 s 为 0.525/0.600/0.603/0.636），非机主最高 0.459，0.35~0.52 之间是空带，而真机上一段非机主尾音打 0.445 曾越过默认阈值 0.35。未经流式确认的句子其句级分同样需过该下沿。代价是机主句尾可能被保守切点截掉几个字；注册音与测试音同源使机主一侧偏乐观，跨会话注册需用客户声纹复测。证据见 `docs/speaker/SPEAKER_TURN_ANDROID_DEVICE_20261030.md`。公开 API 与回调契约不变，被判非机主仍为空 final。
- 热词不再吞掉后续文字（sherpa 补丁 `0036` / `0037`，与鸿蒙共用同一份源码补丁）。其一：多字热词的首字加分封顶 1.0——首字此前与整条热词同权重，在还没有任何证据表明后续字会出现时就能压掉同音字，客户热词表含「遣返」时手机号首位被改写成「遣」。其二：半匹配前缀连续输出 1 秒空白即强制结算失效——退还机制只在吐出非空字符时生效，于是停在半匹配上的路径可以一直输出静音仍压住真实数字，造成其后整段被删。主机 500 条热词语料回归（逐词 3.0 + 警务预置池）：整体字错率 1.021% → 1.075%，热词召回 97.25% → 97.09%（619 个实例少命中 1 个）。真机 7 例客户录音夹具全部正确，含客户原样 53 词表。公开接口与热词入参格式不变，预置池 1.0 与单字热词行为不变。
- 调用方热词（`sysGeneralLexicon`）改为逐词加权 3.0，警务预置池（车牌/派出所/术语）保持 Police 1.4.0 校准的 1.0。此前两者共用 1.0，业务专名压不过同音常用词（「鼎桥」被识别成「顶桥」）。公开 API 与热词入参格式不变；`AsrConfig.hotwordsScore` 的语义收窄为「未逐词标注时的兜底分」。
- 鸿蒙诊断流的 `hotwordCount` 修正为统计引擎级 `sysGeneralLexicon`。此前读的是 `StartParams` 上并不存在的 `hotwords`，该字段恒为 0，排查热词未生效时会误导成「热词没传进来」。

## [0.3.8] - 2026-09-18

- 角色定稿按完整原 ASR 句子输出；句内多人、重叠或未解决的未知不强归单一人物。`secondarySpeakerIndexes` 可记录句内人物，不能单凭非空判定重叠，迁移见 `UPGRADE_0.3.8.md`。
- 改善已确认客户录音中的同人重复建档、早期声音漏建档及部分主讲漏标；增加端侧 CAMPPlus 互补声纹证据，恢复客户离线录音中的角色4。MOSS仅用于研发标注，不进入SDK。
- 保留原始角色时间线、有限 UNKNOWN 推断标记和已提交窗口冻结。ASR final/last/complete 生命周期不变；修复范围为客户录音收益，剩余身份误认、未知及性能代价在升级说明中保留。

## [0.3.7] - 2026-09-17

- Android 公开 beginTime/endTime 改为与角色 token、鸿蒙一致的毫秒四舍五入，消除浮点截断造成的负时长尾字；与旧版数值最多相差 1 ms。
- Demo 按 sourceUtteranceId 展示完整原句，并保留角色详情、混合角色、UNKNOWN、推断及重叠标记；对齐鸿蒙展示，不将可读性改善宣称为身份精度修复。
- ASR final/last/complete 与角色窗口冻结契约不变。通用角色身份精度及 Android 后台/锁屏可靠性仍未通过验收。迁移见 `UPGRADE_0.3.7.md`。

## [0.3.6] - 2026-09-17

- 相对 0.3.5，更新主讲人相对音量准入和有真实取样支持的最终身份匹配，修复已验证录音中的主要发言串人；默认角色上限仍为 4。
- 保留完整词语和真实换人；同句有限 UNKNOWN 补全显式返回 `speakerInferred=true`、`confidence=0`，原始声学时间线不变。
- 生命周期和多批角色回调沿用上一版。短插话、轻声和重叠身份精度仍有限制，通用角色精度验收未通过；范围及迁移见 `UPGRADE_0.3.6.md`。

## [0.3.5] - 2026-09-16

- 接续 0.3.4 预览能力；上一正式交付为 0.3.3，完整范围见客户 `UPGRADE_0.3.5.md`。
- token 时间戳和鼎桥 beginTime/endTime 改为 session 输入音频时间轴，跨句不归零；业务端应移除自行叠加的时间补偿。
- 修复角色尾窗等待期间空兜底覆盖真实尾句；保持唯一 last 后唯一 complete。
- 同步角色身份证据、短片段建档与文本分窗修复，以及语音结束事件、初始等待、冷启动回灌和资源回收修复。
- Demo 显示角色中间/最终状态并保留 SDK 编号，支持文件输入，会议 vadEnd 为 800ms。
- 提供 Release 和 Diagnostics SDK、Demo 及独立源码。四人重叠发言精度仍未通过，不以生命周期通过替代精度验收。

## [0.3.4] - 2026-08-28

> 本版本记录已核对至 HarmonyOS 0.3.12 的 Android 对齐工作。当前交付状态为
> `PREVIEW / NON-CANONICAL`；完成同一最终提交的真机发布门禁后，才能登记为正式交付。

新增

- 新增 `shared/api-spec/dingqiao-asr-parameters.json` 作为 Android/HarmonyOS 鼎桥共同参数的
  单一来源，固定字段名、类型、默认值、范围、优先级和数值舍入；两端实现、客户文档和
  SDK-only 交付包均增加自动一致性门禁。
- 鼎桥适配层与 Demo 显式支持 `recognizerMode=short|long`。PTT、点击识别使用 `short`；
  长语音、填单和会议使用 `long`。
- `long` 使用与 Harmony 相同的 native stable-prefix 机制：不按固定 20/60 秒产生公开 Rule3
  final，内部压缩不改变公开 token、时间轴或 `isFinal` / `isLast` 语义。
- Dingqiao 适配层新增 `SpeechRecognizeSdk.setLogLevel(AmphionLogLevel)`，支持在
  `prepareRuntime` 前设置 `INFO` / `DEBUG`；默认仍为 `WARN`。
- 补齐 HarmonyOS 已公开的 `SpeechRecognizeSdk.getWorkPath()`、
  `DingqiaoRecognitionMode.SINGLE/CONTINUOUS` 兼容别名，并统一 `LicenseActivationResult`
  的默认值与非空错误消息。
- 补齐 HarmonyOS 同名 `LicenseDeviceIdProvider` 与 `init(context, provider)` 入口；更换 provider
  会使既有授权和 Runtime 失效，避免授权身份跨 provider 复用。新增
  `DINGQIAO_AUDIO_FRAME_BYTES_20MS` 同名常量，并保留 Android 旧常量名兼容。
- 新增编译期隔离的 `diagnostics` SDK 变体及 `exportDiagnostics`：普通 debug/release 包不采集，
  专用变体有界导出匿名会话事件、callback/timeline、实际 PCM/WAV、资源采样、崩溃恢复 journal、
  model/build identity 和 schema v2 manifest；旧 `configureDiagnostics` 仅保留源码兼容，
  不允许运行时开启。
- 新增完全离线 Speaker Diarization：公共配置/增量更新/最终结果与 HarmonyOS 同名；使用同一
  `pyannote-segmentation-3.0.onnx` powerset mask 和 `eres2net.onnx`，支持重叠说话、在线稳定 ID、
  最终全局聚类及 ASR/diarization finish 双路屏障。
- Police 后处理新增与 HarmonyOS 相同的 LAC 人名识别与声调拼音纠正，候选来自
  `sysGeneralLexicon`，模型异常 fail-soft 保留原文。

兼容性

- Android 与 HarmonyOS 的 Speaker VAD 默认值统一为阈值 `0.35`、窗长 `1500 ms`、步长
  `500 ms`、连续低分窗口 `2`；布尔能力开关仅接受布尔值，毫秒/计数参数统一四舍五入。
- 两端仅支持 `online=OFFLINE(1)`；传入其他值时均在创建引擎阶段明确失败，不再由一端静默接受。
- 声纹同步注册失败统一通过 `VoiceprintRegisterResult.status/message` 返回；授权的应用、证书或设备
  绑定失败统一映射为公开错误 `LICENSE_DEVICE_MISMATCH(1002200033)`，客户无需维护平台错误分支。
- 普通旧调用未传 `recognizerMode` 时保持 `short`；严格布尔
  `enableContinuousRecognition=true` 且未显式配置模式时使用 `long`，会话级显式配置优先。
- `endpointMaxUtteranceMs` 仅在 `short` 生效；`long` 仍由自然静音或调用方 `finish` 收口。
- `finish -> shutdown` 和 `finish -> setLicense` 会等待已接受音频的唯一 last/complete
  收口后再释放旧 Runtime；日志等级不进入识别控制路径。
- `onComplete` 后立即创建下一 session 时，先等待旧 decoder/native stream 静默；超时明确启动
  失败，不跨越尚未完成的 native 清理复用资源。
- 会议场景默认最长 2 小时；Demo、SDK 与交付包统一使用 Android `0.3.4` 版本身份，预览状态
  由验收材料和构建 provenance 明确标记，不冒充正式交付。

发布冻结

- 代码、模型、API、文档和交付脚本缺口已关闭；Android 制品版本升级为 `0.3.4`。在断网
  Speaker Diarization、LAC 和生命周期/声纹组合真机门禁完成前，只允许生成明确标记的预览包；
  正式发布账本必须绑定最终提交、验收证据和制品 SHA-256。

## [0.3.3] - 2026-07-30

新增

- 鼎桥适配层新增会话参数 `StartParams.extraParams["enablePoliceEnhancement"]`。默认 `true`
  保持既有行为；显式传 `false` 时 final 返回原始 ASR 文本，不执行警务术语、车牌和派出所归一化。

修复

- 修复 `EngineImpl.close()` 与 `SessionImpl.feedAndDecode()` 之间的 race：旧路径下主线程调 `engine.close()` 后立即 `vad.release()`，但 decoder 线程上「正在执行」的 feedAndDecode 仍可能调用 `Vad.isSpeechDetected()`，拿到已释放的 native pointer 直接 SIGSEGV（fault addr 0x0）。现在 `EngineImpl.close()` 会在 release vad 前 join 所有 session 的 decoder thread（超时 500 ms），确保「当前 feedAndDecode」跑完才释放 vad。

新增

- VAD 真正接入流式管线：`SessionImpl.feedAndDecode` 现在在 ASR 之上叠加 silero VAD 的 Gate + 主动 endpoint，speech 之后尾静音 ≥ `VadConfig.activeEndpointSilenceMs`（默认 500 ms）即主动出 final，比 `EndpointRules.rule2MinTrailingSilenceSec` 的 1.4 秒更敏感，显著缓解长句子说一半不切分的现象。
- 公开 API `VadConfig` + `VadModelType`：业务方可调 VAD 阈值 / min / max speech duration / 主动 endpoint 静音阈值。`AsrConfig.Builder.vadConfig(VadConfig)` 入口。
- `VadModelType.TEN_VAD` 枚举位预留（当前 AAR 未打包资产，选择会抛 `UnsupportedOperationException`），方便未来切换。
- ASR bundle 新增 `bbpe.vocab`（sherpa-onnx ssentencepiece 库专用的「token + score」两列文本词表，zh-en / yue-en 各一份，单份约 230 KB）：modeling_unit=bbpe 路径必备文件，sherpa-onnx 用它把热词字符串切成 BPE token，决定 `AsrConfig.Builder.hotwords()` 是否命中。
- 新增脚本 `asr/tools/09_export_bbpe_vocab.py`：把 google SentencePiece protobuf `.model` 转成 ssentencepiece 期望的两列文本 `.vocab`；模型导出阶段一次性运行即可。
- 商用离线装机 License（零网络）：`AmphionRuntime.init` 接入离线验签，新增公开 API `AmphionRuntime.licenseStatus()` 返回 `AmphionLicenseStatus`；`AmphionOptions` 扩展 `license` / `licenseAssetName`（默认 `amphion-license.lic`）/ `expiryGraceDays` / `licenseEnforcement`（`ENFORCE` 默认 / `PERMISSIVE`）。`.lic` 用 ECDSA P-256 + SHA256（minSdk 24 全覆盖）离线验签，正式设备白名单 license 默认校验签名、到期日、SDK 大版本 / 维护期、功能模块和设备 SN 白名单；applicationId / bundleName 仅作签发记录，不作为授权限制；签名证书 SHA-256 仅在 license 显式写入时校验。签名覆盖 payload 原始字节以规避 canonical JSON 歧义。公钥经 `gradle.properties.AMPHION_LICENSE_PUBLIC_KEY` 构建期注入 `BuildConfig`，为空时 SDK 处于 `DEV_UNLICENSED` 不校验（开发 / 内部构建无感）。
- 新增授权错误码 6001-6010（`LICENSE_MISSING` / `LICENSE_MALFORMED` / `LICENSE_SIGNATURE_INVALID` / `LICENSE_APP_MISMATCH` 保留 / `LICENSE_CERT_MISMATCH` / `LICENSE_EXPIRED` / `LICENSE_DEVICE_MISMATCH` / `LICENSE_SDK_MAJOR_MISMATCH` / `LICENSE_MAINTENANCE_EXPIRED` / `LICENSE_FEATURE_MISSING`），同步登记到 `shared/api-spec/errcodes.yaml` 6xxx 授权段（避开 4xxx 网络段）。
- 新增离线签发工具 `asr/tools/license/`：`gen_keypair.py` / `issue_license.py` / `verify_license.py` / `selftest.sh` + README；私钥与签发产物已加入 `.gitignore`。Python(cryptography) 签发与 JVM(java.security) 验签已实测互通。
- 新增文档 `docs/LICENSING.md`（行业调研 + 授权方案 + 防破解边界）；`docs/DELIVERY.md` 增 §3.6 武装构建与 §11 签发 / 计费 / 续费 / 审计 / 吊销 SOP；`docs/INTEGRATION.md` 增商用授权接入章节。

变更

- Android 大模型改为从 APK `AssetManager` 直接加载，ASR 与标点/ITN 并行初始化；模型使用
  aapt 固定免压缩传输后缀，避免首次启动复制约 260 MiB，也避免宿主未配置 `noCompress`
  时的整段解压。native 层直接 `mmap` APK 中的未压缩模型区间，并保留 ORT 快速会话选项。
  鼎桥 `prepareRuntime.onReady` 现在承诺默认中英模型已进入 SDK 模型池。
- 0.1.x ~ 0.2.0 期间 `vad(true)` 实际只构造了 silero `Vad` 对象但没参与解码；本版本起 `vad(true)` 真的会改变识别行为。开关含义不变；如果不想要新的主动 endpoint 行为，把 `activeEndpointSilenceMs` 设为 0 即可退化成「只做 gate / 不主动切」。
- 热词 tokenization 由 `cjkchar` 切换到 `bbpe`：之前用 `cjkchar` 是因为缺词表，sherpa-onnx 把汉字按 UTF-8 char 拆，但模型本身是 byte-level BPE，多数热词 OOV 后被静默 skip；现在配合 `bbpe.vocab` 走 byte-level BPE，热词真正映射到模型 token，`hotwords()` + `hotwordsScore` 才有放大效果。开关 / API 不变，业务方代码不动。
- AAR 体积小幅增加（~460 KB），首次启动会重新解包 zh-en / yue-en 两份 `bbpe.vocab`（SDK_VERSION bump 到 0.2.2）。注意中间一版 0.2.1 误把 google SentencePiece protobuf `.model` 当词表直接打进 AAR，会让 ssentencepiece 解析 segfault；0.2.2 改用同源导出的 `.vocab` 文本格式，闪退修复。
- SDK release 构建 `isMinifyEnabled` 由 false 改为 true：开启 R8，让 internal 的 license 验签逻辑在交付 AAR 中被混淆，抬高逆向门槛；公开 API 由 `proguard-rules.pro`（include `consumer-rules.pro`，新增 `AmphionLicenseStatus` / `LicenseEnforcement` keep）整体保留。改动后正式交付的 release 包必须真机回归（验证 R8 未误伤验签与 JNI），见 `docs/DELIVERY.md` §3.6。

## [0.2.0] - 2026-05

> 这是一次破坏性升级：API 表面减少 ~70%，全部模型整合进单个 AAR，业务方接入只剩 4 个公开类。

新增

- 顶层入口 `AmphionRuntime`：替代旧 `AsrSdk`，集 init / preInstall / create / version / release 于一体；调用方仅看到 4 个公开类即可完成全部接入。
- 公开 enum `AsrLanguage`：业务方在 `create(context, AsrLanguage.ZH_EN, config)` 时声明业务语言；不再暴露 modelId / version / model_type / decoding_method 等内部细节。
- SDK 内置全部模型：中英 ASR / 粤英 ASR / 标点 / 中文 ITN / VAD 5 类资产打进 AAR assets 的 `amphion-models/<bundle>/v1/` 下，`AssetInstaller` 在首次 create 或 preInstall 时一次性解到 internal storage。SDK 升级时按 `BuildConfig.SDK_VERSION` 重新解包，业务方代码无感。
- 内部 PostProcessor：在 ASR final 出来后串行做 ITN（仅 ZH_EN）→ 标点 → 单次 onFinal 派发，消除 0.1.x 时 sample 端「先出原文 → 异步替换」的 UI 抖动。
- 新增脚本 `asr/tools/08_pack_sdk_assets.sh`：把 5 类资产打进 SDK assets，缺失项自动调用 00_push_punct_model.sh / 00_push_weitn_fsts.sh 拉取。详见 `docs/DELIVERY.md`。
- 新增内部交付指南 `docs/DELIVERY.md`：从模型准备 → 打 AAR → 交付物清单 → 升级 SOP 的完整流程。
- 多语言预加载：`AmphionRuntime.preload(ctx, languages, config)` 一次性把多个语言的 OnlineRecognizer 加载到 SDK 内部 ASR 池；后续 `create(language)` 命中池 O(ms)、用户切换语言肉眼无感（先前每次切换需要 1~3 s 的同步加载）。共享 punct/itn 提到 `SharedPostProcessor` 单例（进程级一份），内存收益 ~80 MB；2 语言常驻 RSS ≤ 200 MB。详见 `docs/INTEGRATION.md` §11。
- 端侧标准指标：新增公开 data class `AmphionMetrics` + `AsrCallback.onMetrics(default no-op)`；每段话 onFinal 同帧派发 `kind=UTTERANCE`（含 utteranceE2eLatencyMs / firstPartialLatencyMs / decodeDurationMs / postProcessMs / rtf / nativeRssMb 等），engine close 派发 `kind=SESSION`（含 totalUtterances / avgRtf / p95Rtf / peakNativeRssMb）。指标同时通过 logcat tag `AmphionMetrics` KV 行输出，方便 `adb logcat -s AmphionMetrics` 直接拉取；schema 与未来鸿蒙端共用。详见 `docs/INTEGRATION.md` §12。

Breaking

- 删除公开类型：`AsrSdk` / `AsrSdkOptions` / `AsrLogLevel` / `ModelManager` / `ModelDescriptor` / `ModelFile` / `LocalModel` / `ModelDownloadCallback` / `ModelType` / `DecodingMethod` / `PunctuationConfig` / `PunctuationEngine` / `WeitnConfig` / `WeitnEngine`。后六者作为内部实现（`com.amphion.asr.internal.*`）保留；其它已经无对应概念。
- `AsrSdk.init/release/version` → `AmphionRuntime.init/release/version`；`AsrSdkOptions` → `AmphionOptions`；`AsrLogLevel` → `AmphionLogLevel`。
- `AsrConfig` 重写：删除全部模型路径字段（`modelDir` / `vadModelPath` / `homophoneLexiconPath` / `homophoneRuleFstsPath` / `lmModelPath` / `sampleRate` / `featureDim` / `decodingMethod` / `maxActivePaths`），新增 `punctuation` / `itn` / `vad` 三个 boolean 开关。`enableEndpoint` 重命名为 `endpoint`。
- `AsrSession.acceptPcmShort(samples, sampleRate)` / `acceptPcmFloat(samples, sampleRate)` → `acceptPcmShort(samples)` / `acceptPcmFloat(samples)`。SDK 锁定 16 kHz；不再接受其他采样率，业务方需自行重采样。
- `AsrCallback.onFinal(text, confidence)` 现在是后处理后的最终文本（已含 ITN + 标点），单段话只触发一次。0.1.x 时序「先出原文 final → 业务侧异步加 ITN/标点」整套被 SDK 内部接管。
- `AsrEngine` 构造器改为 `internal`；只能通过 `AmphionRuntime.create` 拿实例。
- 错误码全面精简（含义/编号都重新对齐）：
  - 1xxx 调用约定：`INVALID_ARGUMENT (1001)` / `SDK_NOT_INITIALIZED (1002)` / `SESSION_ALREADY_CLOSED (1003)`
  - 2xxx 资源：`LANGUAGE_UNAVAILABLE (2001)` / `ASSET_INSTALL_FAILED (2002)` / `STORAGE_INSUFFICIENT (2003)`
  - 3xxx 运行时：`DECODE_FAILED (3001)` / `POSTPROCESS_FAILED (3002)`
  - 9xxx native 兜底：`NATIVE_CRASH (9001)`
  - 删除：`INVALID_SAMPLE_RATE (1002)`、`MODEL_DIR_INVALID (2001)`、`MODEL_FILE_MISSING (2002)`、`MODEL_LOAD_FAILED (2003)`、`MODEL_MANIFEST_PARSE_ERROR (2004)`、`MODEL_TYPE_MISMATCH (2005)`、`SAMPLE_RATE_MISMATCH (3002)`、`NETWORK_UNAVAILABLE (4001)`、`DOWNLOAD_FAILED (4002)`、`SHA256_MISMATCH (4003)`、`IO_FAILED (5001)`
- SDK AndroidManifest 不再建议业务方声明 `INTERNET` / `ACCESS_NETWORK_STATE`：0.2.0 不发起任何网络请求。
- Sample app：删除 LandingActivity / EvalActivity / RecordSentenceActivity 等评估模式 + 相关资源；MainActivity 改为唯一 LAUNCHER，按住说话 + 中英/粤英切换。

兼容性

- AAR 体积从 ~30 MB 涨到 ~280 MB（包含全部模型），首次启动会有 5-30s 解包；详见 `docs/INTEGRATION.md` §10。
- SDK_VERSION 用作 `<filesDir>/amphion-runtime/install.flag` 的标识；SDK 版本变更会自动重新解包。
- Java 客户依旧能直接用所有公开 API（`@JvmStatic` / `@JvmOverloads` 已添加）。

依赖

- sherpa-onnx v1.13.1（third_party/sherpa-onnx submodule pinned tag）
- ONNX Runtime 1.24.3
- AGP 8.4.0 / Gradle 8.6 / Kotlin 1.9.22
- minSdk 24 / targetSdk 34

## [0.1.1-rc] - 2026-05 (撤回；0.2.0 直接超过本版)

新增

- ModelDescriptor 与 LocalModel 增加可选字段 `lang: String?`，对应 manifest.json 的 `lang` 字段（约定值如 `zh-en` / `yue-en`）。`ModelManager.listLocal()` 会在扫目录时顺便解析 manifest 把 lang 填回去；manifest 缺少该字段或解析失败时为 null，不影响列出。
- Sample app 新增「中英 / 粤英」RadioGroup，按 manifest.lang 自动绑定对应模型；切换时自动 stop 当前监听 + close 旧 engine + 用对应 modelDir 重建。详见 [README.md](../README.md) 的快速开始与 [asr/tools/MODEL_LAYOUT.md](../../../asr/tools/MODEL_LAYOUT.md) 的「同时部署多语言模型」一节。
- 新增错误码 `MODEL_TYPE_MISMATCH (2005)`：在加载 zipformer transducer 之前 SDK 会扫 encoder ONNX 的 metadata 区段，校验 manifest.model_type 与模型实际结构（zipformer1 vs zipformer2）一致；不一致直接抛该错误码，避免 sherpa-onnx 走错 InitEncoder 路径找不到 metadata key 直接 native abort。同步更新 [shared/api-spec/errcodes.yaml](../../../shared/api-spec/errcodes.yaml) 与 iOS `AsrErrorCode.modelTypeMismatch`。
- 新增 SDK 公开 API `WeitnConfig` / `WeitnEngine`：封装我们 fork 的 sherpa-onnx 中 vendored 的 [WeTextProcessing](https://github.com/wenet-e2e/WeTextProcessing)（Apache-2.0）中文 ITN 三段式 runtime（`tagger.fst → C++ token reorder → verbalizer.fst`），覆盖小数 / 单位 / 日期 / 时间 / 货币 / 百分比 / 电话号码 / 身份证号等场景。`normalize(text): String` 同步接口；构造期 native 加载失败抛 `IllegalStateException`（含 `MODEL_LOAD_FAILED` 错误码），调用期 native 抛出归一为 `AsrError(NATIVE_CRASH)` 走 `errorHandler` 回调，不向上传播。线程安全，`close()` 幂等。新增 5 条 `WeitnConfigTest` 覆盖 tagger / verbalizer 文件存在性校验。详见 [docs/INTEGRATION.md §12.4](INTEGRATION.md)。
- 新增 iOS 公开 API `WeitnConfig` / `WeitnEngine`（与 Android 对齐）；底层通过 Swift wrapper `SherpaOnnxWetextItnWrapper` 调 C-API；xcframework 由 `asr/ios/build_xcframework.sh` 一键产出后自动带 wetext。
- Sample app 新增 `WeitnAssetInstaller` 与 [asr/tools/00_push_weitn_fsts.sh](../../../asr/tools/00_push_weitn_fsts.sh)：脚本支持两种 fst 来源（本机 pip 编译 / 环境变量直拉预编译产物），push 到 external `asr-weitn-import/`，sample 启动时一次性搬到 internal `<filesDir>/asr-weitn/{zh_itn_tagger.fst,zh_itn_verbalizer.fst}`。MainActivity 把 sw_itn 接管为 WeText 开关：fst + engine 双就绪后自动开一次；ASR final 出来后按 `WeitnEngine.normalize → PunctuationEngine.addPunctuation` 顺序异步刷 UI。
- 新增 SDK 公开 API `PunctuationConfig` / `PunctuationEngine`：封装 sherpa-onnx CT-Transformer 中英双语标点模型，提供 `addPunctuation(text): String` 同步接口；构造期 native 加载失败抛 `IllegalStateException`（含 `MODEL_LOAD_FAILED` 错误码），调用期 native 抛出归一为 `AsrError(NATIVE_CRASH)` 走 `errorHandler` 回调，不向上传播。线程安全，`close()` 幂等。新增 5 条 Builder 单测覆盖参数校验。详见 [docs/INTEGRATION.md §12.6](INTEGRATION.md)。
- Sample app 新增「标点 (CT-Transformer)」Switch：默认关，开启时异步加载 ~62 MB INT8 模型（~1 秒），关闭时立即释放 ~70 MB native 内存。final 文本先以无标点版立刻显示，标点 ~30 ms 后回来按行 id 替换；标点失败时静默回退。录音 / 切换中 Switch 灰禁。模型由 `asr/tools/00_push_punct_model.sh` 下载（cache + sha256 校验）+ adb push 到 external，sample 启动时 `PunctModelInstaller` 一次性搬到 internal `<filesDir>/asr-punct/`。详见 [README.md](../README.md) 的「可选：开启标点（CT-Transformer 中英双语）」与 [asr/tools/MODEL_LAYOUT.md §7](../../../asr/tools/MODEL_LAYOUT.md)。

Breaking

- 删除旧 ITN 入口 `AsrConfig.Builder.enableInverseTextNormalization(File)` / `enableInverseTextNormalization(List<File>)`，对应 `AsrConfig.itnRuleFstsPaths` 字段一并移除；iOS 端 `AsrConfig.enableInverseTextNormalization(ruleFsts:)` 与 `itnRuleFstsPaths` 同步移除。迁移到独立的 `WeitnEngine`（详见上面新增段落与 [docs/INTEGRATION.md §12.4](INTEGRATION.md)）。背景：旧 `itn_zh_number.fst`（k2-fsa/colab 单 fst，~25 KB）只覆盖一/二/.../九 的数字数词，无法处理「两点五八万」「幺三五七零八四」「二零二六年五月十五日」等真实业务高频 case；WeTextProcessing 业界 SOTA、社区活跃维护，体积代价（2-4 MB）由 native 路径走 adb push / CDN 拉取消化，APK 不增大。
- 同步删除 sample 端 `ItnPostprocess` / `ItnPostprocessTest` / `ItnAssetInstaller` / sample assets `asr-itn/` / `asr/tools/00_download_itn_fst.sh`：WeText ITN 内置了「幺/两 → 1/2」cardinal 规则，sample 侧的"幺补丁"逻辑不再需要。

兼容性

- 由于 lang 是带默认值的可选字段，Kotlin 调用方无需改动；Java 调用 `new LocalModel(...)` / `new ModelDescriptor(...)` 时若使用旧的位置构造器，需要补一个 `null` 参数（也可改用 `copy(lang = ...)`）。
- `MODEL_TYPE_MISMATCH (2005)` 是新增错误码，复用了 0.1.0 时已废弃的 2005 槽位（原 MODEL_CHECKSUM_FAILED 已重命名为 SHA256_MISMATCH (4003)，槽位空闲）。
- 仓库子模块 `third_party/sherpa-onnx` 当前指向我们的本地 `amphion-wetext` 分支，commit 基于上游 v1.13.1 + WeText vendor 改动。业务方接入时若需 mirror，请把 `amphion-wetext` 分支 push 到自家 fork 后修改 `.gitmodules` url；本仓库默认 url 仍指向上游 k2-fsa/sherpa-onnx，submodule update 后需手动切换到 amphion-wetext SHA。

## [0.1.0] - 2026-05

仓库拆分首版（在新 amphion-runtime 独立仓库内的第一个 tag）。

变更

- 全部 AsrErrorCode 常量与名称对齐 [shared/api-spec/errcodes.yaml](../../../shared/api-spec/errcodes.yaml)（与 iOS 完全一致）。常量重命名清单：
  - `INVALID_CONFIG (1001)` → `INVALID_ARGUMENT (1001)`
  - `INVALID_ARGUMENT (1002)` → `INVALID_SAMPLE_RATE (1002)`
  - 新增 `SDK_NOT_INITIALIZED (1003)`
  - `MODEL_DIR_NOT_FOUND (2001)` → `MODEL_DIR_INVALID (2001)`
  - `MANIFEST_PARSE_FAILED (2006)` → `MODEL_MANIFEST_PARSE_ERROR (2004)`
  - `SESSION_RELEASED (3001)` → `SESSION_ALREADY_CLOSED (3001)`
  - `SAMPLE_RATE_MISMATCH (3004)` → `SAMPLE_RATE_MISMATCH (3002)`
  - `NETWORK_FAILED (4001)` → `NETWORK_UNAVAILABLE (4001)`
  - `DOWNLOAD_TIMEOUT (4002)` → `DOWNLOAD_FAILED (4002)`
  - `MODEL_CHECKSUM_FAILED (2005)` → `SHA256_MISMATCH (4003)`
  - `PERMISSION_DENIED (5001)` → `IO_FAILED (5001)`
  - `STORAGE_FULL (5002)` → `STORAGE_INSUFFICIENT (5002)`
  - 删除：`MODEL_VERSION_MISMATCH (2004)`、`SESSION_NOT_STARTED (3002)`、`DOWNLOAD_CANCELLED (4003)`、`UNKNOWN (9999)`（取消下载等情况现归入 `DOWNLOAD_FAILED`）
- AsrConfig：manifest.json 中的 `decoding_method` 与 `max_active_paths` 字段会被 SDK 真正读取并应用，作为 Builder 默认值的覆盖；调用方显式调用 `.decodingMethod()` / `.maxActivePaths()` 仍优先生效（详见 INTEGRATION.md 第 7 节）。
- 加载时新增日志：tag AsrSdk 会打印 manifest overrides 以及 effective decoding method，便于现场排查。
- 仓库迁移：从 sherpa-onnx 主仓内的子目录迁移为独立仓库 amphion-runtime；sherpa-onnx 通过 third_party/sherpa-onnx submodule 引用，公司侧不再 patch sherpa-onnx 源码。

依赖

- sherpa-onnx v1.13.1（third_party/sherpa-onnx submodule pinned tag）
- ONNX Runtime 1.24.3
- AGP 8.4.0 / Gradle 8.6 / Kotlin 1.9.22
- minSdk 24 / targetSdk 34

新增

- 公开 API：AsrSdk / AsrConfig / AsrEngine / AsrSession / AsrCallback / AsrError / ModelManager / ModelDescriptor
- 流式中英混合识别（基于 streaming Zipformer Transducer，INT8 量化）
- 端点检测（sherpa-onnx 内置 endpointing）
- 热词支持（初始化时传一组词，提升业务领域识别率）
- 模型分发：HTTP 下载 + SHA256 校验 + 本地版本管理
- ProGuard / R8 友好（consumer-rules.pro 自动接管）
- Java 互操作性（公开 API 不使用 Kotlin-only 特性）
- ABI：arm64-v8a（默认），可选 armeabi-v7a

依赖

- sherpa-onnx v1.13.1
- ONNX Runtime 1.24.3
- AGP 8.4.0 / Gradle 8.6 / Kotlin 1.9.22
- minSdk 24 / targetSdk 34
