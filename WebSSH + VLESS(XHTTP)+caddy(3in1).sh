#!/usr/bin/env bash
# ============================================================
# WebSSH + VLESS(XHTTP) 代理节点 一键部署脚本 (Caddy 三合一版: HTTP-01 / DNS-01 / 源站证书)
# 支持: Debian / Ubuntu / Alpine
#
# 最终效果 (同一个域名、同一个 Cloudflare HTTPS 端口):
#   https://域名:端口/            -> Jrohy/webssh 网页终端
#   https://域名:端口/<xhttp路径> -> xray VLESS + XHTTP 节点
#
# 架构:
#   客户端 -> Cloudflare(代理) -> Caddy(TLS, 自动申请/续期 Let's Encrypt 证书)
#     ├─ /            -> 127.0.0.1:WEBSSH_PORT
#     └─ /<xhttp路径> -> 127.0.0.1:XRAY_PORT
#
# 证书三选一 (安装时交互选择, 或 CERT_MODE=http01|dns01|origin):
#   http01  Caddy 自动申请/续期, 不要 Token, 源站要开 80 端口给验证
#   dns01   Caddy 自动申请/续期, 要 Cloudflare API Token (Edit zone DNS),
#           不用开 80 端口
#   origin  用现成的源站证书 (如 Cloudflare Origin CA), 不申请, 不用开 80
#
# 前提:
#   1. 域名已在 Cloudflare 开启代理 (橙色云朵)
#   2. 源站安全组/防火墙放行 TLS 端口 (默认 2083); http01 还要放行 80
#   3. dns01 准备 Cloudflare API Token; origin 准备证书/私钥文件
#   4. 使用 Cloudflare 支持的 HTTPS 端口: 443/2053/2083/2087/2096/8443
#   5. 安装完成后, 把 Cloudflare 加密模式改为 Full (strict)
#   6. xray 版本需支持 XHTTP (v24.9.16 及以上); 客户端同样需要支持 XHTTP
#
# 关于 XHTTP 模式:
#   经 Cloudflare CDN 时推荐 packet-up (默认)。stream-up / stream-one 依赖
#   请求体流式上传, 经 CDN 往往不稳定。
#
# 用法:
#   bash install-webssh-vless-caddy-all.sh install
#   bash install-webssh-vless-caddy-all.sh info        # 重新显示节点信息
#   bash install-webssh-vless-caddy-all.sh status
#   bash install-webssh-vless-caddy-all.sh restart
#   bash install-webssh-vless-caddy-all.sh uninstall   # 卸载 webssh 及本脚本添加的 caddy/xray 配置
#
# 可用环境变量 (都可选):
#   WEBSSH_DOMAIN        域名 (不填则交互输入)
#   ACME_EMAIL           Let's Encrypt 账号邮箱 (可选)
#   CERT_MODE            http01 / dns01 / origin (不填则交互选择; 重部署复用)
#   CLOUDFLARE_API_TOKEN dns01 用, 不填则交互输入; 重部署自动复用
#   CERT_FILE / KEY_FILE origin 用, 源站证书/私钥文件路径
#   WEBSSH_TLS_PORT      Caddy 对外 TLS 端口, 默认 2083
#   WEBSSH_PORT          webssh 本地端口, 默认 5032
#   WEBSSH_HOST          webssh 监听地址, 默认 127.0.0.1 (改版 webssh 支持 -host)
#   WEBSSH_BIN_SRC       本地 webssh 改版二进制路径 (或 zip), 填了就不下载
# webssh 二进制默认从 https://github.com/xlsxmp/webssh 下载改版 zip
#   WEBSSH_AUTH          webssh 登录保护, 格式 用户名:密码 (强烈建议开启)
#   XRAY_PORT            xray XHTTP 入站本地端口, 默认 8082
#   XRAY_UUID            节点 UUID, 不填自动生成 (已有 UUID 想复用就填这里)
#   XHTTP_PATH           XHTTP 路径, 不填自动生成, 形如 /xxxxxxxx
#   XHTTP_MODE           XHTTP 模式, 默认 packet-up (可选 auto/packet-up/stream-up/stream-one)
#   XRAY_CONFIG          xray 配置文件路径, 不填自动探测
# ============================================================

set -euo pipefail

WEBSSH_DOWNLOAD_BASE="https://github.com/xlsxmp/webssh/raw/refs/heads/master"
# xray / caddy 二进制也从同一仓库下载 (xray_linux_<arch>.zip / caddy_linux_<arch>.zip)
BIN_DOWNLOAD_BASE="${BIN_DOWNLOAD_BASE:-https://github.com/xlsxmp/webssh/raw/refs/heads/master}"
BINARY="/usr/local/bin/webssh"
CONFIG_DIR="/etc/webssh"
STATE_FILE="${CONFIG_DIR}/deploy.env"

CADDY_BIN="/usr/local/bin/caddy"
CADDY_DIR="/etc/caddy"
CADDYFILE="${CADDY_DIR}/Caddyfile"
CADDY_ENV_FILE="${CADDY_DIR}/caddy.env"   # 只存 Cloudflare Token, 权限 600
CADDY_DATA_DIR="/var/lib/caddy"
MARKER="webssh-vless-caddy"

