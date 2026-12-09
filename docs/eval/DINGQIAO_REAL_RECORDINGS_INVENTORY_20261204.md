# 鼎桥真人验收录音总清单与缺项（AF-397 / AF-398）

盘点日期 2026-12-04，2026-12-06 补 1202 批次与复核说明，2026-12-09 补录 `human05` 第五轮复核版本。逐文件明细见同目录
`dingqiao_real_recordings_local_20261204.csv`（批次、问题编号、来源、路径、时长、SHA-256、重复映射）。
路径相对 `~/amphion-evidence/`。**本文件与 CSV 都不含音频**；客户原音只在获授权的内部存储与评测环境里使用。

## 一、口径

- 覆盖范围：鼎桥相关的真人验收录音，含客户提供的原音与我方内部实录；合成/TTS 语料不在本清单（另见警务 V6 合成集）。
- 去重按音频内容（SHA-256）判定，同内容不同文件名保留对应关系，在 CSV 的 sha256 列标 `dup of <另一路径>`。
- 录屏 `mp4`、跟踪表 `xlsx` 不入库，只在证据目录留存。

## 二、test-eval（EvalHub）上已有的鼎桥真人/客户录音

12-04 核对结论：**47 个数据集版本**（asr 32、diarization 9、hotword 4、target-speaker 2，另有 deepfake 3 的真人部分），
去衍生版本后 **13 个独立批次**，COS `files.json` 齐全，ae 登记形如 `evalhub/<分类>.dingqiao-*`。
端侧 11-20 之后用过的真人集全部在库，**无需重复注册**：

| test-eval 引用 | 条数 | 人工核验 | ae 登记 |
| --- | --: | --: | --- |
| `asr/dingqiao-asr-police-cmd@20261020-jyjy-v6-human05` | 120 | 34 | `evalhub/asr.dingqiao-asr-police-cmd@v2-20261209`（配套 `-quality`：`evalhub/asr.dingqiao-asr-police-cmd-quality@v2-20261209`） |
| `asr/dingqiao-asr-police-cmd@20261020-jyjy-v6-human04` | 137 | 39 | `evalhub/asr.dingqiao-asr-police-cmd@v1-20261028`（历史版本，不可变保留） |
| `asr/dingqiao-asr-police-cmd@20261020-jyjy-v6-human01` | 166 | 46 | 同 ID 早期版本（v1 登记指向 human04，v2 指向 human05） |
| `asr/dingqiao-jyjy-customer-retest@v1-20261118` | 65 | 30 | `evalhub/asr.dingqiao-jyjy-customer-retest@v1-20261118` |
| `asr/dingqiao-android-source-types@v1-20261118` | 78 | 75 | `evalhub/asr.dingqiao-android-source-types@v1-20261118` |

取数方式：`ae eval-sets list --project evalhub`、`ae eval-sets show <引用>`；离线评测在 `after-training.yaml` 写
`eval_set: evalhub/asr.<ID>@vN-日期`（需 ae main 982afa9 之后）；或 evalhub 仓库 `tools/evalhub_fetch.py export '<引用>' ./out`。
原件在 COS `anfeiweng-audiollm-resource-1373259071:amphion-eval/datasets/asr/<ID@版本>/`。

**口径更正（12-04）**：`human01～human04` 不是四位录音人，而是同一批 166 条 PTT 录音的四轮人工复核版本
（02 复听 5 条；03 去 14 条听不清 → 152；04 再去 15 条 → 137），同 ID 音频逐字节相同。去重后真人 PTT 共 166 + 65 = 231 条。
每版只有 39～46 条参考是人工核验，其余是按《警言警语 V6.0》机器对齐，复评时应按 `annotation.status` 分开报两档。

