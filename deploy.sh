#!/usr/bin/env bash
# gemini-app2api 一键 Docker 部署脚本
#
# 默认流程：
#   1. git fetch + git pull --ff-only 拉取仓库最新代码
#   2. 准备 .env（管理员密码固定为 f3RggbXHH6d5T8UKKakg，端口设为 10006）
#   3. docker compose up -d --build 构建并启动 gateway
#   4. 等待 http://127.0.0.1:10006/health 通过并输出管理后台地址
#
# 用法：
#   ./deploy.sh                  一键部署（宿主机端口 10006）
#   ./deploy.sh --port 10006     指定宿主机端口
#   ./deploy.sh --no-pull        跳过 git 拉取，直接用当前工作区代码部署
#   ./deploy.sh --no-cache       不使用 Docker 构建缓存
#   ./deploy.sh --no-wait        启动后不等待健康检查
#   ./deploy.sh --show-password  打印当前管理员密码
#   ./deploy.sh --down           停止服务（保留 gateway-state 数据卷）
#   ./deploy.sh --public         绑定 0.0.0.0:10006（默认只绑定 127.0.0.1:10006）
#   ./deploy.sh --server-ip IP   直接以 http://IP:10006 对外提供服务（含 --public 绑定）
#   ./deploy.sh -h | --help      显示帮助
#
# 环境变量：
#   DEPLOY_PORT            宿主机端口，默认 10006
#   DEPLOY_BRANCH          要拉取的分支，默认 main
#   DEPLOY_ADMIN_PASSWORD  管理员密码，默认 f3RggbXHH6d5T8UKKakg

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
cd -- "$SCRIPT_DIR"

HOST_PORT="${DEPLOY_PORT:-10006}"
BRANCH="${DEPLOY_BRANCH:-main}"
DO_PULL=1
NO_CACHE=0
NO_WAIT=0
BIND_ALL=0
SERVER_IP=""
ACTION="deploy"

log()  { printf '[deploy] %s\n' "$*"; }
ok()   { printf '[deploy] OK  %s\n' "$*"; }
warn() { printf '[deploy] WARN  %s\n' "$*" >&2; }
die()  { printf '[deploy] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --port)
      [ "$#" -ge 2 ] || die "--port 缺少参数"
      HOST_PORT="$2"
      shift 2
      ;;
    --no-pull)       DO_PULL=0; shift ;;
    --no-cache)      NO_CACHE=1; shift ;;
    --no-wait)       NO_WAIT=1; shift ;;
    --show-password) ACTION="show-password"; shift ;;
    --down)          ACTION="down"; shift ;;
    --public)        BIND_ALL=1; shift ;;
    --server-ip)
      [ "$#" -ge 2 ] || die "--server-ip 缺少参数"
      SERVER_IP="$2"
      BIND_ALL=1
      shift 2
      ;;
    -h|--help)       usage; exit 0 ;;
    *)               die "未知参数: $1（--help 查看用法）" ;;
  esac
done

case "$HOST_PORT" in
  ''|*[!0-9]*) die "端口无效: $HOST_PORT" ;;
esac
if [ "$HOST_PORT" -lt 1 ] || [ "$HOST_PORT" -gt 65535 ]; then
  die "端口无效: $HOST_PORT"
fi

# 读取 .env 中某个键的值（只读最后一条未注释的赋值）。
read_env() {
  local key="$1" line
  [ -f .env ] || return 0
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}=" .env 2>/dev/null | tail -n 1 || true)"
  [ -n "$line" ] || return 0
  line="${line#*=}"
  line="${line%$'\r'}"
  # 去掉成对的外层引号（.env 手写时常见）。
  case "$line" in
    \"*\") line="${line#\"}"; line="${line%\"}" ;;
    \'*\') line="${line#\'}"; line="${line%\'}" ;;
  esac
  printf '%s' "$line"
}

# 在 .env 中设置/覆盖一个键（保留其他内容）。
write_env() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/gemini-app2api-env.XXXXXX")"
  if [ -f .env ]; then
    awk -v key="$key" -v value="$value" '
      $0 ~ "^[[:space:]]*(export[[:space:]]+)?" key "=" { next }
      { print }
      END { print key "=" value }
    ' .env > "$tmp" 2>/dev/null || {
      rm -f "$tmp"
      die "无法更新 .env"
    }
  else
    printf '%s=%s\n' "$key" "$value" > "$tmp"
  fi
  chmod 600 "$tmp"
  mv "$tmp" .env
}

