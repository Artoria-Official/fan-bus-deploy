#!/usr/bin/env bash
# 部署 fan-bus-rhythm-rush：拉源码 → 覆盖构建文件 → 起 nginx + 应用
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

COMPOSE="docker compose -f docker/docker-compose.yml"

# ---- 1. 校验配置 ----
if [ ! -f .env ]; then
  echo "缺少 .env，请先执行：cp .env.example .env 然后填写" >&2
  exit 1
fi

set -a
# shellcheck disable=SC1091
. ./.env
set +a

: "${APP_REPO:?.env 缺少 APP_REPO}"
: "${APP_REF:?.env 缺少 APP_REF}"
: "${SERVER_NAME:?.env 缺少 SERVER_NAME}"
: "${COMPOSE_PROJECT_NAME:?.env 缺少 COMPOSE_PROJECT_NAME}"
: "${CERTS_DIR:?.env 缺少 CERTS_DIR}"

case "$CERTS_DIR" in
  /*) ;;
  *) echo "CERTS_DIR 必须是绝对路径，当前为：$CERTS_DIR" >&2; exit 1 ;;
esac

for cert in "$CERTS_DIR/server.pem" "$CERTS_DIR/server.key"; do
  if [ ! -s "$cert" ]; then
    echo "缺少证书文件 ${cert}（阿里云下载 Nginx 格式后重命名放到 ${CERTS_DIR}/）" >&2
    exit 1
  fi
done

# ---- 2. 同步源码到 workspace/src ----
SRC="$ROOT/workspace/src"

if [ -d "$SRC/.git" ]; then
  echo "==> 更新源码 $APP_REF"
  git -C "$SRC" remote set-url origin "$APP_REPO"
  git -C "$SRC" fetch --prune --tags origin
else
  echo "==> 首次 clone $APP_REPO"
  rm -rf "$SRC"
  mkdir -p "$(dirname "$SRC")"
  git clone "$APP_REPO" "$SRC"
fi

# APP_REF 可以是分支、tag 或 commit：优先解析成远端分支
if TARGET=$(git -C "$SRC" rev-parse --verify --quiet "origin/$APP_REF^{commit}"); then
  :
elif TARGET=$(git -C "$SRC" rev-parse --verify --quiet "$APP_REF^{commit}"); then
  :
else
  echo "在仓库中找不到 APP_REF=$APP_REF" >&2
  exit 1
fi

git -C "$SRC" checkout --detach --force "$TARGET"
git -C "$SRC" clean -fd
echo "    已切到 $(git -C "$SRC" log -1 --format='%h %s')"

# ---- 3. 用部署仓库的构建文件覆盖源码自带的 ----
echo "==> 覆盖构建文件"
cp docker/Dockerfile "$SRC/Dockerfile"
cp docker/.dockerignore "$SRC/.dockerignore"

# ---- 4. 构建并启动 ----
echo "==> 构建并启动（项目名 ${COMPOSE_PROJECT_NAME}）"
$COMPOSE up -d --build

# ---- 5. 等健康检查 ----
echo "==> 等待应用健康检查"
CID=$($COMPOSE ps -q fan-bus)
for _ in $(seq 1 40); do
  STATUS=$(docker inspect -f '{{.State.Health.Status}}' "$CID" 2>/dev/null || echo starting)
  [ "$STATUS" = healthy ] && break
  if [ "$STATUS" = unhealthy ]; then
    echo "应用健康检查失败，最近日志：" >&2
    $COMPOSE logs --tail 50 fan-bus >&2
    exit 1
  fi
  sleep 3
done

if [ "${STATUS:-}" != healthy ]; then
  echo "等待超时（当前状态 ${STATUS:-unknown}），请查看：$COMPOSE logs -f fan-bus" >&2
  exit 1
fi

$COMPOSE ps
echo
echo "部署完成 → https://${SERVER_NAME%% *}/"
