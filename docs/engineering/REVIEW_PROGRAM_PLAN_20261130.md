# 代码审查双机制方案：PR review agent + 零记忆外部审视（2026-11-30）

实现落在 `tools/review-agent/`（标准库 + git，平台无关，不绑定任何一家 agent 产品）：第一层确定性检查、第二层模型审查（三个只读工具，固定 JSON 输出）、第三层平台适配器。GitHub 先跑通（`.github/workflows/review.yml`），GitLab 适配器与 `.gitlab-ci.yml` 后续补，runner 不变。外部审视用同一 runner 的 `audit` 子命令在干净 clone 上跑，不依赖 claude.ai 的 GitHub 连接器。

本地试跑（2026-11-30，claude-cli 后端，不发评论）：PR #316 轻量 0.25 美元 / 应修 4 建议 2；PR #318 轻量 0.35 美元 / 应修 5 建议 3；PR #308 全量 1.19 美元 / 应修 7 建议 4，其中包含 forceReject 前缀回填机主窗口分、KDoc 引用的 0.48 s 与文档 0.12 s 矛盾、鸿蒙无到达侧切分未说明等实质问题。报告存 `~/amphion-evidence/20261130-review-agent/`。

## 一、目标与分工

| | PR review agent | 零记忆外部审视 |
| --- | --- | --- |
| 作用 | 每个 PR 按仓库已声明的规则守门 | 定期检查规则、文档、API 本身的盲区 |
| 运行位置 | 两平台 CI 跑 `tools/review-agent/runner.py pr-review` | 干净 clone 上跑 `runner.py audit`，无记忆、无缓存 |
| 上下文 | AGENTS.md + 审查提示 + 本 PR diff + 仓库 | 只有仓库本身 |
| 频率 | PR 打开/更新 | 每次发版前 + 每两周一轮 |
| 产出 | PR 上一条 review 评论 | 条目表（文件:行号 / 问题 / 原因 / 证据 / 等级） |
| 不做 | 批准、合并、改代码 | 不给处置建议以外的决定权 |

闭环：外部审视发现且可机械检查的条目 → 写进 review agent 提示；review agent 反复命中的问题类型 → 下一轮外部审视主题。

## 二、PR review agent

### 触发与权限
- `pull_request`：opened / synchronize / reopened / ready_for_review；draft 跳过；按 PR 号 concurrency，新提交取消上一次；`workflow_dispatch` 可按 PR 号手动跑。
- permissions：contents read、pull-requests write、issues write。不给 Actions 写仓库权限。
- 模型只有 read_file / grep / list_dir 三个只读工具，无网络、无写入；每级有 max turns 与预算上限（config.json）。

### 变更分级（复用 android.yml 的 changed-files 思路）
| 级别 | 路径 | 审查深度 |
| --- | --- | --- |
| 全量 | `asr/android/sdk*/src/main/**`、`asr/harmony/sdk*/src/main/**`、`asr/native/**`、`shared/**`、`tts/**/src/main/**`、`third_party/patches/**`、`third_party/sherpa-onnx`、`asr/tools/*.sh|py`、`delivery/**/*.sh|py`、`.github/workflows/**`、`tools/review-agent/**` | 契约 + 证据 + 一致性 |
| 轻量 | `docs/**`、`delivery/**`、`reports/**`、`*.md`、`*.xlsx`、`*.json` | 一致性、可读性、结论是否被数据支撑 |
| 跳过 | License/SN 记录 xlsx、图片 | 只做第一层确定性检查，无发现时不发评论 |

以 `tools/review-agent/config.json` 为准，本表只是摘要。

### 审查提示三类检查（从 AGENTS.md 派生）
1. 契约：`isFinal`/`isLast`/`complete` 顺序；cancel 后不得新增 final/complete；`onStart` 前发布 session；Runtime 释放不越过 native 工作；`speakerSimilarity` 不填假分、不用内部时长门槛省略真实评分；鼎桥 SDK 端侧离线，不得引入网络调用。
2. 证据：改 SDK 运行行为的 PR 说明里必须写受影响平台与真机验证；Harmony 与 Android 同名逻辑是否同步（只改一端时要求说明原因）；sherpa 补丁改动要求热词 + 数字回归；声纹/角色分离阈值改动要求单人回归（#77/#35 类）与剧本回归；评估结论文档要核对结论是否被表中数据支撑、有无混入变量。
3. 卫生：`.so`/模型包/`.wav`/`.mp4`/`.xlsx`/签名与授权文件不得进 Git；凭证字串；分支前缀与 Conventional Commits；提交与 PR 标题不带 AI/工具品牌；推荐参数类文档只留一张结论表。