if [ "$ACTION" = "show-password" ]; then
  [ -f .env ] || die "未找到 .env，请先运行 ./deploy.sh"
  password="$(read_env GATEWAY_ADMIN_PASSWORD)"
  [ -n "$password" ] || die ".env 中没有 GATEWAY_ADMIN_PASSWORD"
  printf '%s\n' "$password"
  exit 0
fi

command -v docker >/dev/null 2>&1 || die "未找到 docker，请先安装 Docker。"

if docker compose version >/dev/null 2>&1; then
  COMPOSE=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE=(docker-compose)
else
  die "未找到 Docker Compose（docker compose）或 docker-compose。"
fi

docker info >/dev/null 2>&1 || die "无法连接 Docker 守护进程，请确认 Docker 已启动。"

if [ "$BIND_ALL" -eq 1 ]; then
  OVERRIDE_FILE="$(mktemp "${TMPDIR:-/tmp}/gemini-app2api-compose.XXXXXX")"
  cat > "$OVERRIDE_FILE" <<EOF
services:
  gateway:
    ports: !override
      - "0.0.0.0:${HOST_PORT}:18989"
      - "127.0.0.1:18765:18765"
EOF
  trap 'rm -f "$OVERRIDE_FILE"' EXIT
  COMPOSE+=(-f compose.yaml -f "$OVERRIDE_FILE")
  warn "--public: 已绑定 0.0.0.0:${HOST_PORT}（默认只绑 127.0.0.1）。公网管理后台请设置 GATEWAY_PUBLIC_ORIGIN=https://<域名> 并前置 HTTPS 反向代理，或用 SSH 隧道。"
fi

if [ "$ACTION" = "down" ]; then
  log "停止并移除容器（保留数据卷）..."
  "${COMPOSE[@]}" down --remove-orphans
  ok "已停止"
  exit 0
fi

