# 安卓角色分离同步与 vadEnd 对照（2026-09-16）

> 存储迁移说明：本文记录的 `obs://cuhk-anfeiweng-benchmark/...` 是当时的地址，按历史原样保留。该 OBS 账号已欠费、下载返回 403，对象已迁到腾讯云 COS（对象键不变、内容逐字节相同），见 [对象存储迁移](../../../docs/engineering/STORAGE_MIGRATION_OBS_TO_COS.md)。

## 结论

会议 Demo 保留 `vadEnd=800ms`。两端公共 SDK 的下限均为 500ms，传入 400ms 实际按 500ms 执行。本次不改 SDK 参数范围、角色容量或声学模型。

安卓 Demo 同步了角色的“中间结果 / 最终结果”、会议 800ms 停顿和固定 WAV 文件输入。两端页面均保留 SDK 角色编号（界面从 1 开始），不按当前可见人数重新编号。文字 `isFinal/isLast` 不代表角色已定稿；角色窗口回调才使标签最终化。

## 真机发现的两个独立同步缺口

1. **时间轴倒退**：安卓 native stream 重建后，token 时间从接近 0 重新开始，角色模型却使用整个 session 的 PCM 时间轴。基线第二句开始 680ms，早于第一句结束 1079ms。修复在真正重建/重置流时记录真实 PCM 原点，并在结果进入异步后处理前换算时间；native checkpoint 保留原点，内部预热及尾静音不计入真实 PCM。
2. **尾句被空结果覆盖**：真实 ASR 尾句已被角色结束流程接收，但还在等待角色窗口时，`onSessionStopped` 的延迟兜底再次送入空尾句，覆盖存储的末句。基线公开转写 327 字，角色窗口 343 字；差额是实际末句，不能称为窗口重复。修复让兜底检查终止结果是否已被接收。没有真实尾句时仍保留原兜底。

两项均来自修改 Demo 展示之前就存在的 SDK 路径。新增测试分别检查时间快照、文字/置信度保持、真实尾句与空尾句、唯一 last 后唯一 complete。后者已保存稳定红灯：期望“最后一句”，实际为空；修复后两条路径均通过。

**调用方迁移**：Android `AsrResult.timestamps` 及鼎桥结果的 `beginTime/endTime` 现在使用 session 输入音频时间轴，跨句不归零。若业务侧曾自行叠加前句时长补偿，升级后应移除该补偿，避免重复偏移。单位不变：前者秒，后者毫秒。

Review 另发现安卓页面按可见角色重新编号，与鸿蒙保留 SDK 编号的行为不一致。真机回归先证明 `speakerIndex=3` 被显示为“说话人 1”，再修正为“说话人 4”；相邻用例保护中间/最终标签、未知角色和最终结果拒绝迟到更新。该修改只影响展示，复用原 SDK 精度和阈值对照证据。

## 实验方法

- 两台 USB 真机：TECNO KI8（Android）、PSN-AL00（Harmony）。全部为文件输入，不使用扬声器或麦克风回录。
- 同一 AISHELL-4 `L_R003S01C02` 690–870 秒片段，16kHz 单声道 PCM16，180 秒内有 4 位标注说话人。
- WAV SHA-256：`ca8dabf80f0471bb5967557f8f05669e30ca893880f34eb4df83bc77165cfbd2`。
- 音频、RTTM 和原始文字来自 OBS `cuhk-anfeiweng-benchmark/asr-zh-en-eval-20260804/aishell4-test.tar`。声学身份指标与文字指标分别计算。
- 每个平台固定输入、20ms 喂入时钟、关闭警务增强；只改变 `vadEnd`。安卓修复前的失败现场单独保留，不作为修复后验收证据。
- 文字误差参考值使用原始标注按开始时间串接后的字编辑距离。含重叠发言排序和片段边界截断误差，仅用于本次相对比较，不代表正式 ASR 字错率。

## 安卓根因修复对照

最终 800ms 回放通过：token 时间单调前进，公开转写和角色窗口均为 343 字；修复前后的 28 条非末尾 final 文字逐条完全相同，唯一文字变化是恢复真实末句。无 error，显式 finish 前 last 为 0，结束后恰好一次 last 和一次 complete。声学身份指标保持不变。

## 鸿蒙结果

| 入参 / 生效值 | VAD 实测停顿 | 转写 final 数 | 文字误差参考 | 声学身份误认 | 声学未知 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 800 / 800ms | 826ms | 30 | 48.34% | 19.23s | 60.41s |
| 600 / 600ms | 602ms | 35 | 50.17% | 19.23s | 60.41s |
| 400 / 500ms | 506ms | 34 | 51.16% | 19.23s | 60.41s |

VAD 停顿来自 native 的已处理 sample 与 speech-end sample 差值，不能等同于界面显示延迟。声学分离指标未变：下调停顿主要改变文字断句和文字对应的角色，并没有解决重叠发言的声学身份错误。三个设置的 SDK 生命周期、角色窗口和资源门禁均通过。

## 安卓阈值对照

