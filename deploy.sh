#!/usr/bin/env bash
# 部署 fan-bus-rhythm-rush：拉源码 → 覆盖构建文件 → 起 nginx + 应用
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

# --env-file 不能省：compose 的 project directory 是 compose 文件所在的 docker/，
# 不是仓库根目录，所以根目录的 .env 不会被自动加载。
COMPOSE="docker compose --env-file .env -f docker/docker-compose.yml"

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
# -x 一起清掉 gitignore 的残留（node_modules、.next 等）。构建在 Docker 里做、
# 数据库在命名卷里，workspace/src 不需要留任何未跟踪文件，否则会在服务器上越堆越大。
git -C "$SRC" clean -fdx
echo "    已切到 $(git -C "$SRC" log -1 --format='%h %s')"

# ---- 3. 用部署仓库的构建文件覆盖源码自带的 ----
echo "==> 覆盖构建文件"
cp docker/Dockerfile "$SRC/Dockerfile"
cp docker/.dockerignore "$SRC/.dockerignore"

# ---- 4. 构建并启动 ----
echo "==> 构建并启动（项目名 ${COMPOSE_PROJECT_NAME}）"
# nginx 的 depends_on 用了 service_healthy，所以这一步自己就会等应用健康；
# 失败时 compose 只会甩一句 "dependency failed to start"，这里补上应用日志。
if ! $COMPOSE up -d --build; then
  echo "启动失败，应用最近日志：" >&2
  $COMPOSE logs --tail 50 fan-bus >&2
  exit 1
fi

# nginx 的配置模板是 bind mount：文件内容变了不会进 compose 的 config hash，
# 容器不会被重建；而官方镜像的 envsubst 只在容器启动时渲染一次。
# 所以显式强制重建 nginx，保证改了 default.conf.template 一定生效。
echo "==> 重建 nginx 以应用配置模板"
$COMPOSE up -d --force-recreate nginx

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