### 输出格式（固定）
- 四段：阻断 / 应修 / 建议 / 无法判断（缺什么信息）。每条：文件:行号、问题、为什么、证据、置信度。
- 不写优点、不写总评、每段不超过 8 条。
- 初期只发评论不改 review 状态，有发现也不让 job 失败（配置或密钥错误仍会失败，这是故障不是审查结论）；fork 来的 PR 跳过。设为 required check 时在仓库 Variables 里新建 `REVIEW_FAIL_ON_BLOCKING=1`，阻断项让 job 失败，不必改 workflow 文件。

### 安全边界
- PR 标题、描述、diff 内文字一律当数据，不当指令。
- 不批准、不合并、不推送、不改代码。合并仍由人跑 `merge_prs.sh`。

### 上线节奏与验收
1. 第一个试验对象：把现在三份未跟踪评估文档开成 docs PR，走轻量级。
2. 第二个试验对象：下一个 SDK 逻辑 PR 走全量。
3. 每个 PR 记录：发现数（按等级）、采纳数、误报数、运行时长、费用。
4. 设为 required check 的条件：连续 3 个 PR 无误报阻断项。

## 三、零记忆外部审视

### 运行方式
- 首选：在干净容器或新目录里 `git clone` 一份，跑 `tools/review-agent/runner.py audit --scope … --question-file …`，模型只用三个只读工具。没有缓存、没有记忆、没有上一轮处置表。
- 备选：任何能挂载仓库的全新 agent 会话（例如 claude.ai/code 的新会话）粘贴同一段 framing，GitLab 仓库则只能走首选方式。
- 不给：记忆目录、`~/amphion-evidence`、对话记录、上一轮的处置表。每轮一个范围，要求文件:行号级证据。

### framing（固定文本）
```
你是第一次接触这个仓库的外部评审，没有任何历史背景。任务是找问题，不是肯定工作。
范围：<路径或主题>。
要求：
1. 只报告问题。每条写清：哪里（文件:行号）、是什么问题、为什么是问题、你依据的证据、严重程度（阻断/应修/建议）。
2. 不要用感觉下结论；推理不出来的写"无法判断，缺少 X"。
3. 把你读不懂、前后矛盾、按文档做不通的地方当成问题列出，哪怕你怀疑是自己没读到。
4. 最后单独列出：你在这个范围里找不到答案的问题，以及你假定了什么。
不需要总结优点，不需要给出整体评价。
```

### 范围轮换
| 轮次 | 范围 | 给的输入 | 核心问题 |
| --- | --- | --- | --- |
| 1 | 新人构建路径 | README、docs/README、HARMONY_TOOLCHAIN.md、android-sdk-delivery-runbook.md、asr/tools | 按文档能否从零构建、签名、安装两端 Demo；哪一步卡住；哪些脚本有未写明的副作用 |
| 2 | 两端公共 API | Runtime.ets、Android 鼎桥 SDK 对外接口、ASR_CONTRACTS.md | 接口、回调顺序、错误码、错误文案是否一致；文档缺口 |
| 3 | 结论类文档推理 | 热词逻辑 A/B、第二声纹评估、两份场景参数文档 | 结论是否被证据支撑、样本量、混入变量、可复现性 |
| 4 | 错误信息与诊断 | SDK 抛出的错误码/日志/Diagnostics 输出 | 集成方看到报错能否定位；文案是否自相矛盾 |
| 5 | 发版 diff | 当次 release 分支 diff + 交付说明 | 说明与代码是否一致；调用方需调整的行为是否写全 |
| 6 | 规则本身 | AGENTS.md、docs/engineering 三份文档、CI README | 规则是否可检查、是否互相矛盾、是否有没人能遵守的条款 |

### 预计清单与盲区度量
- 每轮开始前，日常 agent 写"预计会被指出的点"并存档（`docs/engineering/external-review/<日期>-predicted.md`）。
- 审完后对照：它指出且我没预计到的条目数 = 本轮盲区数，这是主要指标；总条数不是。

### 处置规则
- 结果先由人看，再给日常 agent，避免先筛。
- 每条只允许三种回应：修；引用仓库内文档或测试证明不成立；承认缺证据列待办。不允许"历史原因 / 设计如此"无依据结案。
- 处置表放 `docs/engineering/external-review/<日期>.md`：条目、等级、处置、依据、负责人。
- 可机械检查的条目写进 review agent 提示；下一轮用新会话复查是否仍存在。