三个设置均通过时间轴单调、窗口文字守恒、无错误及唯一 last/complete 断言。

| 入参 / 生效值 | final 数 | 转写字数 | 文字误差参考 | 文字被标为未知角色的覆盖时长 |
| --- | ---: | ---: | ---: | ---: |
| 800 / 800ms | 29 | 343 | 62.91% | 33.36s |
| 600 / 600ms | 29 | 379 | 57.95% | 47.48s |
| 400 / 500ms | 31 | 355 | 58.28% | 34.16s |

安卓下调停顿可改善该片段的转写，但 600ms 增加了文字被标为未知角色的覆盖范围。三个设置的声学身份误认均为 19.22s、未知均为 60.41s。文字归属与原始声学 turn 指标口径不同，不应混用。结果不能直接迁移到鸿蒙，也不足以支持全场景降低默认值。

## 验证记录

- Android SDK 单测：Debug 60，Release 59；时间快照白盒测试位于 `testDebug`，不依赖 Release 混淆后的私有名称。
- Android 鼎桥适配层单测：Debug / Release 各 110。
- Android Demo 单测：17。
- 安卓真机：三组 SDK 对照均通过；正常 MainActivity 的整段文件输入和角色标签状态测试均通过。UI-only 调用跳过了需显式参数的 SDK benchmark，该 benchmark 已分别执行三次。屏幕当时休眠，黑屏截图不作为可视证据；标签结论来自真实 View 文本断言。
- Harmony 场景与真机驱动 69 项单测、ZH_EN HAP 编译安装通过。
- 原始证据目录：`$HOME/.cache/amphion-runtime/diagnostics/android-demo-vadend-20260916-r78tplev`，包含输入映射、构建身份与哈希、每轮回调、hilog、内存采样、修复前失败记录和单测报告。原始 PCM 不提交 Git。

### PR #211 合入复核

运行代码冻结在 `0492de542a82eaced93d9fbcb4c4d2c036dd511b`，之后只补本文和脱敏证据。SDK、模型、授权和签名配置保持原值；仅构建中英 diagnostics HAP。

- 当前提交的 Android AAR、全部 Android 示例及设备测试编译、Harmony 生命周期契约、静态契约和仓库检查均通过。
- 当前 HAP 的 18 个约定生命周期模式、65 轮全部通过，含超过 60 秒的实时输入、纯静音、声纹回退、取消、时长上限、回调内重入、启动时同步写入、卸载重载和旧 session 操作。
- 最终 Android APK 重新验证两项真实页面用例：稀疏 SDK 编号及最终标签冻结、180 秒多人文件输入从中间结果到最终结果。需显式停顿参数的 benchmark 在本次 UI 调用中跳过；原有六组双端 SDK 对照继续作为独立证据复用。
- Review 后的运行改动仅是 Android 页面取消重新编号；`AsrResult` 只补充字段注释。因此 SDK 单测和精度对照可复用，页面测试已针对最终 APK 重跑。
- 全量 review threads 已核对，没有未处理评论。Copilot 因额度耗尽未产生实质审查，不计作自动 review 通过。

最终 APK SHA-256：`70c442e4fc60247fcd78aaaf6b73715e257171260046fda55ce39cc328b03317`；HAP SHA-256：`6091b196b24c8f95ac6713cf1962b81b0c9390348b3398c864610b75c00a75c8`。两台设备已恢复普通 Demo 待机入口。

[脱敏验收结果](evidence/android-diarization-parity-20260916/assessment.json)和[原始证据哈希清单](evidence/android-diarization-parity-20260916/artifact-manifest.json)绑定上述提交及产物。补充真机、编号红灯/绿灯和 review 记录位于私有目录 `android-parity-merge-20260916-epkru88l`。短时资源指标中的 INCONCLUSIVE 不等于长会议无泄漏，本次不生成客户交付包或更新发布账本。

## 安卓文件输入入口

将 16kHz、单声道、PCM16、时长对齐 20ms 的 WAV 放到应用工作目录，显式启用文件测试，再点击开始。此入口走正常识别和角色窗口回调，不使用旧的转写对比回放入口。

```bash
adb push meeting.wav /sdcard/Android/data/com.amphion.dingqiao.demo/files/dingqiao_work/demo-test-input.wav
adb shell am force-stop com.amphion.dingqiao.demo
adb shell am start -n com.amphion.dingqiao.demo/.MainActivity --ez demoFileInput true
```

普通启动不带该参数时使用原麦克风入口。

## 范围与剩余问题

- 四人会议的声学身份误认仍然存在，不能宣称多人精度问题已解决。
- 安卓与鸿蒙转写内容还存在差异，状态 OPEN。修复前后 28 条非末尾结果逐条相同，证明本次时间轴与尾句修复未引入该差异；本次仅对每个平台内部作阈值对照，不把两平台文字差异直接归因于角色分离。
- 安卓内存只采样了后半程，不用于声明长时无泄漏；鸿蒙三个设置均保留了完整驱动内存报告。
- 本分支是同步与问题验证，不是完整客户发布；未执行全量发布矩阵或新的交付组包。
