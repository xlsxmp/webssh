#!/usr/bin/env bash
# ============================================================
# WebSSH + VLESS(XHTTP) 代理节点 一键部署脚本
#
# 支持：Debian / Ubuntu / Alpine
#
# 最终效果（同一个域名、同一个 Cloudflare HTTPS 端口）：
#   https://域名:端口/              -> Jrohy/webssh 网页终端
#   https://域名:端口/<xhttp路径>   -> xray VLESS + XHTTP 节点
#
# 架构：
#   客户端 -> Cloudflare(代理) -> nginx(TLS, Origin CA 证书)
#                                   ├─ /            -> 127.0.0.1:WEBSSH_PORT
#                                   └─ /<xhttp路径> -> 127.0.0.1:XRAY_PORT
#
# 前提：
#   1. 域名已在 Cloudflare 开启代理（橙色云朵）
#   2. 已在 Cloudflare 后台 SSL/TLS -> Origin Server 生成 Origin Certificate（RSA/ECC 均可）
#   3. 使用 Cloudflare 支持的 HTTPS 端口：443/2053/2083/2087/2096/8443
#   4. 安装完成后，把 Cloudflare 加密模式改为 Full (strict)
#   5. xray 版本需支持 XHTTP（v24.9.16 及以上）；客户端同样需要支持 XHTTP
#
# 关于 XHTTP 模式：
#   经 Cloudflare CDN 时推荐 packet-up（默认）。stream-up / stream-one 依赖
#   请求体流式上传，经 CDN 往往不稳定。
#
# webssh 二进制：使用改版（支持 -host 指定监听地址），默认只监听 127.0.0.1，
#   从 https://github.com/xlsxmp/webssh 下载对应架构的 zip；
#   也可用 WEBSSH_BIN_SRC 指定本地二进制（或 zip）跳过下载。
#
# 用法：
#   bash install-webssh-vless.sh install
#   bash install-webssh-vless.sh info        # 重新显示节点信息
#   bash install-webssh-vless.sh status
#   bash install-webssh-vless.sh restart
#   bash install-webssh-vless.sh uninstall   # 卸载 webssh 及本脚本添加的 nginx/xray 配置
#
# 可用环境变量（都可选）：
#   WEBSSH_DOMAIN   域名（不填则交互输入）
#   WEBSSH_TLS_PORT nginx 对外 TLS 端口，默认 2083
#   WEBSSH_PORT     webssh 本地端口，默认 5032
#   WEBSSH_HOST     webssh 监听地址，默认 127.0.0.1（只走 nginx 反代）
#   WEBSSH_BIN_SRC  本地 webssh 改版二进制路径（或 zip），填了就不下载
#   WEBSSH_AUTH     webssh 登录保护，格式 用户名:密码（不填则不开启）
#   XRAY_PORT       xray XHTTP 入站本地端口，默认 8082
#   XRAY_UUID       节点 UUID，不填自动生成（已有 UUID 想复用就填这里）
#   XHTTP_PATH      XHTTP 路径，不填自动生成，形如 /xxxxxxxx-xh
#   XHTTP_MODE      XHTTP 模式，默认 packet-up（可选 auto/packet-up/stream-up/stream-one）
#   XRAY_CONFIG     xray 配置文件路径，不填自动探测
# ============================================================

set -euo pipefail

WEBSSH_DOWNLOAD_BASE="https://github.com/xlsxmp/webssh/raw/refs/heads/master"
BINARY="/usr/local/bin/webssh"
CONFIG_DIR="/etc/webssh"
STATE_FILE="${CONFIG_DIR}/deploy.env"

WEBSSH_PORT="${WEBSSH_PORT:-5032}"
WEBSSH_HOST="${WEBSSH_HOST:-127.0.0.1}"
WEBSSH_BIN_SRC="${WEBSSH_BIN_SRC:-}"
WEBSSH_AUTH="${WEBSSH_AUTH:-}"
DOMAIN="${WEBSSH_DOMAIN:-}"
TLS_PORT="${WEBSSH_TLS_PORT:-2083}"
XRAY_PORT="${XRAY_PORT:-8082}"
XRAY_UUID="${XRAY_UUID:-}"
XHTTP_PATH="${XHTTP_PATH:-}"
XHTTP_MODE="${XHTTP_MODE:-packet-up}"
XRAY_CONFIG="${XRAY_CONFIG:-}"

CERT_DIR="/etc/nginx/ssl"
CERT_PATH="${CERT_DIR}/origin.pem"
KEY_PATH="${CERT_DIR}/origin.key"

