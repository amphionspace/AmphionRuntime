# review-agent

平台无关的 PR 审查与外部审视 runner。标准库 + git，无第三方依赖。

- 第一层 `checks.py`：确定性检查（二进制/音视频/密钥文件、凭证字串、分支与提交格式、PR 说明有无验证章节、对端同名文件未改）。
- 第二层 `runner.py` + `prompts/review_system.md`：模型审查，三个只读工具（read_file / grep / list_dir），输出固定 JSON。
- 第三层 `platform_github.py`：一条带标记的汇总评论（每次更新而非新增），高置信阻断项发行内评论。只评论，不批准、不合并。
- `audit` 子命令：零上下文外部审视，给范围与问题，在干净 clone 上跑同一套工具。

```
# 本地试跑（用已登录的 Claude Code CLI，不发评论）
python3 tools/review-agent/runner.py pr-review --base main --head HEAD --merge-base --backend claude-cli --dry-run --out /tmp/r/report.json
# CI（GitHub Actions，见 .github/workflows/review.yml）
python3 tools/review-agent/runner.py pr-review --base origin/main --head <sha> --merge-base --github-repo owner/name --pr <n>
# 外部审视
python3 tools/review-agent/runner.py audit --scope "新人构建路径" --question-file docs/engineering/external-review/round1.md --out /tmp/a/audit.json
```

分级、禁入文件、密钥模式、对端映射、模型与预算都在 `config.json`。GitLab 适配器与 `.gitlab-ci.yml` 后续补，runner 不变。