WEBSSH_PORT="${WEBSSH_PORT:-5032}"
WEBSSH_HOST="${WEBSSH_HOST:-127.0.0.1}"
WEBSSH_BIN_SRC="${WEBSSH_BIN_SRC:-}"
WEBSSH_AUTH="${WEBSSH_AUTH:-}"
DOMAIN="${WEBSSH_DOMAIN:-}"
ACME_EMAIL="${ACME_EMAIL:-}"
CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
CERT_MODE="${CERT_MODE:-}"
CERT_FILE="${CERT_FILE:-}"
KEY_FILE="${KEY_FILE:-}"
TLS_PORT="${WEBSSH_TLS_PORT:-2083}"
XRAY_PORT="${XRAY_PORT:-8082}"
XRAY_UUID="${XRAY_UUID:-}"
XHTTP_PATH="${XHTTP_PATH:-}"
XHTTP_MODE="${XHTTP_MODE:-packet-up}"
XRAY_CONFIG="${XRAY_CONFIG:-}"

RED='\033[31m'; GREEN='\033[32m'; YELLOW='\033[33m'; BLUE='\033[34m'; NC='\033[0m'
info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

[[ $EUID -eq 0 ]] || { error "请使用 root 运行此脚本"; exit 1; }

have_systemd() { command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; }

svc_enable_restart() {
  local name="$1"
  if have_systemd; then
    systemctl enable "$name" >/dev/null 2>&1 || true
    systemctl restart "$name"
  else
    rc-update add "$name" default >/dev/null 2>&1 || true
    rc-service "$name" restart
  fi
}

svc_restart() {
  local name="$1"
  if have_systemd; then systemctl restart "$name"; else rc-service "$name" restart; fi
}

# ------------------------------------------------------------
# 系统检测 & 依赖
# ------------------------------------------------------------
detect_os() {
  [[ -f /etc/os-release ]] || { error "无法识别操作系统"; exit 1; }
  # shellcheck disable=SC1091
  . /etc/os-release
  OS="${ID}"
  case "$OS" in
    debian|ubuntu) PKG="apt" ;;
    alpine)        PKG="apk" ;;
    *) error "暂不支持系统: ${OS}"; exit 1 ;;
  esac
  info "系统: ${OS} ${VERSION_ID:-}"
}

install_deps() {
  info "安装依赖..."
  if [[ "$PKG" == "apt" ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl ca-certificates openssl jq iproute2 unzip
  else
    apk add --no-cache curl ca-certificates openssl jq iproute2 unzip
  fi
  update-ca-certificates >/dev/null 2>&1 || true
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) error "不支持的 CPU 架构: $(uname -m) (webssh / caddy 上游仅提供 amd64 / arm64)"; exit 1 ;;
  esac
}

# ------------------------------------------------------------
# 端口预检 (改任何配置之前先查, 避免装到一半才发现端口被占)
# ------------------------------------------------------------
# check_one_port <端口> <本脚本自己的进程名> <用途> <改端口的环境变量>
check_one_port() {
  local port="$1" own="$2" label="$3" env_name="$4"
  local lines names name
  lines="$(ss -H -tlnp 2>/dev/null | awk -v suffix=":${port}" '
    { n = length($4); if (n >= length(suffix) && substr($4, n - length(suffix) + 1) == suffix) print }')"
  [[ -z "$lines" ]] && return 0
  names="$(printf '%s\n' "$lines" | grep -o '"[^"]*"' | tr -d '"' | sort -u || true)"
  # 重部署时端口被本脚本自己的服务占着是正常的, 放行
  if [[ -n "$names" ]]; then
    local only_own=1
    while IFS= read -r name; do
      [[ "$name" == "$own" ]] || only_own=0
    done <<< "$names"
    [[ "$only_own" -eq 1 ]] && return 0
  fi
  if [[ -n "$env_name" ]]; then
    error "端口 ${port} (${label}) 已被占用, 先停掉占用它的服务, 或用 ${env_name}=<其他端口> 换端口再装:"
  else
    error "端口 ${port} (${label}) 已被占用, 请先停掉占用它的服务:"
  fi
  printf '%s\n' "$lines" >&2
  if [[ "$names" == *"nginx"* ]]; then
    if [[ "$label" == "Caddy 对外 TLS" ]]; then
      error "占用者是 nginx: 原 nginx 版脚本/现有站点还在监听这个端口。停掉 nginx (systemctl stop nginx / rc-service nginx stop), 或换一个 Cloudflare 支持的端口, 如 WEBSSH_TLS_PORT=8443。"
    fi
  fi
  exit 1
}

choose_cert_mode() {
  if [[ -z "$CERT_MODE" && -f "$STATE_FILE" ]]; then
    CERT_MODE="$(. "$STATE_FILE"; echo "${CERT_MODE:-}")"
  fi
  if [[ -z "$CERT_MODE" ]]; then
    echo "选择证书方式:"
    echo "  1) http01  自动申请, 不要 Token, 源站开 80 端口"
    echo "  2) dns01   自动申请, 要 Cloudflare Token, 不开 80"
    echo "  3) origin  用现成源站证书 (Origin CA), 不开 80"
    local ans=""
    read -r -p "输入 1/2/3: " ans
    case "$ans" in
      1) CERT_MODE="http01" ;;
      2) CERT_MODE="dns01" ;;
      3) CERT_MODE="origin" ;;
      *) error "无效选择: ${ans}"; exit 1 ;;
    esac
  fi
  case "$CERT_MODE" in
    http01|dns01|origin) info "证书方式: ${CERT_MODE}" ;;
    *) error "CERT_MODE 无效: ${CERT_MODE} (可选 http01/dns01/origin)"; exit 1 ;;
  esac
}