**12-07 复核结论**：用 `ab`（AmphionBucket）直接查 COS 已核实——`amphion-eval/datasets/` 下
asr 共 40+ 个数据集版本（含 `dingqiao-asr-police-cmd@…human01~04`、`dingqiao-jyjy-customer-retest@v1-20261118`、
`dingqiao-android-source-types@v1-20261118` 等），diarization 9、hotword 4、target-speaker 4 也都在，
`eval-sets/evalhub/<分类>.<ID>@<版本>/eval-set.yaml` 登记条目齐全。**12-04 的「已发布、无需重复注册」成立。**
另外记一条口径差异：Flow「评测平台」的只读目录 `evalhub_list_published_datasets` 只返回 1 个 ASR 数据集
（`aishell1-zh-regression-100@20261021-official01`），范围比 COS 里的实际数据集窄得多，**不能用它判断是否已入库**，
要查就用 `ab ls anfeiweng-audiollm-resource-1373259071:amphion-eval/datasets/<分类>/`。

**12-09 第五轮复核更新（human05）**：在 `human04`（137 条、39 条人工核验）基础上剔除 17 条问题音频
（16 条录音不清或被截断，含 5 条原标人工核验 `dq-16227f19f94ab992`、`dq-259ed43f2206f509`、`dq-fd91d52c7d607899`、
`dq-5c2428a554f55665`、`dq-e09a4510ba66884a`；另 1 条末尾有旁人说话 `dq-21f2b941d0a6bbd9`），
按不可变版本规范新发布 `asr/dingqiao-asr-police-cmd@20261020-jyjy-v6-human05`（120 条、34 条人工核验、`0.047 h`）
及复测副本 `asr/dingqiao-asr-police-cmd-quality@20261020-jyjy-v6-human05`，对应登记
`evalhub/asr.dingqiao-asr-police-cmd@v2-20261209` 与 `evalhub/asr.dingqiao-asr-police-cmd-quality@v2-20261209`。
原有 `human04` 与 `v1-20261028` 保持不动；`asr/dingqiao-jyjy-customer-retest@v1-20261118` 中 5 条「两卡」已核对均为
`verified`，按参考说明保留未剔除。上述 COS 远端文件已回读完成 SHA-256 逐字节核对，并同步本机证据目录
`20261120-scene-eval/data/{cmd,cmd16}/asr/dingqiao-asr-police-cmd@20261020-jyjy-v6-human05`。

## 三、端侧本机持有、未入 test-eval 的录音

CSV 共 93 行（客户 57、内部 36），11 个批次，去重后 82 份独立音频。

**客户原音 8 + 1 个批次**：0918 会议 816、会议 257、1027 热词、1110 邮件（会议 4 段 + voicetrans，其中 3 段与
`#35`/`#36`/`#77` case 字节相同；另有 #36「会议」63 s）、1111（PTT、#98 abca）、1117/1118（#29 两份、#97、#98 r3 + 注册样本）、
1124（#29、#100/#102 + 注册）、1127（#87、#92、#99 + 注册）、1130 复测（#88 禁赌、#92 鸿蒙关麦、#98 + 注册、机主语料、关麦录音），
以及 12-06 新增的 **1202 问题单 69/99**（见第六节）。

**内部实录 36 份**：自录剧本 1A/1B/2A 的 MIC+VR 6 条、AF-259 自录 17 条、机主识别自造约 19 条、SourceType 剧本 9 条；
参考文本齐全，可直接入库。

## 四、云端持有、端侧未见原件（需云端对账）

1124/1127 问题原音套件 44 条（应与第三节大量重复，按 SHA 对）、#91 Iflytek 录音、1117 回归 #98/#100 录音、
rootcause/online1201 语料、AF-251 声纹互测样本。

## 五、缺件与授权受限

1. **#36 原始录音** `meetingMinutes-20261110-102005-781.wav` 云端未迁移，正向客户索取；端侧 `issue36.wav`（63.3 s）疑为同一录音
   （原始文件名丢失），SHA 在 CSV，请云端核对。
2. 1130 复测的 4 个 rar 未展开。
3. **客户 11-30「禁赌」录音**云端记录为「我方没有」（AF-248），端侧已持有 `smartFill-20261130-145630-338.wav`，应先同步云端。
4. AF-251 声纹互测样本：参与人授权仅限本次评测、用完删除，**不入库**。
5. 鉴伪集 1000 条真实切片的来源映射待云端补。
6. 录屏 `mp4`、跟踪表 `xlsx` 不入库。

## 六、12-06 新增：1202 问题单 69/99 批次

