# 仓库事实与已裁定事项（审查时视为已知，不要再作为问题提出）

这些是过去审查中反复被误报、经核实不成立的事项，或仓库固有的结构事实。遇到相关内容时按这里的口径判断。

- 角色身份并入规则：余弦 ≥0.50 并入；[0.40, 0.50) 为"并入带"，并入最近身份；低于 0.40 且未到上限才开新身份。两人相似度 0.44 被并成一人是现行规则的预期结果，不是数据矛盾。
- PR 范围用三点 diff：`merge-base(目标分支当前 tip, PR head)` 到 head，只含 PR 自己的提交，目标分支后来的提交不会混入。
- 鸿蒙 native 源码集中在 `asr/harmony/sdk/src/main/cpp`，安卓分散在 `asr/android/sdk*/src/main/cpp`（JNI 文件带 `_jni` 后缀）。安卓 sdk-dingqiao 的 cpp 对应鸿蒙 sdk 的 cpp 是预期映射，不是跨模块误配。
- 评估文档里"人数判对 x/n"与"准确率平均 y%"是两个指标：前者数判出人数正确的条数，后者是各条按时长加权归属准确率的算术平均，二者不必相等。
- 原始评测证据（录音、report.json、jsonl）存放在作者本机 `~/amphion-evidence/`，不进仓库。文档只需引用路径；把"证据不在仓库"列为无法判断时合并成一条，不要逐条重复。
- `speakerIdentityMode='model'` 的公开身份由 Sortformer 到达顺序槽位经 `SortformerSpeakerIdentity` 映射得到；`'voiceprint'` 用 CAM++ 嵌入按相似度分配身份；机主识别（目标声纹）用 ERes2Net。三处用不同模型是设计。
- `asr/harmony/sdk-police` 与 `asr/harmony/sdk-dingqiao` 目录存在，模块名（amphion_police / amphion_dingqiao）与目录名不同是 build-profile 的命名约定。
- review agent 的 workflow 在手动触发（workflow_dispatch）时从触发者选择的分支取审查代码，这是维护者操作，不属于"PR 可改审查规则"。