RED='\033[31m'; GREEN='\033[32m'; YELLOW='\033[33m'; BLUE='\033[34m'; NC='\033[0m'
info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; }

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
  . /etc/os-release
  OS="${ID}"
  case "$OS" in
    debian|ubuntu) PKG="apt"; NGINX_CONF_DIR="/etc/nginx/conf.d" ;;
    alpine)        PKG="apk"; NGINX_CONF_DIR="/etc/nginx/http.d" ;;
    *) error "暂不支持系统：$OS"; exit 1 ;;
  esac
  info "系统：${OS} ${VERSION_ID:-}"
}

install_deps() {
  info "安装依赖..."
  if [[ "$PKG" == "apt" ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl wget ca-certificates tar gzip unzip openssl jq nginx
  else
    apk add --no-cache curl wget ca-certificates tar gzip unzip openssl jq nginx
  fi
  update-ca-certificates >/dev/null 2>&1 || true
}

# ------------------------------------------------------------
# webssh
# ------------------------------------------------------------
detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) error "不支持的 CPU 架构：$(uname -m)（webssh 改版仅提供 amd64 / arm64）"; exit 1 ;;
  esac
}

# 从 zip 里取出 webssh 二进制到 $2（zip 路径 $1）
extract_webssh_zip() {
  local zip="$1" dest="$2" tmp found
  tmp="$(mktemp -d)"
  unzip -o -q "$zip" -d "$tmp" || { rm -rf "$tmp"; error "解压失败：$zip"; exit 1; }
  found="$(find "$tmp" -type f -name "webssh_linux_${ARCH}" | head -n1)"
  [[ -n "$found" ]] || found="$(find "$tmp" -type f -name "webssh" | head -n1)"
  [[ -n "$found" ]] || found="$(find "$tmp" -type f ! -name "*.txt" ! -name "*.patch" ! -name "*.md" | head -n1)"
  if [[ -z "$found" ]]; then
    rm -rf "$tmp"
    error "zip 里没找到 webssh 二进制：$zip"
    exit 1
  fi
  cp -f "$found" "$dest"
  rm -rf "$tmp"
}

install_webssh() {
  info "安装 webssh（改版，监听 ${WEBSSH_HOST}）..."
  local tmp bin
  tmp="$(mktemp -d)"
  bin="${tmp}/webssh"

  if [[ -n "$WEBSSH_BIN_SRC" ]]; then
    [[ -f "$WEBSSH_BIN_SRC" ]] || { rm -rf "$tmp"; error "本地二进制不存在：$WEBSSH_BIN_SRC"; exit 1; }
    info "使用本地二进制：${WEBSSH_BIN_SRC}"
    case "$WEBSSH_BIN_SRC" in
      *.zip) extract_webssh_zip "$WEBSSH_BIN_SRC" "$bin" ;;
      *)     cp -f "$WEBSSH_BIN_SRC" "$bin" ;;
    esac
  else
    local url="${WEBSSH_DOWNLOAD_BASE}/webssh_linux_${ARCH}.zip"
    info "下载：${url}"
    curl -fL --progress-bar "$url" -o "${tmp}/webssh.zip" \
      || { rm -rf "$tmp"; error "下载失败：$url"; exit 1; }
    extract_webssh_zip "${tmp}/webssh.zip" "$bin"
  fi

  [[ -s "$bin" ]] || { rm -rf "$tmp"; error "webssh 二进制为空"; exit 1; }
  chmod +x "$bin"
  # 必须是支持 -host 的改版，否则会监听 0.0.0.0 暴露公网，直接拒绝
  if ! "$bin" -help 2>&1 | grep -q -- '-host'; then
    rm -rf "$tmp"
    error "该 webssh 二进制不支持 -host（不是改版），为避免监听公网已中止"
    exit 1
  fi

  install -m 0755 "$bin" "$BINARY"
  rm -rf "$tmp"
  success "webssh 二进制安装完成"
}

install_webssh_service() {
  local args="-host ${WEBSSH_HOST} -p ${WEBSSH_PORT}"
  [[ -n "$WEBSSH_AUTH" ]] && args="${args} -a ${WEBSSH_AUTH}"

  mkdir -p "$CONFIG_DIR"

  # 对外由 nginx 提供；webssh 只监听 ${WEBSSH_HOST}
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
  success "webssh 服务已启动并设置开机自启（监听 ${WEBSSH_HOST}:${WEBSSH_PORT}）"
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
    info "检测到已安装 xray：$(command -v xray)"
  else
    info "未检测到 xray，开始安装..."
    if [[ "$PKG" == "apk" ]]; then
      apk add --no-cache xray
    else
      bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
    fi
  fi

  find_xray_config
  if [[ -z "$XRAY_CONFIG" ]]; then
    # 全新安装：按各自惯例的默认路径新建
    if [[ "$PKG" == "apk" ]]; then XRAY_CONFIG="/etc/xray/config.json"
    else XRAY_CONFIG="/usr/local/etc/xray/config.json"; fi
    mkdir -p "$(dirname "$XRAY_CONFIG")"
    echo '{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"protocol":"freedom","settings":{}}]}' > "$XRAY_CONFIG"
    info "新建 xray 配置：${XRAY_CONFIG}"
  else
    info "使用已有 xray 配置：${XRAY_CONFIG}"
  fi
}