precheck_ports() {
  local p
  for p in "$TLS_PORT" "$WEBSSH_PORT" "$XRAY_PORT"; do
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) \
      || { error "端口不合法: ${p}"; exit 1; }
  done
  if [[ "$TLS_PORT" == "$WEBSSH_PORT" || "$TLS_PORT" == "$XRAY_PORT" || "$WEBSSH_PORT" == "$XRAY_PORT" ]]; then
    error "三个端口不能相同: TLS=${TLS_PORT} webssh=${WEBSSH_PORT} xray=${XRAY_PORT}"
    exit 1
  fi
  if ! command -v ss >/dev/null 2>&1; then
    warn "没有 ss 命令, 跳过端口预检; 若端口被占, 安装会在启动服务时失败"
    return 0
  fi
  if [[ "$CERT_MODE" == "http01" ]]; then
    [[ "$TLS_PORT" != "80" && "$WEBSSH_PORT" != "80" && "$XRAY_PORT" != "80" ]] \
      || { error "http01 模式 80 端口留给验证, 其他端口不能用 80"; exit 1; }
    check_one_port 80 caddy "Caddy HTTP-01 验证" ""
  fi
  check_one_port "$TLS_PORT"    caddy  "Caddy 对外 TLS" WEBSSH_TLS_PORT
  check_one_port "$WEBSSH_PORT" webssh "webssh 本地"    WEBSSH_PORT
  check_one_port "$XRAY_PORT"   xray   "xray XHTTP 本地" XRAY_PORT
  success "端口预检通过: ${TLS_PORT} / ${WEBSSH_PORT} / ${XRAY_PORT} 无冲突"
}

# ------------------------------------------------------------
# webssh
# ------------------------------------------------------------
# 从 zip 里取出 webssh 二进制到 $2 (zip 路径 $1)
extract_webssh_zip() {
  local zip="$1" dest="$2" tmp found
  tmp="$(mktemp -d)"
  unzip -o -q "$zip" -d "$tmp" || { rm -rf "$tmp"; error "解压失败: $zip"; exit 1; }
  found="$(find "$tmp" -type f -name "webssh_linux_${ARCH}" | head -n1)"
  [[ -n "$found" ]] || found="$(find "$tmp" -type f -name "webssh" | head -n1)"
  [[ -n "$found" ]] || found="$(find "$tmp" -type f ! -name "*.txt" ! -name "*.patch" ! -name "*.md" | head -n1)"
  if [[ -z "$found" ]]; then
    rm -rf "$tmp"
    error "zip 里没找到 webssh 二进制: $zip"
    exit 1
  fi
  cp -f "$found" "$dest"
  rm -rf "$tmp"
}

# 下载 $1 的 zip 并把其中二进制装到 $2; 失败返回 1 (供官源->自有仓库回退)
download_bin_zip() {
  local url="$1" dest="$2" tmp found
  tmp="$(mktemp -d)"
  info "下载: ${url}"
  curl -fsSL --connect-timeout 15 "$url" -o "${tmp}/bin.zip" \
    || { rm -rf "$tmp"; warn "下载失败: ${url}"; return 1; }
  unzip -o -q "${tmp}/bin.zip" -d "$tmp" || { rm -rf "$tmp"; warn "解压失败: ${url}"; return 1; }
  found="$(find "$tmp" -type f -name "$(basename "$dest")" | head -n1)"
  [[ -n "$found" ]] || found="$(find "$tmp" -type f ! -name "*.zip" ! -name "*.txt" ! -name "*.md" ! -name "*.dat" | head -n1)"
  [[ -n "$found" && -s "$found" ]] || { rm -rf "$tmp"; warn "zip 里没找到二进制: ${url}"; return 1; }
  install -m 0755 "$found" "$dest"
  rm -rf "$tmp"
}

# 下载 $1 的裸二进制装到 $2; 失败返回 1
download_bin_raw() {
  local url="$1" dest="$2" tmp
  tmp="$(mktemp)"
  info "下载: ${url}"
  curl -fsSL --connect-timeout 15 "$url" -o "$tmp" \
    || { rm -f "$tmp"; warn "下载失败: ${url}"; return 1; }
  [[ -s "$tmp" ]] || { rm -f "$tmp"; warn "下载文件为空: ${url}"; return 1; }
  install -m 0755 "$tmp" "$dest"
  rm -f "$tmp"
}

install_webssh() {
  info "安装 webssh (改版, 监听 ${WEBSSH_HOST})..."
  local tmp bin
  tmp="$(mktemp -d)"
  bin="${tmp}/webssh"

  if [[ -n "$WEBSSH_BIN_SRC" ]]; then
    [[ -f "$WEBSSH_BIN_SRC" ]] || { rm -rf "$tmp"; error "WEBSSH_BIN_SRC 文件不存在: ${WEBSSH_BIN_SRC}"; exit 1; }
    info "使用本地二进制: ${WEBSSH_BIN_SRC}"
    case "$WEBSSH_BIN_SRC" in
      *.zip) extract_webssh_zip "$WEBSSH_BIN_SRC" "$bin" ;;
      *)     cp -f "$WEBSSH_BIN_SRC" "$bin" ;;
    esac
  else
    local url="${WEBSSH_DOWNLOAD_BASE}/webssh_linux_${ARCH}.zip"
    info "下载: ${url}"
    curl -fL --progress-bar "$url" -o "${tmp}/webssh.zip" \
      || { rm -rf "$tmp"; error "下载失败: $url"; exit 1; }
    extract_webssh_zip "${tmp}/webssh.zip" "$bin"
  fi

  [[ -s "$bin" ]] || { rm -rf "$tmp"; error "webssh 二进制为空"; exit 1; }
  chmod +x "$bin"
  # 必须是支持 -host 的改版, 否则会监听 0.0.0.0 暴露公网, 直接拒绝
  if ! "$bin" -help 2>&1 | grep -q -- '-host'; then
    rm -rf "$tmp"
    error "该 webssh 二进制不支持 -host (不是改版), 为避免监听公网已中止"
    exit 1
  fi

  install -m 0755 "$bin" "$BINARY"
  rm -rf "$tmp"
  success "webssh 二进制安装完成"
}