客户 12-02 两端同场录制，随 `问题单69问题单99.rar` 交付，共 10 份音频（CSV 末 10 行）：

| 文件 | 时长 | 说明 |
| --- | --: | --- |
| `Iflytek_SmartQuiz_20261202_150211_069.wav` | 36.4 s | #69 安卓侧 SDK 输入，机主/旁人交替各 3 轮 |
| `smartChatVoiceTrans-20261202-150213-203.wav` | 37.6 s | #69 鸿蒙侧同场录制 |
| `enroll_android/enrollment_{near,mid,far}.wav` | 6.1 / 7.0 / 8.0 s | #69 安卓机主注册样本 |
| `enroll_harmony/enrollment_{near,mid,far}.wav` | 6.0 / 6.0 / 8.0 s | #69 鸿蒙机主注册样本 |
| `Amphion_SmartQuiz_20261202_151251_485.wav` | 62.6 s | #99 安卓侧，8 个两字人名热词 |
| `smartChatVoiceTrans-20261202-151252-704.wav` | 68.8 s | #99 鸿蒙侧同场录制（比安卓多末句，含「林立」） |

参考文本：#69 为 6 句设备指令，#99 为 8 句人名场景；两端逐帧录屏文本与分析结论在
`~/amphion-evidence/20261206-issue69-issue99/REPORT.md`，热词表随件（`离线热词文本.txt`，8 个人名带拼音列）。
入库价值：#69 是机主/非机主交替的真人机主识别集（旁人对注册 0.09～0.27、机主 0.69～0.77，边界清晰，适合做门禁回归）；
#99 是两字人名热词集。两批都**尚未注册**，列入 AF-399。

## 七、AF-399 注册计划（按优先级）

1. **1202 问题单 69/99**（10 份）：#69 进 `target-speaker`（带注册样本与机主/旁人时间轴），#99 进 `hotword`。
2. **内部实录 36 份**：参考文本齐全，按 `asr` 与 `target-speaker` 分类入库；AF-259 自录 17 条可作参数回归集。
3. **客户原音剩余批次**：先与第四节的云端套件按 SHA 去重，再按问题编号成批注册（#87/#92/#99/#100/#102/#29/#36/#88）。
4. 第五节第 1、3 条先补齐来源，再决定是否注册；第 4 条不入库。

### 注册方式（12-07 实测可用）

用本机 `amphionbucket` 的 `ab` 即可完成，不需要另外的 ae 环境：

1. 按规范在本地组目录：`audio/`（+ target-speaker 的 `enroll/<样本 id>/{near,mid,far}.wav`）、`dataset.yaml`、
   `manifest.jsonl`（每行一条：`annotation` / `audio` / `duration` / `id` / `labels` / `language` / `task` / `text`，
   target-speaker 另带 `speaker_audio`）、`files.json`（相对路径 → sha256，不含自身）。
2. `ab push <本地目录> anfeiweng-audiollm-resource-1373259071:amphion-eval/datasets/<分类>/<ID>@<版本>/`
   （先 `--dry-run` 查冲突；已发布版本不可变，改内容要起新版本号）。
3. 建登记条目 `amphion-eval/eval-sets/evalhub/<分类>.<ID>@<版本>/`，内含 `eval-set.yaml`
   （`evalhub.ref` / `cos` / `files_json_sha256` / `manifest_sha256` / `samples` / `hours` / `scenarios` /
   `annotation_status` / `published_at`）与只含它自身哈希的 `files.json`。
4. `published_at` 用北京时间 `+08:00`，与目录里其它条目一致。

### 注册结果（12-07，全部完成）

共 9 个数据集版本，`annotation_status` 均为 `unverified`、`scoring_ready: 0`（参考文本未逐字人工核验，暂不计分），
远端 `files.json` 与 `manifest.jsonl` 哈希已与本地逐条核对一致，`eval-sets/evalhub/` 登记条目齐全。