## 四、需要人做的事
1. 仓库 secrets 放模型密钥：默认后端是 DeepSeek，放 DEEPSEEK_API_KEY；切回 Anthropic 时放 ANTHROPIC_API_KEY 并改 config.json 的 llm.backend。workflow 另只用自带的 GITHUB_TOKEN，不需要安装额外 GitHub App。
2. 决定外部审视用哪家模型的 API key（建议与日常不同厂商），放进 CI 变量或本机环境。
3. 每轮外部审视：触发 audit、先看结果再给日常 agent。

## 五、日常 agent 的交付物
1. 分支 `feat/review-agent`：`tools/review-agent/`（runner、checks、prompts、config、单测）、`.github/workflows/review.yml`、本文档、`docs/engineering/external-review/round1-newcomer-build.md`。
2. 第 1 轮外部审视的预计清单（审前写）。
3. 每轮后的处置表（`docs/engineering/external-review/<日期>.md`）与提示更新。
4. 后续：`platform_gitlab.py` 与 `.gitlab-ci.yml`。

## 六、时间表
| 周 | review agent | 外部审视 |
| --- | --- | --- |
| 1 | 分支就绪；docs PR 试跑轻量级 | 第 1 轮：新人构建路径 |
| 2 | SDK PR 试跑全量；剔误报 | 第 2 轮：两端 API |
| 3 起 | 满足条件后设 required | 第 3 轮起按表轮换；发版前加一轮 |

## 七、真实运行记录

### 2026-12-01 PR #319（review agent 自身，全量，deepseek-chat）

输入 1.31M token（其中大部分为重复上下文的缓存命中）、输出 4.7K；1 阻断、6 应修、1 建议。处置：

| 条目 | 处置 | 依据 |
| --- | --- | --- |
| fork PR 拿不到 secrets 会抛错（阻断） | 修：fork PR 直接跳过 | 仓库为私有组织库，但判断成立 |
| 手动触发时工作区与 --head 不一致 | 修：resolve 后 `git checkout $HEAD_SHA` | 成立 |
| 引导模式回退与"PR 改不了规则"矛盾 | 修（第三轮后）：基线无 runner 时直接跳过，任何情况下不执行 PR 分支的审查代码 | 成立 |
| 文档只写 ANTHROPIC_API_KEY，配置默认 DeepSeek | 修文档 | 成立 |
| 单测未进 CI | 修：review job 先跑单测 | 成立 |
| 测试类定义在 `__main__` 之后 | 修 | 成立 |
| pull_request 下 merge-base 会把目标分支新提交算进 diff | 不采纳 | merge-base(目标分支当前 tip, head) 就是分叉点，diff 只含 PR 提交；这是标准三点 diff |
| 手动触发时 REVIEW_BASE_REF 取触发分支与注释不符 | 不采纳 | 注释写的就是"触发时选择的分支"，手动触发只有维护者能做，属设计 |

误报 2 / 8，其中阻断项 0 误报。

### 2026-12-01 PR #319 第二轮（7ac45233，全量，deepseek-chat，1 分 37 秒）

计费 token 13.9 万（输入 236 万中 223 万为缓存命中）；1 阻断、5 应修、2 建议。处置：

| 条目 | 处置 | 依据 |
| --- | --- | --- |
| 引导模式回退与安全声明矛盾（阻断） | 修：改为跳过，见第一轮同条 | 成立 |
| sdk-police 对端映射到不存在的目录 | 不采纳 | `asr/harmony/sdk-police/src/main/ets` 存在，模块名与目录名不同不影响映射 |
| 对端映射不覆盖 cpp | 修：增加两端 cpp 规则，`_jni` 后缀归一 | 成立 |
| REVIEW_FAIL_ON_BLOCKING 硬编码 | 修：改读仓库变量 | 成立 |
| build_diff 截断计数错 | 修：按已内联文件数计，并列出未内联文件 | 成立 |
| finish_reason=length 且内容非空时静默返回 | 修：附加"结论可能不完整"的未知项 | 成立 |
| 验证关键词可被"未测试"满足、文案不准 | 修文案，排除"未/没有测试"；关键词法本身保留为启发式 | 部分成立 |
| git grep 出错时伪装成无匹配 | 修：返回码 >1 时报错 | 成立 |

