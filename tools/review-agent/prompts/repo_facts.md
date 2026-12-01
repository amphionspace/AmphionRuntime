# 仓库事实与已裁定事项（审查时视为已知，不要再作为问题提出）

这些是过去审查中反复被误报、经核实不成立的事项，或仓库固有的结构事实。遇到相关内容时按这里的口径判断。
它们只用于避免重复已裁定的误报，不免除对相关代码改动本身的审查：如果 diff 改动了这里描述的逻辑，仍要按改后的代码核对。

- 角色身份并入规则（`SpeakerIdentityAssigner`，voiceprint 模式）：与最近质心余弦 ≥0.50 并入；[0.40, 0.50) 为"并入带"，未满员时并入最近身份；低于 0.40 且未满员开新身份；已满员时不论分数都并入最近身份。两人相似度 0.44 被并成一人是现行规则的预期结果，不是数据矛盾。
- PR 范围用三点 diff：`merge-base(目标分支当前 tip, PR head)` 到 head，只含 PR 自己的提交，目标分支后来的提交不会混入。
- 鸿蒙 native 源码集中在 `asr/harmony/sdk/src/main/cpp`，安卓分散在 `asr/android/sdk*/src/main/cpp`（JNI 文件带 `_jni` 后缀）。安卓 sdk-dingqiao 的 cpp 对应鸿蒙 sdk 的 cpp 是预期映射，不是跨模块误配。
- 评估文档里"人数判对 x/n"与"准确率平均 y%"是两个指标：前者数判出人数正确的条数，后者是各条按时长加权归属准确率的算术平均，二者不必相等。
- 原始评测证据（录音、report.json、jsonl）存放在作者本机 `~/amphion-evidence/`，不进仓库，文档引用路径即可。"原始文件不在仓库"这一点只需在无法判断里写一次；但样本量、口径、是否混入变量、结论是否被表中数据支撑，仍要逐条核对。
- `speakerIdentityMode='model'` 不做声纹聚类：公开角色号直接来自 Sortformer 的到达顺序槽位，`SortformerSpeakerIdentity` 只做槽位到公开编号的映射与 UNKNOWN 处理；`'voiceprint'` 才用 CAM++ 嵌入经 `SpeakerIdentityAssigner` 分配身份；机主识别（目标声纹）用 ERes2Net。三处用不同模型是设计。
- `asr/harmony/sdk-police` 与 `asr/harmony/sdk-dingqiao` 目录存在，模块名（amphion_police / amphion_dingqiao）与目录名不同是 build-profile 的命名约定。
- review agent 的 workflow 在手动触发（workflow_dispatch）时从触发者选择的分支取审查代码，这是维护者操作，不属于"PR 可改审查规则"。