install_webssh_service() {
  if [[ -n "$WEBSSH_AUTH" && ! "$WEBSSH_AUTH" =~ ^[^:[:space:]]+:[^[:space:]]+$ ]]; then
    error "WEBSSH_AUTH 格式应为 用户名:密码 (不能含空格)"
    exit 1
  fi
  [[ "$WEBSSH_HOST" =~ ^[A-Za-z0-9.:-]+$ ]] || { error "WEBSSH_HOST 不合法: ${WEBSSH_HOST}"; exit 1; }
  local args="-p ${WEBSSH_PORT}"
  # 改版 webssh 支持 -host 监听地址; 上游原版没有这个参数, 传了会启动失败, 先探测
  local help_out=""
  help_out="$("$BINARY" -help 2>&1 || true)"
  if [[ "$help_out" == *"-host"* ]]; then
    args="-host ${WEBSSH_HOST} ${args}"
  else
    warn "当前 webssh 二进制不支持 -host 参数 (上游原版), 将监听 0.0.0.0:${WEBSSH_PORT}, 务必用防火墙/安全组挡住该端口"
  fi
  [[ -n "$WEBSSH_AUTH" ]] && args="${args} -a ${WEBSSH_AUTH}"

  mkdir -p "$CONFIG_DIR"

  # 对外由 Caddy 提供; webssh 自身端口不要在安全组/防火墙放行
  if have_systemd; then
    cat > /etc/systemd/system/webssh.service <<EOF
[Unit]
Description=Jrohy WebSSH
After=network.target

[Service]
Type=simple
ExecStart=${BINARY} ${args}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
  else
    cat > /etc/init.d/webssh <<EOF
#!/sbin/openrc-run

name="webssh"
description="Jrohy WebSSH"
command="${BINARY}"
command_args="${args}"
command_background="yes"
pidfile="/run/webssh.pid"

depend() {
    need net
}
EOF
    chmod +x /etc/init.d/webssh
  fi

  svc_enable_restart webssh
  sleep 2
  success "webssh 服务已启动并设置开机自启 (本地端口 ${WEBSSH_PORT})"
  [[ -z "$WEBSSH_AUTH" ]] && warn "未开启 webssh 登录保护 (WEBSSH_AUTH), 任何人打开页面都能尝试登录你的服务器, 强烈建议开启"
  return 0
}

# ------------------------------------------------------------
# xray
# ------------------------------------------------------------
find_xray_config() {
  if [[ -n "$XRAY_CONFIG" ]]; then return 0; fi
  local p
  for p in /usr/local/etc/xray/config.json /etc/xray/config.json /etc/xray/config/config.json; do
    if [[ -f "$p" ]]; then XRAY_CONFIG="$p"; return 0; fi
  done
  return 0
}

install_xray() {
  if command -v xray >/dev/null 2>&1; then
    info "检测到已安装 xray: $(command -v xray)"
  else
    info "未检测到 xray, 优先官源安装, 失败回退自有仓库..."
    local xray_ok=0
    if [[ "$PKG" == "apk" ]]; then
      apk add --no-cache xray && xray_ok=1 || true
    else
      bash -c "$(curl -fsSL --connect-timeout 15 https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install && xray_ok=1 || true
    fi
    if [[ "$xray_ok" -ne 1 ]] || ! command -v xray >/dev/null 2>&1; then
      warn "官源安装 xray 失败, 改从自有仓库下载"
      download_bin_zip "${BIN_DOWNLOAD_BASE}/xray_linux_${ARCH}.zip" /usr/local/bin/xray \
        || { error "xray 官源和自有仓库都下载失败"; exit 1; }
    fi
    success "xray 安装完成: $(xray version 2>/dev/null | head -n1)"
  fi
  # 没有 xray 服务单元时自己建一个 (配置路径在 find_xray_config 后确定, 先用默认路径占位,
  # configure_xray 前会按实际 XRAY_CONFIG 重写)
  install_xray_service

  find_xray_config
  if [[ -z "$XRAY_CONFIG" ]]; then
    # 全新安装: 按各自惯例的默认路径新建
    if [[ "$PKG" == "apk" ]]; then XRAY_CONFIG="/etc/xray/config.json"
    else XRAY_CONFIG="/usr/local/etc/xray/config.json"; fi
    mkdir -p "$(dirname "$XRAY_CONFIG")"
    echo '{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"protocol":"freedom","settings":{}}]}' > "$XRAY_CONFIG"
    info "新建 xray 配置: ${XRAY_CONFIG}"
  else
    info "使用已有 xray 配置: ${XRAY_CONFIG}"
  fi
}

