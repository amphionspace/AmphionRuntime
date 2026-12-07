# review-agent

平台无关的 PR 审查与外部审视 runner。标准库 + git，无第三方依赖。

- 第一层 `checks.py`：确定性检查（二进制/音视频/密钥文件、凭证字串、分支与提交格式、PR 说明有无验证章节、对端同名文件未改）。
- 第二层 `runner.py` + `prompts/review_system.md`：模型审查，三个只读工具（read_file / grep / list_dir），输出固定 JSON。
- 第三层 `platform_github.py` / `platform_gitlab.py`：一条带标记的汇总评论（每次更新而非新增），高置信阻断项发行内评论。只评论，不批准、不合并。GitHub 用 `--github-repo/--pr`，GitLab 用 `--gitlab-project/--mr`（需要 GITLAB_TOKEN）。
- `prompts/repo_facts.md`：已裁定的误报与仓库固有事实，随上下文给模型，避免同一误报反复出现。处置表里"不采纳"的条目若会再犯，就加进这里。
- `metrics.py`：从方案文档第七节的处置表统计每轮与累计误报率，设 required 前看它。
- `audit` 子命令：零上下文外部审视，给范围与问题，在干净 clone 上跑同一套工具。

## 模型后端：公司 AI 接口（默认）

`config.json` 的 `llm` 默认指向公司 AI 接口（Sub2API 网关，OpenAI 兼容，`https://ai2api.amphiondev.com/v1`）：

- **密钥**：环境变量 `AMPHION_AI_API_KEY`。从 Flow 取 —— 飞书私聊小助手说「我的 AI 接口 Key」，或控制台「资源」页复制；
  落到 CI 变量（GitHub secret / GitLab 项目变量），不进仓库。
- **模型 id**：网关聚合多上游，id 随额度与上游变，所以不写死在仓库里。先 `runner.py models` 查，再用
  `REVIEW_MODEL_FULL` / `REVIEW_MODEL_LIGHT` 指定（临时试跑可用 `--model`）。两边都没有时直接报错，不会悄悄用错模型。
- **工具降级**：网关转给的上游不支持 function calling 时，首次带 `tools` 的请求会被 400 拒掉；此时自动关掉工具重试一次，
  只凭 diff 与提示里的上下文给结论（读文件、grep 这三个只读工具就用不上了，结论会偏保守）。
- **换回别的后端**：`config.json` 的 `llm.alternatives` 里有 DeepSeek 与火山方舟（豆包）两组现成配置，复制到 `llm` 即可；
  思考型模型记得在 `max_tokens_by_model` 里给够（`max_tokens` 含思考过程，8000 会被思考耗尽导致答案为空）。

汇总评论末尾会多一行机器可读结论，供 Flow 的合并前评审（`feedback_merge::Reviewer`）按提交号取：

```text
<!-- amphion-review-verdict sha=<40 位> verdict=pass|block|unknown blocking=<条数> -->
```

`verdict` 只回答「这个提交能不能合」：阻断 0 条且输出没被截断才是 `pass`；截断时给 `unknown`（模型只看了一部分，
不能当通过依据）。

```
# 列出网关上可用的模型
AMPHION_AI_API_KEY=... python3 tools/review-agent/runner.py models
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