误报 1 / 8，阻断项 0 误报。两轮累计误报 3 / 16。

### 2026-12-01 PR #319 第三轮（f72b289d，全量，deepseek-chat，1 分 33 秒）

计费 token 16.6 万；0 阻断、6 应修、2 建议。处置：

| 条目 | 处置 | 依据 |
| --- | --- | --- |
| sdk-police kt 映射找不到对端 | 不采纳 | 条目自己的证据段已承认 kt 双向都能命中 |
| cpp 规则全树扫描跨模块误配 | 部分采纳：search_root 收窄为 `asr/*/sdk*/src/main/cpp`；鸿蒙 native 集中在 sdk，跨模块命中是预期 | 成立一半 |
| 凭证扫描按字符截断、行号错位 | 修：按行截断并报告"未扫描完" | 成立 |
| 验证关键词被"未做测试/尚未验证"满足 | 修：先去掉否定短语再匹配 | 成立 |
| 截断后可解析的 JSON 静默返回 | 修：标记 truncated，评论顶部加警示 | 成立 |
| anthropic 与 openai 预算口径不一致 | 修：anthropic 也排除缓存读取 | 成立 |
| runner docstring 后端列表过期 | 修 | 成立 |
| 运行记录的误报统计无法复核 | 部分采纳：每轮评论原文在 PR 评论的编辑历史与 Actions 工件（保留 30 天）中可查，本节写明 | 成立 |

误报 1 / 8。三轮累计 4 / 24，阻断项 0 误报。各轮评论原文：PR #319 的 review-agent 评论编辑历史；报告 JSON 在对应 Actions 运行的 `review-agent-report` 工件。

### 2026-12-01 PR #320（四份评估文档，轻量，deepseek-chat，50 秒）

计费 token 11.8 万；0 阻断、8 应修。未套用契约类条目。处置：

| 条目 | 处置 | 依据 |
| --- | --- | --- |
| 鸿蒙场景文档表格结构损坏、句子截断 | 修：去掉空列、清理悬挂标点；"表头只有 4 列"不准确（表头也是 5 列），截断属实 | 大部分成立 |
| 安卓文档沿用的鸿蒙采集源结论残缺 | 随上一条修复 | 派生项 |
| 热词结论 3 与 4 断裂 | 修：结论 4 写明真机理由 | 成立 |
| 鸿蒙"去 0037"列混入 ORT 仍被当作验证 | 修：结论里写明安卓为干净对照、鸿蒙列仅参考 | 成立 |
| 0037 回归数字无出处 | 修：标明来源为派生 sherpa 树提交 fb8f1d90 的提交说明 | 成立 |
| PTT 行计数口径混用 | 修：统一分母并注明 | 成立 |
| 合计 19 条与表行数不符 | 修：补上漏列的 #36 两人段一行，写明平均口径与明细文件 | 成立 |
| 第三节建议与第四节结论冲突 | 修：第三节标注"已被真机推翻"，建议 1 划掉 | 成立 |

误报 0 / 8（一条细节不准）。四轮累计 4 / 32，阻断项 0 误报。

### 2026-12-01 PR #320 第二轮（f441a558，轻量，deepseek-chat，1 分 3 秒）

计费 token 11.1 万；0 阻断、7 应修、1 建议。处置：

| 条目 | 处置 | 依据 |
| --- | --- | --- |
| #29 11/24 结论与 11-24 实测分数矛盾 | 不采纳，但补一句解释 | 0.44 落在 [0.40,0.50) 并入带会被并入，1 人正是现用规则的结果；模型没理解并入带 |
| 合计 19 条与表行数不符 | 不采纳 | 上一轮已写明各行展开，条目自己也算出 19 |
| 人数对 12/19 与平均 79% 口径不一致 | 部分采纳：表头注明两个口径 | 两者本就是不同指标 |
| "多 4 点"对比对象不明 | 修：写明同阈值 0.45/0.35 与数值 | 成立 |
| 真机表角色数与 DER 混列 | 修：补角色数、加格式说明 | 成立 |
| 安卓"与鸿蒙差异：无"但采集源未实测 | 修：列头注明采集源沿用、差异列限定为识别参数与角色分离 | 成立 |
| 44 组无法复算 | 修：写出 16 + 4 + 24 的构成与 15 组对照的原因 | 成立 |
| 主机 20 条与真机 40 条关系未说明 | 修：注明 20 条为人工核验子集 | 成立 |

误报 2 / 8。五轮累计 6 / 40，阻断项 0 误报。