# ---------- 1. 自动拉取仓库最新代码 ----------
if [ "$DO_PULL" -eq 1 ]; then
  if [ -d .git ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    command -v git >/dev/null 2>&1 || die "未找到 git。"
    if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
      warn "检测到未提交的本地修改："
      git status --short --untracked-files=no >&2 || true
      die "为避免覆盖本地修改，已停止。请先提交或 git stash，或使用 --no-pull 直接部署当前代码。"
    fi
    log "拉取 origin/$BRANCH 最新代码..."
    git fetch --prune origin "$BRANCH" || die "git fetch 失败，请检查网络/远端配置。"
    if [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)" != "$BRANCH" ]; then
      if git show-ref --verify --quiet "refs/heads/$BRANCH"; then
        git checkout "$BRANCH" || die "git checkout $BRANCH 失败。"
      else
        git checkout -B "$BRANCH" "origin/$BRANCH" || die "无法创建本地分支 $BRANCH。"
      fi
    fi
    git merge --ff-only "origin/$BRANCH" || die "无法快进到 origin/$BRANCH（本地分支与远端分叉），请手动处理后重试。"
    ok "代码已更新: $(git rev-parse --short HEAD) $(git log -1 --pretty=%s)"
  else
    warn "当前目录不是 git 仓库，跳过自动拉取（使用当前工作区代码）。"
  fi
else
  warn "跳过 git 拉取（--no-pull）。"
fi

[ -f Dockerfile ] || die "缺少 Dockerfile: $SCRIPT_DIR"
[ -f compose.yaml ] || die "缺少 compose.yaml: $SCRIPT_DIR"

# ---------- 2. 准备 .env ----------
if [ ! -f .env ]; then
  if [ -f .env.example ]; then
    cp .env.example .env
    log "已从 .env.example 创建 .env"
  else
    : > .env
  fi
  chmod 600 .env
fi

# 管理员密码固定为 f3RggbXHH6d5T8UKKakg（DEPLOY_ADMIN_PASSWORD 可临时覆盖）。
DEFAULT_ADMIN_PASSWORD="f3RggbXHH6d5T8UKKakg"
ADMIN_PASSWORD_VALUE="${DEPLOY_ADMIN_PASSWORD:-$DEFAULT_ADMIN_PASSWORD}"
if [ "${#ADMIN_PASSWORD_VALUE}" -lt 12 ] || [ "${#ADMIN_PASSWORD_VALUE}" -gt 256 ]; then
  die "GATEWAY_ADMIN_PASSWORD 长度需为 12–256 个字符。"
fi

write_env GATEWAY_ADMIN_PASSWORD "$ADMIN_PASSWORD_VALUE"
write_env GATEWAY_PUBLISHED_PORT "$HOST_PORT"
if [ -n "$SERVER_IP" ]; then
  write_env GATEWAY_PUBLIC_ORIGIN "http://${SERVER_IP}:${HOST_PORT}"
  write_env GATEWAY_ALLOW_INSECURE_ORIGIN "1"
fi
chmod 600 .env 2>/dev/null || true

log "宿主机端口: $HOST_PORT -> 容器 18989"

"${COMPOSE[@]}" config --quiet || die "Docker Compose 配置无效。"

# ---------- 3. 构建并启动 ----------
if [ "$NO_CACHE" -eq 1 ]; then
  log "构建镜像（--no-cache）..."
  "${COMPOSE[@]}" build --no-cache || die "Docker 镜像构建失败。"
fi

# 先停掉本项目旧容器释放端口（从 127.0.0.1 切到 0.0.0.0 时 Docker 可能报 port is already allocated）。
"${COMPOSE[@]}" stop gateway >/dev/null 2>&1 || true

# 检查 10006 是否被其他容器占用，避免 docker 只抛一句 port is already allocated。
port_owners="$(docker ps --filter "publish=${HOST_PORT}" --format '{{.Names}} ({{.Ports}})' 2>/dev/null || true)"
if [ -n "$port_owners" ]; then
  warn "端口 $HOST_PORT 已被其他容器占用:"
  printf '%s\n' "$port_owners" >&2
  die "请先停止占用 $HOST_PORT 的容器（docker stop <容器名>），或改用 ./deploy.sh --port <其他端口>。"
fi

log "启动服务（docker compose up -d --build）..."
if ! "${COMPOSE[@]}" up -d --build --remove-orphans; then
  printf '\n--- 端口 %s 占用排查 ---\n' "$HOST_PORT" >&2
  if command -v ss >/dev/null 2>&1; then
    ss -ltnp 2>/dev/null | grep -E "[:.]${HOST_PORT}[[:space:]]" >&2 || true
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$HOST_PORT" -sTCP:LISTEN >&2 || true
  fi
  docker ps -a --format '{{.Names}} | {{.Status}} | {{.Ports}}' >&2 || true
  die "Docker Compose 启动失败：若提示 port is already allocated，先执行 docker ps --filter publish=$HOST_PORT 找到占用者并停止它，或 ./deploy.sh --port <其他端口>。"
fi

# ---------- 4. 等待健康检查 ----------
if [ "$NO_WAIT" -eq 1 ]; then
  warn "跳过健康检查（--no-wait）。"
else
  if command -v curl >/dev/null 2>&1; then
    log "等待健康检查 http://127.0.0.1:${HOST_PORT}/health ..."
    healthy=0
    n=1
    while [ "$n" -le 60 ]; do
      if curl -fsS --max-time 2 "http://127.0.0.1:${HOST_PORT}/health" >/dev/null 2>&1; then
        healthy=1
        break
      fi
      sleep 2
      n=$((n + 1))
    done
    if [ "$healthy" -ne 1 ]; then
      printf '\n--- docker compose logs (tail 80) ---\n' >&2
      "${COMPOSE[@]}" logs --tail=80 || true
      die "健康检查未通过（端口 $HOST_PORT）。请查看上面的日志。"
    fi
    ok "健康检查通过: http://127.0.0.1:${HOST_PORT}/health"
  else
    warn "未找到 curl，跳过健康检查。"
  fi
fi

# ---------- 5. 部署信息 ----------
printf '\n'
printf '%s\n' '=============================================================================='
printf '%s\n' '  gemini-app2api Docker 部署完成'
printf '%s\n' '=============================================================================='
printf '  管理后台    : http://127.0.0.1:%s/admin/\n' "$HOST_PORT"
printf '  API Base    : http://127.0.0.1:%s/v1\n' "$HOST_PORT"
printf '  健康检查    : http://127.0.0.1:%s/health\n' "$HOST_PORT"
printf '  管理员密码  : %s\n' "$ADMIN_PASSWORD_VALUE"
printf '\n'
printf '%s\n' '  下一步：打开管理后台 → 账户 → + Google 登录 → 测试 → API 密钥 → 创建密钥。'
printf '%s\n' '  远程服务器请用 SSH 隧道：'
printf '    ssh -N -L %s:127.0.0.1:%s -L 18765:127.0.0.1:18765 <user>@<server>\n' "$HOST_PORT" "$HOST_PORT"
printf '%s\n' '  停止服务: ./deploy.sh --down'
printf '%s\n' '=============================================================================='

"${COMPOSE[@]}" ps
