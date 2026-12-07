#!/usr/bin/env bash
# 把评审 agent 打成镜像推到公司 TCR。tag 就是审查规则的版本：各项目 CI 固定某个 tag，
# 升级规则 = 推新 tag + 各项目改一行，PR 分支改不了自己的审查规则。
#   用法：TAG=20261207 bash tools/review-agent/publish.sh
set -euo pipefail
REGISTRY="${REGISTRY:-amphion-cn-test.tencentcloudcr.com}"
IMAGE="${IMAGE:-tools/review-agent}"
TAG="${TAG:-$(date +%Y%m%d)}"
HERE="$(cd "$(dirname "$0")" && pwd)"

# 先跑单测：规则进镜像前必须是绿的
python3 -m unittest discover -s "$HERE" -p 'test_*.py' -t "$HERE"

docker build -t "$REGISTRY/$IMAGE:$TAG" -t "$REGISTRY/$IMAGE:latest" "$HERE"
docker push "$REGISTRY/$IMAGE:$TAG"
docker push "$REGISTRY/$IMAGE:latest"
echo "已推送 $REGISTRY/$IMAGE:$TAG"
