# 评审 agent 的分发镜像：任何仓库的 CI 都拉同一个 tag，审查规则随镜像固定，被审分支改不了。
# 只有标准库，所以用 slim 基础镜像即可；不装 git 以外的任何东西。
#   构建推送见 publish.sh；用法见 ci/review.gitlab-ci.yml
FROM python:3.12-slim

# git 是硬要求，不只是 diff 要用：GitLab Runner 进容器后第一件事就是 git config，
# 没有 git 的镜像连作业都起不来
RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# agent 自身（runner、三层逻辑、提示、打包默认配置）放在镜像里，不从被审仓库取
COPY . /opt/review-agent/
WORKDIR /work

# 被审仓库挂在 /work；规则默认也从 /work 读，CI 里要用 --rules-root 指向基线副本
ENTRYPOINT ["python3", "/opt/review-agent/runner.py"]
CMD ["--help"]
