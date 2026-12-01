# 语音识别场景划分方案 · 分场景 SourceType 与参数评估

- 依据：《语音识别场景划分方案.pdf》五个场景 + 音频采集源对照表

## 1. 结论

| 场景 | 鸿蒙 SourceType | 识别参数                                                                                                                 | 角色分离                                                                                                                |                                             |
| --- | --- |--------------------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------------------|---------------------------------------------|
| 一 访谈 2 人 | **MIC**（近讲 0.5~1.2 m、安静室内）；PDF 的 VOICE_RECOGNITION 实测略差，| `recognizerMode=long`，`vadEnd=800`（800 与 1500 对角色结果无差别，800 切句更细）                                        | `maxSpeakers=2`，`speakerIdentityMode='model'`）                                                                        |                                             |
| 二 小会议室 3~6 人 | 桌心近场（≤1.5 m）MIC；最远 2 m 或有空调等稳态噪声时 VOICE_RECOGNITION | `long`，`vadEnd=800`（800 与 1500 对角色结果无差别）                                                                     | `maxSpeakers=4`，`model`                                                                                                |   |
| 三 中大型会议室 7~15 人 | VOICE_RECOGNITION（远场 ≥2 m 系统降噪有收益，8 月外放实测反超 MIC 0.6 点） | `long`，`vadEnd=800`（5 分钟会议 + 空调噪声 15 dB：vadEnd 800/1500 × short/long 四组角色结果逐帧相同，识别参数不是变量） | `maxSpeakers=4`，`model`，                                                                                              |   |
| 四 户外 1~4 人 | **不要默认 LIVE**；优先 VOICE_RECOGNITION，次选 MIC | `vadEnd=800`；单人口述/指令 `short`，多人 `long`（两者结果相同）                                                         | 多人 `maxSpeakers=4`+`model`；|  |
| 五 语音指令（PTT） | **不要默认 VOICE_COMMUNICATION**；优先 VOICE_RECOGNITION 或 MIC | `short`，`vadEnd=800`（连说必须，1600 会把 1 s 间隔的指令并成一句）；指令词配用户热词                                    | 关；需要机主时开目标声纹                                                                                                |   |

共同项：`enablePoliceEnhancement=true`（默认）；`enablePartialResult=true`；角色分离开启时 `vadEnd` 用 800（Demo 已这样做）。