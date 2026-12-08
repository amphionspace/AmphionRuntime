# review-agent

平台无关的 PR 审查与外部审视 runner。标准库 + git，无第三方依赖。

- 第一层 `checks.py`：确定性检查（二进制/音视频/密钥文件、凭证字串、分支与提交格式、PR 说明有无验证章节、对端同名文件未改）。
- 第二层 `runner.py` + `prompts/review_system.md`：模型审查，三个只读工具（read_file / grep / list_dir），输出固定 JSON。
- 第三层 `platform_github.py` / `platform_gitlab.py`：一条带标记的汇总评论（每次更新而非新增），高置信阻断项发行内评论。只评论，不批准、不合并。GitHub 用 `--github-repo/--pr`，GitLab 用 `--gitlab-project/--mr`（需要 GITLAB_TOKEN）。
- `prompts/repo_facts.md`：打包的兜底口径（不含具体仓库内容）；真正的已裁定误报写在被审仓库的 `.review-agent/repo_facts.md`，随上下文给模型，避免同一误报反复出现。处置表里"不采纳"的条目若会再犯，就加进那里。
- `metrics.py`：从方案文档第七节的处置表统计每轮与累计误报率，设 required 前看它。
- `audit` 子命令：零上下文外部审视，给范围与问题，在干净 clone 上跑同一套工具。

## 给任何仓库用：规则分层 + 镜像分发

agent 本体与**通用**规则（密钥模式、提交规范、预算、模型后端、按后缀的默认分级）打包在 `tools/review-agent`；
**仓库特有**的规则放被审仓库自己的 `.review-agent/`：

| 文件 | 放什么 |
| --- | --- |
| `<repo>/.review-agent/config.json` | 覆盖 `config.json` 的任意顶层键（整键替换）：按路径分级 `tiers`、对端同名文件 `counterparts`、禁入白名单 `forbidden_allowlist`、要随审查给模型的规则文档 `context_docs` 等。`_` 开头的键只是说明，不进配置 |
| `<repo>/.review-agent/repo_facts.md` | 该仓库已裁定的误报与固有事实；没有就用打包的兜底（空口径） |

本仓库自己的那份就在根目录 `.review-agent/`，可当样例。

**规则从哪读（安全边界）**：规则绝不从被审分支读，否则 PR 能改自己的分级、白名单和误报清单。优先级：

1. 显式 `--rules-root`——指向**基线分支**的副本，两个薄层都这么给（`git archive` / `sparse-checkout`
   把 `.review-agent/` 与 `context_docs` 一起从目标分支取出来）；
2. CI 里（有环境变量 `CI`）没给 `--rules-root`：用 runner 自己旁边那份基线副本（薄层把 agent 取到
   `.review-base/` 时就是这种情形）；旁边也没有就**只用打包默认配置并打警告**，仍然不读被审分支；
3. 本地试跑（不在 CI）：读被审仓库本身，方便。

第 2 条是兜底：薄层忘了传 `--rules-root`（或某个仓库用的是旧版薄层）时，最坏情况是规则退化成打包默认，
而不是让被审分支自带规则生效。

**权威副本在公司 GitLab 的 `amphion/amphionreview`**（2026-12-07 定）：agent 本体、提示、打包默认配置
与 CI 模板都以那里为准，各项目统一从那里 include，不再复制、也不走 `amphion/AmphionRuntime` 的旧镜像。

```yaml
include:
  - project: amphion/amphionreview
    file: /ci/review.gitlab-ci.yml
```

过渡期（`amphionreview` 还没填充时）可以先把 `tools/review-agent/ci/review.gitlab-ci.yml` 复制到自己项目再
`include: local:`，行为完全一样——agent 本体在镜像里（`REVIEW_AGENT_IMAGE`），这份文件只是作业定义。

> 本仓库的 `tools/review-agent/` 与 `amphionreview` 的关系：搬过去之后以 `amphionreview` 为准，
> 本仓库只保留自己的 `.review-agent/` 规则与薄层。搬迁未完成前两边内容相同。

镜像在 TCR 的 `ci/` 下：`amphion-cn-test.tencentcloudcr.com/ci/amphionreview`。常规发布是在 `amphionreview`
打 git tag，由它的 `publish-image` 作业用 kaniko 构建推送（不需要特权）；`publish.sh` 是本地手动兜底，
需要能推 `ci/` 的凭据——推送凭据不允许推 `amphion/`。
**镜像 tag 就是审查规则的版本**：各项目固定一个 tag，升级规则＝推新 tag + 各项目改一行 `REVIEW_AGENT_IMAGE`，
被审分支永远改不了规则。项目变量：`AI_API_KEY` / `AI_API_BASE`（服务账号）、`DOCKER_AUTH_CONFIG`（拉镜像）、
`REVIEW_MODEL_FULL`/`REVIEW_MODEL_LIGHT`、`GITLAB_TOKEN`；评审作业要打国内 Runner 标签 `[cn, verify, domestic]`，
因为 TCR 只在国内网络可达。

