# 语音识别场景划分方案 · 安卓分场景参数评估

- 依据：《语音识别场景划分方案.pdf》五个场景；与鸿蒙评估同语料、同参数网格、同评分器（BRA-AL00，安卓 SDK 0.3.12 调试包，PCM 直灌，44 组 = 角色分离 16 组 + 户外单人口述 4 组 + PTT 连说 24 组，每组 3 条语料；角色分离有 1 组安卓无有效结果，对照按 15 组计）

## 1. 结论

| 场景 | 安卓 AudioSource（沿用鸿蒙 11-28 实测，安卓未做采集源对照） | 识别参数 | 角色分离 | 识别参数与角色分离与鸿蒙差异 |
| --- | --- | --- | --- | --- |
| 一 访谈 2 人 | MIC（近讲、安静室内）；VOICE_RECOGNITION 留给远场 | `recognizerMode=long`，`vadEnd=800`（800 与 1500 角色结果相同） | `maxSpeakers=2`，`speakerIdentityMode='model'`（5 分钟 2 人会议 3 场 DER 16.9%，voiceprint 18.3~18.7%） | 无 |
| 二 小会议室 3~6 人 | 近场 MIC；≥2 m 或稳态噪声 VOICE_RECOGNITION | `long`，`vadEnd=800` | `maxSpeakers=4`，`model`（3 场 DER 27.9%、人数全对；voiceprint 46.0%、人数 1/3（3 人的两场都判成 4 人）） | 无 |
| 三 中大型会议室 7~15 人 | VOICE_RECOGNITION | `long`，`vadEnd=800`（800/1500 × short/long 四组逐帧相同） | `maxSpeakers=4`，`model`，超出归"其他"（4~6 人场 DER 25.1%，只能输出 4 角色） | 无 |
| 四 户外 1~4 人 | 优先 VOICE_RECOGNITION，次选 MIC，不要默认 VOICE_COMMUNICATION | `vadEnd=800`（单人连续口述车流 5 dB：800 命中 52% 对 1200 48%，CER 12.5% 对 17.9%）；单人口述/指令 `short`，多人 `long`（结果相同） | 多人 `maxSpeakers=4`+`model`（2 人会议风噪/车流/人声 5 dB DER 35.2%，三种噪声人数全对）；单人关 | 无 |
| 五 语音指令（PTT） | MIC 或 VOICE_RECOGNITION，不要默认 VOICE_COMMUNICATION（Demo 当前默认值需改） | `short`，`vadEnd=800`（连说 1 s 间隔 1600 会并成一句）；指令词配用户热词 | 关；需要机主时开目标声纹 | 无 |

共同项：`enablePoliceEnhancement=true`（默认）；`enablePartialResult=true`；角色分离开启时 `vadEnd` 用 800。

安卓与鸿蒙同一套语料和参数网格下，角色分离 DER 在 15 组参数上差值 ≤1 点、人数判定一致；转写类整句命中与 CER 在绝大多数组逐项相同，个别组差一句（流式切句边界），不构成平台差异。安卓采集源一列沿用鸿蒙结论，安卓侧未做同话术真机采集源对照。