install_xray_service() {
  local cfg="${XRAY_CONFIG:-/usr/local/etc/xray/config.json}"
  [[ "$PKG" == "apk" && -z "$XRAY_CONFIG" ]] && cfg="/etc/xray/config.json"
  if have_systemd; then
    [[ -f /etc/systemd/system/xray.service ]] && grep -q "xray" /etc/systemd/system/xray.service && return 0
    cat > /etc/systemd/system/xray.service <<EOF
[Unit]
Description=Xray
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/xray run -config ${cfg}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
  else
    [[ -f /etc/init.d/xray ]] && return 0
    cat > /etc/init.d/xray <<EOF
#!/sbin/openrc-run
name="xray"
description="Xray"
command="/usr/local/bin/xray"
command_args="run -config ${cfg}"
command_background="yes"
pidfile="/run/xray.pid"
depend() {
    need net
}
EOF
    chmod +x /etc/init.d/xray
  fi
}

prepare_node_params() {
  # 若之前部署过, 复用旧的 UUID / 路径, 保证重复运行不改变节点信息。
  # 只读这两项 (在子 shell 里 source), 不会覆盖刚输入的域名等变量。
  if [[ -f "$STATE_FILE" ]]; then
    if [[ -z "$XRAY_UUID" ]]; then
      XRAY_UUID="$(. "$STATE_FILE"; echo "${XRAY_UUID:-}")"
    fi
    if [[ -z "$XHTTP_PATH" ]]; then
      XHTTP_PATH="$(. "$STATE_FILE"; echo "${XHTTP_PATH:-}")"
    fi
  fi

  if [[ -z "$XRAY_UUID" ]]; then
    XRAY_UUID="$(cat /proc/sys/kernel/random/uuid)"
  fi
  [[ "$XRAY_UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
    || { error "XRAY_UUID 格式不正确: ${XRAY_UUID}"; exit 1; }

  if [[ -z "$XHTTP_PATH" ]]; then
    # 不用 tr|head 管道: pipefail 下会因 SIGPIPE(141) 使脚本静默退出
    XHTTP_PATH="/$(openssl rand -hex 12)"
  fi
  if [[ "$XHTTP_PATH" != /* ]]; then
    XHTTP_PATH="/${XHTTP_PATH}"
  fi
  # 路径会写进 Caddyfile, 只允许安全字符, 且不能是根路径 (会和 webssh 冲突)
  [[ "$XHTTP_PATH" =~ ^/[A-Za-z0-9._~/-]+$ && "$XHTTP_PATH" != "/" ]] \
    || { error "XHTTP_PATH 不合法: ${XHTTP_PATH} (只能含字母数字和 . _ ~ / -, 且不能是 /)"; exit 1; }

  case "$XHTTP_MODE" in
    auto|packet-up|stream-up|stream-one) ;;
    *) error "XHTTP_MODE 无效: ${XHTTP_MODE} (可选 auto/packet-up/stream-up/stream-one)"; exit 1 ;;
  esac
  return 0
}

configure_xray() {
  local inbound tmp
  inbound="$(jq -n \
    --argjson port "$XRAY_PORT" \
    --arg uuid "$XRAY_UUID" \
    --arg path "$XHTTP_PATH" \
    --arg host "$DOMAIN" \
    --arg mode "$XHTTP_MODE" \
    '{
      port: $port,
      listen: "127.0.0.1",
      protocol: "vless",
      settings: { clients: [ { id: $uuid, level: 0 } ], decryption: "none" },
      streamSettings: {
        network: "xhttp",
        security: "none",
        xhttpSettings: { path: $path, host: $host, mode: $mode }
      }
    }')"

  cp -a "$XRAY_CONFIG" "${XRAY_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"

  tmp="$(mktemp)"
  # 只追加/更新本脚本负责的那个入站 (按端口识别), 不动已有的其他入站;
  # 已有配置若没有出站, 补一个 freedom, 否则节点连上也出不去
  jq --argjson ib "$inbound" --argjson port "$XRAY_PORT" \
      '.inbounds = (((.inbounds // []) | map(select(.port != $port))) + [$ib])
       | if ((.outbounds // []) | length) == 0
         then .outbounds = [{protocol: "freedom", settings: {}}]
         else . end' \
      "$XRAY_CONFIG" > "$tmp"
  cat "$tmp" > "$XRAY_CONFIG"
  rm -f "$tmp"

  if ! { xray run -test -config "$XRAY_CONFIG" >/dev/null 2>&1 \
      || xray -test -config "$XRAY_CONFIG" >/dev/null 2>&1; }; then
    warn "xray 配置自检未通过: 可能是 xray 版本过旧 (XHTTP 需要 v24.9.16 及以上), 或当前版本不支持该自检命令。"
    warn "当前版本: $(xray version 2>/dev/null | head -n1 || echo 未知); 配置文件: ${XRAY_CONFIG}"
  fi

  svc_enable_restart xray
  success "xray 已加入 VLESS+XHTTP 入站 (127.0.0.1:${XRAY_PORT}, 路径 ${XHTTP_PATH}, 模式 ${XHTTP_MODE})"
}

# ------------------------------------------------------------
# 域名 & Caddy
# ------------------------------------------------------------
collect_domain() {
  if [[ -z "$DOMAIN" && -f "$STATE_FILE" ]]; then
    DOMAIN="$(. "$STATE_FILE"; echo "${DOMAIN:-}")"
  fi
  if [[ -z "$DOMAIN" ]]; then
    read -rp "请输入域名 (已在 Cloudflare 代理, 如 webssh.example.com): " DOMAIN
  fi
  DOMAIN="$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]] \
    || { error "域名格式不正确: ${DOMAIN}"; exit 1; }

  case "$TLS_PORT" in
    443|2053|2083|2087|2096|8443) ;;
    *) warn "端口 ${TLS_PORT} 不在 Cloudflare 支持的 HTTPS 端口列表 (443/2053/2083/2087/2096/8443) 中, 可能无法被代理" ;;
  esac
  info "域名: ${DOMAIN}, TLS 端口: ${TLS_PORT}"
}

collect_cert_inputs() {
  case "$CERT_MODE" in
    dns01) collect_cf_token ;;
    origin)
      if [[ -z "$CERT_FILE" && -f "$STATE_FILE" ]]; then
        CERT_FILE="$(. "$STATE_FILE"; echo "${CERT_FILE:-}")"
        KEY_FILE="$(. "$STATE_FILE"; echo "${KEY_FILE:-}")"
      fi
      [[ -n "$CERT_FILE" ]] || read -r -p "源站证书文件路径 (如 /etc/nginx/ssl/origin.pem): " CERT_FILE
      [[ -n "$KEY_FILE" ]]  || read -r -p "源站私钥文件路径 (如 /etc/nginx/ssl/origin.key): " KEY_FILE
      [[ -f "$CERT_FILE" ]] || { error "证书文件不存在: ${CERT_FILE}"; exit 1; }
      [[ -f "$KEY_FILE" ]]  || { error "私钥文件不存在: ${KEY_FILE}"; exit 1; }
      openssl x509 -in "$CERT_FILE" -noout >/dev/null 2>&1 \
        || { error "证书文件无法解析: ${CERT_FILE}"; exit 1; }
      openssl pkey -in "$KEY_FILE" -noout >/dev/null 2>&1 \
        || { error "私钥文件无法解析: ${KEY_FILE}"; exit 1; }
      ;;
  esac
}

collect_cf_token() {
  if [[ -z "$CLOUDFLARE_API_TOKEN" && -f "$STATE_FILE" ]]; then
    CLOUDFLARE_API_TOKEN="$(. "$STATE_FILE"; echo "${CLOUDFLARE_API_TOKEN:-}")"
  fi
  if [[ -z "$CLOUDFLARE_API_TOKEN" ]]; then
    read -rsp "请输入 Cloudflare API Token (Edit zone DNS 权限): " CLOUDFLARE_API_TOKEN
    echo
  fi
  [[ -n "$CLOUDFLARE_API_TOKEN" ]] || { error "CLOUDFLARE_API_TOKEN 不能为空"; exit 1; }
  export CLOUDFLARE_API_TOKEN
}

install_caddy() {
  # 只有 dns01 需要带 cloudflare DNS 插件的构建版; http01/origin 标准版即可
  if [[ -x "$CADDY_BIN" ]] && "$CADDY_BIN" version >/dev/null 2>&1; then
    if [[ "$CERT_MODE" != "dns01" ]] \
       || "$CADDY_BIN" list-modules 2>/dev/null | grep -q '^dns.providers.cloudflare$'; then
      info "检测到已安装 Caddy: $("$CADDY_BIN" version | head -n1)"
      return 0
    fi
    info "现有 Caddy 不带 Cloudflare DNS 插件, 重新下载带插件版..."
  fi
  # 官源优先 (dns01 带插件构建, 其他标准版), 失败回退自有仓库的带插件版
  local official_url="https://caddyserver.com/api/download?os=linux&arch=${ARCH}"
  [[ "$CERT_MODE" == "dns01" ]] && official_url="${official_url}&p=github.com/caddy-dns/cloudflare"
  if ! download_bin_raw "$official_url" "$CADDY_BIN" \
     || { [[ "$CERT_MODE" == "dns01" ]] \
          && ! "$CADDY_BIN" list-modules 2>/dev/null | grep -q '^dns.providers.cloudflare$'; }; then
    warn "官源 Caddy 下载失败或不带插件, 改从自有仓库下载"
    download_bin_zip "${BIN_DOWNLOAD_BASE}/caddy_linux_${ARCH}.zip" "$CADDY_BIN" \
      || { error "Caddy 官源和自有仓库都下载失败"; exit 1; }
  fi
  if [[ "$CERT_MODE" == "dns01" ]] \
     && ! "$CADDY_BIN" list-modules 2>/dev/null | grep -q '^dns.providers.cloudflare$'; then
    error "下载的 Caddy 不带 Cloudflare DNS 插件"
    exit 1
  fi
  success "Caddy 安装完成: $("$CADDY_BIN" version | head -n1)"
}

install_caddy_service() {
  mkdir -p "$CADDY_DIR" "$CADDY_DATA_DIR"
  # Token 不写进 service 文件 (默认 644, 本机任何用户可读), 单独放 600 的 env 文件
  ( umask 077; printf 'CLOUDFLARE_API_TOKEN=%s\n' "$CLOUDFLARE_API_TOKEN" > "$CADDY_ENV_FILE" )
  chmod 600 "$CADDY_ENV_FILE"
  if have_systemd; then
    cat > /etc/systemd/system/caddy.service <<EOF
# ${MARKER}
[Unit]
Description=Caddy (WebSSH + VLESS XHTTP reverse proxy)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${CADDY_BIN} run --environ --config ${CADDYFILE}
ExecReload=${CADDY_BIN} reload --config ${CADDYFILE} --force
TimeoutStopSec=5s
LimitNOFILE=1048576
Environment=HOME=${CADDY_DATA_DIR}
EnvironmentFile=${CADDY_ENV_FILE}
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
  else
    cat > /etc/init.d/caddy <<EOF
#!/sbin/openrc-run
# ${MARKER}

name="caddy"
description="Caddy reverse proxy"
command="${CADDY_BIN}"
command_args="run --environ --config ${CADDYFILE}"
command_background="yes"
pidfile="/run/caddy.pid"
export HOME="${CADDY_DATA_DIR}"
export CERT_MODE="${CERT_MODE}"
CERT_FILE="${CERT_FILE}"
KEY_FILE="${KEY_FILE}"
[ -f "${CADDY_ENV_FILE}" ] && . "${CADDY_ENV_FILE}"
export CLOUDFLARE_API_TOKEN

depend() {
    need net
}
EOF
    chmod +x /etc/init.d/caddy
  fi
}

configure_caddy() {
  mkdir -p "$CADDY_DIR" "$CADDY_DATA_DIR"

  # 备份已有的 Caddyfile (不是本脚本写的才备份, 避免把自己的配置当备份)
  if [[ -f "$CADDYFILE" ]] && ! grep -q "$MARKER" "$CADDYFILE" 2>/dev/null; then
    cp -a "$CADDYFILE" "${CADDYFILE}.bak.$(date +%Y%m%d%H%M%S)"
    warn "检测到已有 Caddyfile, 已备份; 本脚本会接管 Caddy 配置, 原有站点暂时失效, 卸载时恢复"
  fi

  local email_line="" global_extra="" tls_line=""
  [[ -n "$ACME_EMAIL" ]] && email_line="    email ${ACME_EMAIL}"
  case "$CERT_MODE" in
    http01)
      # 不关自动 HTTPS 跳转: Caddy 监听 80 回答 HTTP-01 验证
      global_extra="    cert_issuer acme {
        disable_tlsalpn_challenge
    }"
      ;;
    dns01)
      global_extra="    acme_dns cloudflare {env.CLOUDFLARE_API_TOKEN}
    auto_https disable_redirects"
      ;;
    origin)
      install -m 0644 "$CERT_FILE" "${CADDY_DIR}/origin.pem"
      install -m 0600 "$KEY_FILE" "${CADDY_DIR}/origin.key"
      global_extra="    auto_https disable_redirects"
      tls_line="    tls ${CADDY_DIR}/origin.pem ${CADDY_DIR}/origin.key"
      ;;
  esac
  # flush_interval -1: 关闭响应缓冲, XHTTP 下载流和终端输出才不卡
  # Caddy 反代默认透传 Host, 并自动处理 WebSocket 升级
  cat > "$CADDYFILE" <<EOF
# ${MARKER} (由 install-webssh-vless-caddy-all.sh 生成, 手动修改会在重部署时被覆盖)
{
${email_line}
${global_extra}
}

${DOMAIN}:${TLS_PORT} {
${tls_line}
    @xhttp path ${XHTTP_PATH}*
    handle @xhttp {
        reverse_proxy 127.0.0.1:${XRAY_PORT} {
            flush_interval -1
        }
    }
    handle {
        reverse_proxy 127.0.0.1:${WEBSSH_PORT} {
            flush_interval -1
        }
    }
}
EOF
  chmod 644 "$CADDYFILE"
  "$CADDY_BIN" fmt --overwrite "$CADDYFILE" >/dev/null 2>&1 || true
  chmod 644 "$CADDYFILE"

  local vout
  if ! vout="$("$CADDY_BIN" validate --config "$CADDYFILE" --adapter caddyfile 2>&1)"; then
    echo "$vout" >&2
    error "Caddyfile 校验失败"
    exit 1
  fi

  install_caddy_service
  svc_enable_restart caddy
  sleep 2
  success "Caddy 已配置并设置开机自启 (证书方式 ${CERT_MODE}, TLS 端口 ${TLS_PORT})"
  [[ "$CERT_MODE" == "origin" ]] || info "首次申请证书需要一点时间, 若页面暂时打不开, 看日志: journalctl -u caddy -f (Alpine: tail -f /var/log/messages)"
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${TLS_PORT}/tcp" >/dev/null 2>&1 || true
    if [[ "$CERT_MODE" == "http01" ]]; then
      ufw allow "80/tcp" >/dev/null 2>&1 || true
      info "已在 UFW 放行 80/tcp 和 ${TLS_PORT}/tcp"
    else
      info "已在 UFW 放行 ${TLS_PORT}/tcp"
    fi
  fi
  return 0
}

save_state() {
  mkdir -p "$CONFIG_DIR"
  cat > "$STATE_FILE" <<EOF
DOMAIN="${DOMAIN}"
TLS_PORT="${TLS_PORT}"
WEBSSH_PORT="${WEBSSH_PORT}"
XRAY_PORT="${XRAY_PORT}"
XRAY_UUID="${XRAY_UUID}"
XHTTP_PATH="${XHTTP_PATH}"
XHTTP_MODE="${XHTTP_MODE}"
XRAY_CONFIG="${XRAY_CONFIG}"
ACME_EMAIL="${ACME_EMAIL}"
CERT_MODE="${CERT_MODE}"
CERT_FILE="${CERT_FILE}"
KEY_FILE="${KEY_FILE}"
CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN}"
EOF
  chmod 600 "$STATE_FILE"   # 里面有节点 UUID 和 Cloudflare Token
}

# ------------------------------------------------------------
# 输出信息
# ------------------------------------------------------------
print_info() {
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
  fi
  [[ -n "${DOMAIN:-}" ]] || { error "未找到部署信息, 请先执行 install"; exit 1; }

  local enc_path link
  enc_path="${XHTTP_PATH//\//%2F}"
  link="vless://${XRAY_UUID}@${DOMAIN}:${TLS_PORT}?encryption=none&security=tls&sni=${DOMAIN}&fp=chrome&alpn=h2&type=xhttp&host=${DOMAIN}&path=${enc_path}&mode=${XHTTP_MODE}#webssh-vless-xhttp"

  echo
  echo "============================================================"
  echo -e "${GREEN} 部署完成${NC}"
  echo "============================================================"
  echo
  echo "WebSSH 终端: https://${DOMAIN}:${TLS_PORT}/"
  echo
  echo "VLESS 节点:"
  echo "  地址   ${DOMAIN}"
  echo "  端口   ${TLS_PORT}"
  echo "  UUID   ${XRAY_UUID}"
  echo "  传输   xhttp"
  echo "  路径   ${XHTTP_PATH}"
  echo "  Host   ${DOMAIN}"
  echo "  模式   ${XHTTP_MODE}"
  echo "  TLS    开启 (SNI ${DOMAIN}, ALPN h2)"
  echo
  echo "分享链接:"
  echo "  ${link}"
  echo
  echo -e "${YELLOW}最后一步: ${NC}Cloudflare 后台 SSL/TLS -> Overview -> 加密模式改为 Full (strict)"
  echo -e "${YELLOW}证书: ${NC}方式 ${CERT_MODE:-dns01}; http01 需 80 端口一直开着续期, dns01/origin 不用开 80"
  echo -e "${YELLOW}客户端要求: ${NC}需使用支持 XHTTP 的客户端/内核 (Xray v24.9.16+, 如较新的 v2rayN / v2rayNG / Shadowrocket 等)"
  echo -e "${YELLOW}安全提示: ${NC}安全组/防火墙只放行 ${TLS_PORT}; webssh 端口 ${WEBSSH_PORT} 若用改版二进制已只监听本机, 上游原版则监听 0.0.0.0 必须挡住"
  echo "============================================================"
}

# ------------------------------------------------------------
# 卸载 / 状态 / 重启
# ------------------------------------------------------------
uninstall() {
  warn "将卸载 webssh, 并移除本脚本添加的 Caddy 配置与 xray 入站 (不卸载 caddy/xray 本身, 不删除已申请的证书)"
  local ans=""
  read -r -p "确认? [y/N]: " ans || true
  [[ "$ans" =~ ^[Yy]$ ]] || exit 0

  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    if [[ -n "${XRAY_CONFIG:-}" && -f "$XRAY_CONFIG" ]]; then
      local tmp; tmp="$(mktemp)"
      cp -a "$XRAY_CONFIG" "${XRAY_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
      jq --argjson port "${XRAY_PORT}" '.inbounds |= map(select(.port != $port))' "$XRAY_CONFIG" > "$tmp"
      cat "$tmp" > "$XRAY_CONFIG"; rm -f "$tmp"
      svc_restart xray || true
    fi
  fi

  # Caddy: 停服务, 删本脚本的配置, 有备份则恢复
  if have_systemd; then
    systemctl disable --now caddy 2>/dev/null || true
    rm -f /etc/systemd/system/caddy.service
    systemctl daemon-reload
  else
    rc-service caddy stop 2>/dev/null || true
    rc-update del caddy default 2>/dev/null || true
    rm -f /etc/init.d/caddy
  fi
  rm -f "$CADDYFILE" "$CADDY_ENV_FILE"
  local latest_bak=""
  latest_bak="$(ls -t "${CADDYFILE}.bak."* 2>/dev/null | head -n1 || true)"
  if [[ -n "$latest_bak" ]]; then
    mv "$latest_bak" "$CADDYFILE"
    info "已恢复原有 Caddyfile (如需启用原站点, 自行启动 caddy 服务)"
  fi

  if have_systemd; then
    systemctl disable --now webssh 2>/dev/null || true
    rm -f /etc/systemd/system/webssh.service
    systemctl daemon-reload
  else
    rc-service webssh stop 2>/dev/null || true
    rc-update del webssh default 2>/dev/null || true
    rm -f /etc/init.d/webssh
  fi

  rm -f "$BINARY"
  rm -rf "$CONFIG_DIR"
  success "已卸载 (caddy 二进制 ${CADDY_BIN} 与证书目录 ${CADDY_DATA_DIR} 保留, 不需要可手动删除)"
}

status() {
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
  fi
  local s
  for s in webssh caddy xray; do
    echo "--- ${s} ---"
    if have_systemd; then
      systemctl status "$s" --no-pager -l 2>&1 | head -n 8 || true
    else
      rc-service "$s" status 2>&1 || true
    fi
  done
  echo
  ss -tlnp 2>/dev/null | grep -E ":(${TLS_PORT}|${WEBSSH_PORT}|${XRAY_PORT}) " || true
}

restart() {
  svc_restart webssh; svc_restart xray; svc_restart caddy
  success "webssh / xray / caddy 已重启"
}

# ------------------------------------------------------------
# 主程序
# ------------------------------------------------------------
main() {
  case "${1:-install}" in
    install)
      detect_os
      install_deps
      detect_arch
      choose_cert_mode
      precheck_ports
      install_webssh
      install_webssh_service
      collect_domain
      install_xray
      prepare_node_params
      configure_xray
      collect_cert_inputs
      install_caddy
      configure_caddy
      open_firewall
      save_state
      print_info
      ;;
    info)      detect_os; print_info ;;
    status)    status ;;
    restart)   restart ;;
    uninstall) detect_os; uninstall ;;
    *)
      echo "用法: $0 {install|info|status|restart|uninstall}"
      ;;
  esac
}

main "$@"