| test-eval 引用 | 样本 | 内容 |
| --- | --: | --- |
| `target-speaker/dingqiao-owner-gate-1202@v1-20261207` | 2 | #69 机主/旁人交替两端录音 + 各端 near/mid/far 注册样本；labels 带分段时间轴、CAM++ 分数、期望发布与不应发布文本 |
| `hotword/dingqiao-hotword-names-1202@v1-20261207` | 2 | #99 两字人名热词两端录音；labels 带 8 个热词（含拼音）与两端设备输出 |
| `target-speaker/dingqiao-edge-owner-synth@v1-20261207` | 12 | 自造机主门禁语料，易区分组（机主民警 A）+ 擦线难样本组（机主说话人 B），各带三段注册录音；labels 带期望行为与修前实测分数 |
| `diarization/dingqiao-edge-roleplay-selfrec@v1-20261207` | 6 | 自录三剧本 × MIC/VR 各一份，真值为说话人数 |
| `asr/dingqiao-edge-script-selfrec@v1-20261207` | 11 | AF-259 自录剧本真机录音与裁剪/加噪派生版，派生条目带朗读剧本原文 |
| `target-speaker/dingqiao-customer-owner-cases@v1-20261207` | 5 | 客户 #87/#98/#100/#102 机主模式原音，4 条带客户随件注册样本 |
| `diarization/dingqiao-customer-role-cases@v1-20261207` | 6 | 客户 #29/#35/#36/#77 角色归属原音，真值为说话人数 |
| `asr/dingqiao-customer-issue-audio@v1-20261207` | 7 | 客户 #92 静音出字（含关麦双通道拆分）、#88「禁赌」、1110 转写与 1111 PTT 短句 |
| `hotword/dingqiao-customer-hotword-cases@v1-20261207` | 2 | 客户 1027 热词验收、#99「倪凯」原音 |

**逐条回填**见同目录 `dingqiao_real_recordings_registration_20261207.csv`（在盘点 CSV 上追加
`registered_ref` / `registered_sample_id` / `registration_status` 三列）。93 行的归属：

| 状态 | 行数 | 说明 |
| --- | --: | --- |
| `registered` | 58 | 作为用例音频入库 |
| `registered_as_enrollment(k)` | 30 | 作为某条用例的注册样本入库，`k` 是 `speaker_audio` 的键 |
| `already_in_library` | 4 | 按 SHA-256 命中库里已有集（0918 会议 816、会议 257、#36 会议 63 s、#29 1118），不重复注册 |
| `not_registered` | 1 | `4-机主识别-自造难样本/02_注册样本3_说话人B.wav`（9.93 s，超出安卓注册 3~8 s 上限），已由同内容的 7.9 s 裁剪版入库 |

**去重对账**：客户原音 47 行按 SHA-256 与库里 62 个鼎桥集的 775 个指纹比对，命中 4 份；其余 43 行去重后 35 份全部新注册。
时长相同但 SHA 不同的（注册样本与其它集的切片撞时长）一律按新样本处理。

**第四节「云端持有、端侧未见原件」仍需云端按 SHA 对账**：本轮只能对库里已发布的集，云端本地未发布的套件（1124/1127 问题原音 44 条等）无法从 COS 看到。

### 后续新增验收录音的登记与复核流程（定稿）

1. 新录音进 `~/amphion-evidence/<日期>-<主题>/`，同时在本目录的盘点 CSV 追加一行（批次、问题编号、来源、路径、时长、SHA-256）。
2. 按上一节四步用 `ab` 注册；一个批次一个数据集版本，版本号用 `v1-<注册日期>`，内容有改动一律新开版本，不覆盖。
3. 注册完在回填 CSV 补 `registered_ref` / `registered_sample_id` / `registration_status` 三列，并在对应 Flow 任务下贴引用。
4. 复核：`ab ls <桶>:amphion-eval/datasets/<分类>/` 确认目录存在，`ab cat .../files.json` 与本地逐字比对，
   再确认 `eval-sets/evalhub/<分类>.<ID>@<版本>/eval-set.yaml` 的 `files_json_sha256`、`manifest_sha256` 与数据集一致。
5. 参考文本人工核验后，另起版本把 `annotation.status` 升为 `partially_verified` / `verified` 并置 `scoring_ready: 1`，
   未核验前不要用这些集算 CER/DER。