prepare_node_params() {
  # 若之前部署过，复用旧的 UUID / 路径，保证重复运行不改变节点信息。
  # 只读这两项（在子 shell 里 source），不会覆盖刚输入的域名等变量。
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
  if [[ -z "$XHTTP_PATH" ]]; then
    # 不用 tr|head 管道：pipefail 下会因 SIGPIPE(141) 使脚本静默退出
    XHTTP_PATH="/$(openssl rand -hex 12)"
  fi
  if [[ "$XHTTP_PATH" != /* ]]; then
    XHTTP_PATH="/${XHTTP_PATH}"
  fi

  case "$XHTTP_MODE" in
    auto|packet-up|stream-up|stream-one) ;;
    *) error "XHTTP_MODE 无效：${XHTTP_MODE}（可选 auto/packet-up/stream-up/stream-one）"; exit 1 ;;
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
  # 只追加/更新本脚本负责的那个入站（按端口识别），不动已有的其他入站；
  # 已有配置若没有出站，补一个 freedom，否则节点连上也出不去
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
    warn "xray 配置自检未通过：可能是 xray 版本过旧（XHTTP 需要 v24.9.16 及以上），或当前版本不支持该自检命令。"
    warn "当前版本：$(xray version 2>/dev/null | head -n1 || echo 未知)；配置文件：${XRAY_CONFIG}"
  fi

  svc_enable_restart xray
  success "xray 已加入 VLESS+XHTTP 入站（127.0.0.1:${XRAY_PORT}，路径 ${XHTTP_PATH}，模式 ${XHTTP_MODE}）"
}

# ------------------------------------------------------------
# 域名 & 证书 & nginx
# ------------------------------------------------------------
collect_domain() {
  if [[ -z "$DOMAIN" ]]; then
    read -rp "请输入域名（已在 Cloudflare 代理，如 webssh.example.com）: " DOMAIN
  fi
  [[ -n "$DOMAIN" ]] || { error "域名不能为空"; exit 1; }

  case "$TLS_PORT" in
    443|2053|2083|2087|2096|8443) ;;
    *) warn "端口 ${TLS_PORT} 不在 Cloudflare 支持的 HTTPS 端口列表（443/2053/2083/2087/2096/8443）中，可能无法被代理" ;;
  esac
  info "域名：${DOMAIN}，TLS 端口：${TLS_PORT}"
}

collect_cert() {
  mkdir -p "$CERT_DIR"

  if [[ ! -s "$CERT_PATH" ]]; then
    echo "请粘贴 Cloudflare Origin Certificate（含 BEGIN/END 行），粘贴完成后按 Ctrl+D："
    cat > "$CERT_PATH"
  else
    info "检测到已有证书，跳过粘贴：${CERT_PATH}"
  fi

  if [[ ! -s "$KEY_PATH" ]]; then
    echo "请粘贴 Private Key（含 BEGIN/END 行），粘贴完成后按 Ctrl+D："
    cat > "$KEY_PATH"
  else
    info "检测到已有私钥，跳过粘贴：${KEY_PATH}"
  fi
  chmod 600 "$KEY_PATH"

  if ! openssl x509 -in "$CERT_PATH" -noout >/dev/null 2>&1; then
    rm -f "$CERT_PATH"
    error "证书文件无效，已删除，请重新运行脚本并粘贴正确的证书"
    exit 1
  fi
  if ! openssl pkey -in "$KEY_PATH" -noout >/dev/null 2>&1; then
    rm -f "$KEY_PATH"
    error "私钥文件无效，已删除，请重新运行脚本并粘贴正确的私钥"
    exit 1
  fi
  success "证书与私钥校验通过"
}

configure_nginx() {
  mkdir -p "$NGINX_CONF_DIR"

  # 删除默认站点：它们监听 80，而 80 往往已被 xray 等占用
  rm -f "${NGINX_CONF_DIR}/default.conf" /etc/nginx/sites-enabled/default

  cat > "${NGINX_CONF_DIR}/webssh.conf" <<EOF
server {
    listen ${TLS_PORT} ssl;
    listen [::]:${TLS_PORT} ssl;
    server_name ${DOMAIN};

    ssl_certificate     ${CERT_PATH};
    ssl_certificate_key ${KEY_PATH};

    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
    ssl_prefer_server_ciphers on;

    # VLESS + XHTTP 节点（普通 HTTP 反代，关闭缓冲才能支持流式/长轮询）
    location ${XHTTP_PATH} {
        proxy_pass http://127.0.0.1:${XRAY_PORT};
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;

        proxy_buffering off;
        proxy_request_buffering off;
        client_max_body_size 0;
        client_body_timeout 5m;
        proxy_read_timeout 5m;
        proxy_send_timeout 5m;
    }

    # webssh 网页终端（终端本身走 WebSocket，所以保留 Upgrade）
    location / {
        proxy_pass http://127.0.0.1:${WEBSSH_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
EOF

  nginx -t
  svc_enable_restart nginx
  success "nginx 已配置并设置开机自启（监听 ${TLS_PORT}）"
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${TLS_PORT}/tcp" >/dev/null 2>&1 || true
    info "已在 UFW 放行 ${TLS_PORT}/tcp"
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
EOF
  chmod 600 "$STATE_FILE"
}

# ------------------------------------------------------------
# 输出信息
# ------------------------------------------------------------
print_info() {
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
  fi
  [[ -n "${DOMAIN:-}" ]] || { error "未找到部署信息，请先执行 install"; exit 1; }

  local enc_path link
  enc_path="${XHTTP_PATH//\//%2F}"
  link="vless://${XRAY_UUID}@${DOMAIN}:${TLS_PORT}?encryption=none&security=tls&sni=${DOMAIN}&fp=chrome&alpn=h2&type=xhttp&host=${DOMAIN}&path=${enc_path}&mode=${XHTTP_MODE}#webssh-vless-xhttp"

  echo
  echo "============================================================"
  echo -e "${GREEN} 部署完成${NC}"
  echo "============================================================"
  echo
  echo "WebSSH 终端：https://${DOMAIN}:${TLS_PORT}/"
  echo
  echo "VLESS 节点："
  echo "  地址   ${DOMAIN}"
  echo "  端口   ${TLS_PORT}"
  echo "  UUID   ${XRAY_UUID}"
  echo "  传输   xhttp"
  echo "  路径   ${XHTTP_PATH}"
  echo "  Host   ${DOMAIN}"
  echo "  模式   ${XHTTP_MODE}"
  echo "  TLS    开启（SNI ${DOMAIN}，ALPN h2）"
  echo
  echo "分享链接："
  echo "  ${link}"
  echo
  echo -e "${YELLOW}最后一步：${NC}Cloudflare 后台 SSL/TLS -> Overview -> 加密模式改为 Full (strict)"
  echo -e "${YELLOW}客户端要求：${NC}需使用支持 XHTTP 的客户端/内核（Xray v24.9.16+，如较新的 v2rayN / v2rayNG / Shadowrocket 等）"
  echo -e "${YELLOW}安全提示：${NC}安全组/防火墙只放行 ${TLS_PORT}；webssh 只监听 ${WEBSSH_HOST}:${WEBSSH_PORT}，公网直连不了"
  echo "============================================================"
}

# ------------------------------------------------------------
# 卸载 / 状态 / 重启
# ------------------------------------------------------------
uninstall() {
  warn "将卸载 webssh，并移除本脚本添加的 nginx 站点配置与 xray 入站（不卸载 nginx/xray 本身，不删除证书）"
  read -r -p "确认？[y/N]: " ans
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

  rm -f "${NGINX_CONF_DIR:-/etc/nginx/http.d}/webssh.conf" /etc/nginx/conf.d/webssh.conf /etc/nginx/http.d/webssh.conf
  svc_restart nginx || true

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
  success "已卸载"
}

status() {
  local s
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
  fi
  for s in webssh nginx xray; do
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
  svc_restart webssh; svc_restart xray; svc_restart nginx
  success "webssh / xray / nginx 已重启"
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
      install_webssh
      install_webssh_service
      collect_domain
      install_xray
      prepare_node_params
      configure_xray
      collect_cert
      configure_nginx
      open_firewall
      save_state
      print_info
      ;;
    info)      detect_os; print_info ;;
    status)    status ;;
    restart)   restart ;;
    uninstall) detect_os; uninstall ;;
    *)
      echo "用法：$0 {install|info|status|restart|uninstall}"
      ;;
  esac
}

main "$@"