## 模型后端：公司 AI 接口（默认）

`config.json` 的 `llm` 默认指向公司 AI 接口（Sub2API 网关，OpenAI 兼容，`https://ai2api.amphiondev.com/v1`）：

- **密钥与地址**：`AI_API_KEY` 与 `AI_API_BASE`，由服务账号「代码评审服务」下发到 CI 变量，不进仓库。
  `AI_API_BASE` 存在时覆盖 `config.json` 的 `base_url`（见 `llm.base_url_env`），所以网关地址不写死在仓库里；
  本地试跑只设 `AI_API_KEY` 即可。不要在作业里打印它们——masked 变量不进日志，但项目 Maintainer 能看到原值。
- **模型 id**：网关聚合多上游，id 随额度与上游变，所以不写死在仓库里。先 `runner.py models` 查，再用
  `REVIEW_MODEL_FULL` / `REVIEW_MODEL_LIGHT` 指定（临时试跑可用 `--model`）。两边都没有时直接报错，不会悄悄用错模型。
- **工具降级**：网关转给的上游不支持 function calling 时，首次带 `tools` 的请求会被 400 拒掉；此时自动关掉工具重试一次，
  只凭 diff 与提示里的上下文给结论（读文件、grep 这三个只读工具就用不上了，结论会偏保守）。
- **换回别的后端**：`config.json` 的 `llm.alternatives` 里有 DeepSeek 与火山方舟（豆包）两组现成配置，复制到 `llm` 即可；
  思考型模型记得在 `max_tokens_by_model` 里给够（`max_tokens` 含思考过程，8000 会被思考耗尽导致答案为空）。

汇总评论末尾会多一行机器可读结论，供 Flow 的合并前评审（`feedback_merge::Reviewer`）按提交号取：

```text
<!-- ai-review-verdict sha=<40 位> verdict=pass|block|unknown blocking=<条数> -->
```

`verdict` 只回答「这个提交能不能合」：阻断 0 条且输出没被截断才是 `pass`；截断时给 `unknown`（模型只看了一部分，
不能当通过依据）。

**选型**：网关上的型号我们没有先验知识，用探针按同一个小任务横向实测，再按表格选，不要靠型号名猜：

```
AI_API_KEY=... python3 tools/review-agent/runner.py probe \
  --models gpt-6.2-astra,gpt-6.2-sol,gpt-6.1-sol,codex-auto-review,gpt-5.4-mini
```

输出是一张表：可用 / 支不支持工具 / 输出是否合法 JSON / 耗时 / 入出 token / finish_reason。
`REVIEW_MODEL_FULL` 取里面"支持工具 + JSON 合法 + 耗时可接受"的最强那个，`REVIEW_MODEL_LIGHT` 取便宜的一档。

```
# 列出网关上可用的模型
AI_API_KEY=... python3 tools/review-agent/runner.py models
# 本地试跑（用已登录的 Claude Code CLI，不发评论）
python3 tools/review-agent/runner.py pr-review --base main --head HEAD --merge-base --backend claude-cli --dry-run --out /tmp/r/report.json
# 模型后端由 config.json 的 llm.backend 决定：openai（默认，DeepSeek：DEEPSEEK_API_KEY）/ anthropic（ANTHROPIC_API_KEY）/ claude-cli（本地）
# CI（GitHub Actions，见 .github/workflows/review.yml）
python3 tools/review-agent/runner.py pr-review --base origin/main --head <sha> --merge-base --github-repo owner/name --pr <n>
# 外部审视（本地干净 clone 上跑，或在 GitHub Actions 里手动触发 External Audit，结果自动开 issue）
python3 tools/review-agent/runner.py audit --scope "新人构建路径" --question-file docs/engineering/external-review/round1-newcomer-build.md --out /tmp/a/audit.json
# 误报统计
python3 tools/review-agent/metrics.py
```

分级、禁入文件、密钥模式、对端映射、模型、轮数与 token 预算都在 `config.json`（anthropic 后端按累计 token 限额，claude-cli 后端按美元限额）。CI 里 runner、提示与配置一律从基线分支 checkout，PR 分支只提供被审的代码与 diff。设置 `REVIEW_FAIL_ON_BLOCKING=1` 时阻断项让 job 失败，用于设为 required check 之后。GitLab 薄层见仓库根 `.gitlab-ci.yml`（merge_request_event 触发，审查代码用 `git archive` 从目标分支取），需要 CI/CD 变量 GITLAB_TOKEN 与模型密钥。
