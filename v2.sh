#!/usr/bin/env bash
# ============================================================
# Jrohy WebSSH + Cloudflare TLS 反向代理 一键部署脚本
#
# 支持：Debian / Ubuntu / Alpine
#
# 功能：
#   1. 安装 Jrohy/webssh（按 GitHub release 实际资产名下载裸二进制）
#   2. 安装 nginx，用 Cloudflare Origin CA 证书在自定义端口终止 TLS
#   3. nginx 反代到本机 webssh，支持 WebSocket
#   4. webssh、nginx 均设置开机自启（兼容 systemd / OpenRC）
#
# 使用前提：
#   - 域名已经在 Cloudflare 上做了代理（橙色云朵）
#   - 已经在 Cloudflare 后台 SSL/TLS -> Origin Server 生成了一张
#     Origin Certificate（证书 + 私钥）
#   - 打算使用 Cloudflare 支持的 HTTPS 端口之一：
#     443 / 2053 / 2083 / 2087 / 2096 / 8443
#
# 用法：
#   # 交互式（会提示输入域名，粘贴证书/私钥）
#   bash install-webssh-cloudflare.sh install
#
#   # 或者提前用环境变量指定，减少交互
#   WEBSSH_DOMAIN=webssh.example.com \
#   WEBSSH_TLS_PORT=2083 \
#   bash install-webssh-cloudflare.sh install
#
#   # 证书/私钥也可以提前放好文件，脚本会自动跳过粘贴步骤：
#   #   /etc/nginx/ssl/origin.pem
#   #   /etc/nginx/ssl/origin.key
#
#   bash install-webssh-cloudflare.sh uninstall   # 卸载 webssh（不动 nginx）
#   bash install-webssh-cloudflare.sh status      # 查看 webssh / nginx 状态
#   bash install-webssh-cloudflare.sh restart     # 重启 webssh / nginx
# ============================================================

set -euo pipefail

REPO="Jrohy/webssh"
INSTALL_DIR="/usr/local/bin"
BINARY="${INSTALL_DIR}/webssh"
CONFIG_DIR="/etc/webssh"
WEBSSH_PORT="${WEBSSH_PORT:-5032}"

DOMAIN="${WEBSSH_DOMAIN:-}"
TLS_PORT="${WEBSSH_TLS_PORT:-2083}"
CERT_DIR="/etc/nginx/ssl"
CERT_PATH="${CERT_DIR}/origin.pem"
KEY_PATH="${CERT_DIR}/origin.key"

RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
BLUE='\033[34m'
NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; }

[[ $EUID -eq 0 ]] || {
    error "请使用 root 运行此脚本"
    exit 1
}

# ------------------------------------------------------------
# 检测系统
# ------------------------------------------------------------

detect_os() {
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        OS="${ID}"
        VERSION_ID="${VERSION_ID:-}"
    else
        error "无法识别操作系统"
        exit 1
    fi

    case "$OS" in
        debian|ubuntu)
            PKG="apt"
            NGINX_CONF_DIR="/etc/nginx/conf.d"
            ;;
        alpine)
            PKG="apk"
            NGINX_CONF_DIR="/etc/nginx/http.d"
            ;;
        *)
            error "暂不支持系统：$OS"
            exit 1
            ;;
    esac

    info "系统：${OS} ${VERSION_ID}"
}

# ------------------------------------------------------------
# 安装依赖 & nginx
# ------------------------------------------------------------

install_deps() {
    info "安装依赖..."

    if [[ "$PKG" == "apt" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq \
            curl wget ca-certificates tar gzip openssh-client openssl nginx

    elif [[ "$PKG" == "apk" ]]; then
        apk add --no-cache \
            curl wget ca-certificates tar gzip openssh-client openssl nginx
    fi

    update-ca-certificates >/dev/null 2>&1 || true
}

# ------------------------------------------------------------
# 获取 GitHub 最新版本 & CPU 架构
# ------------------------------------------------------------

get_latest_version() {
    info "获取 WebSSH 最新版本..."

    VERSION="$(
        curl -fsSL \
        "https://api.github.com/repos/${REPO}/releases/latest" |
        sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' |
        head -n1
    )"

    if [[ -z "${VERSION}" ]]; then
        error "无法获取最新版本"
        exit 1
    fi

    info "最新版本：${VERSION}"
}

detect_arch() {
    MACHINE="$(uname -m)"

    case "$MACHINE" in
        x86_64|amd64) ARCH="amd64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *)
            error "不支持的 CPU 架构：${MACHINE}（上游仅提供 amd64 / arm64 二进制）"
            exit 1
            ;;
    esac

    info "CPU 架构：${MACHINE} -> ${ARCH}"
}

# ------------------------------------------------------------
# 下载 WebSSH（release 资产是裸二进制，非 tar.gz）
# ------------------------------------------------------------

download_webssh() {

    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT

    RELEASE_JSON="${TMP_DIR}/release.json"

    curl -fsSL \
        "https://api.github.com/repos/${REPO}/releases/latest" \
        -o "$RELEASE_JSON"

    ASSET_NAME="webssh_linux_${ARCH}"

    DOWNLOAD_URL="$(
        { grep -oE '"browser_download_url": *"[^"]+"' "$RELEASE_JSON" |
          sed 's/^"browser_download_url": *"//;s/"$//' |
          grep -E "/${ASSET_NAME}\$" || true; } |
        head -n1
    )"

    if [[ -z "$DOWNLOAD_URL" ]]; then
        error "没有找到适合 ${ASSET_NAME} 的 release 资产"
        error "可以手动检查：https://github.com/${REPO}/releases"
        exit 1
    fi

    info "下载：${DOWNLOAD_URL}"

    curl -fL --progress-bar "$DOWNLOAD_URL" -o "${TMP_DIR}/webssh"

    if [[ ! -s "${TMP_DIR}/webssh" ]]; then
        error "下载失败或文件为空"
        exit 1
    fi

    install -m 0755 "${TMP_DIR}/webssh" "$BINARY"

    success "WebSSH 安装完成"

    "$BINARY" --help >/dev/null 2>&1 || true
}

# ------------------------------------------------------------
# webssh 配置 & 服务
# ------------------------------------------------------------

create_webssh_config() {
    mkdir -p "$CONFIG_DIR"

    cat > "${CONFIG_DIR}/webssh.env" <<EOF
# Jrohy WebSSH configuration
WEBSSH_PORT=${WEBSSH_PORT}
EOF

    chmod 600 "${CONFIG_DIR}/webssh.env"
}

install_webssh_service() {

    if command -v systemctl >/dev/null 2>&1; then

        cat > /etc/systemd/system/webssh.service <<EOF
[Unit]
Description=Jrohy WebSSH
After=network.target

[Service]
Type=simple
ExecStart=${BINARY} -p ${WEBSSH_PORT}
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=false

[Install]
WantedBy=multi-user.target
EOF

        systemctl daemon-reload
        systemctl enable webssh
        systemctl restart webssh

        sleep 2

        if systemctl is-active --quiet webssh; then
            success "webssh 服务启动成功（systemd，已设置开机自启）"
        else
            error "webssh 启动失败"
            systemctl status webssh --no-pager -l || true
            exit 1
        fi

    elif [[ -d /etc/init.d ]]; then

        cat > /etc/init.d/webssh <<EOF
#!/sbin/openrc-run

name="webssh"
description="Jrohy WebSSH"
command="${BINARY}"
command_args="-p ${WEBSSH_PORT}"
command_background="yes"
pidfile="/run/webssh.pid"

depend() {
    need net
}
EOF

        chmod +x /etc/init.d/webssh
        rc-update add webssh default
        rc-service webssh restart

        sleep 2

        if rc-service webssh status >/dev/null 2>&1; then
            success "webssh 服务启动成功（OpenRC，已设置开机自启）"
        else
            warn "请检查：rc-service webssh status"
        fi

    else
        error "既没有 systemd 也没有 OpenRC，无法创建服务"
        exit 1
    fi
}

# ------------------------------------------------------------
# 域名 & 证书
# ------------------------------------------------------------

collect_domain() {
    if [[ -z "$DOMAIN" ]]; then
        read -rp "请输入用于 HTTPS 访问的域名（已在 Cloudflare 代理，如 webssh.example.com）: " DOMAIN
    fi

    if [[ -z "$DOMAIN" ]]; then
        error "域名不能为空"
        exit 1
    fi

    info "域名：${DOMAIN}，TLS 端口：${TLS_PORT}"

    case "$TLS_PORT" in
        443|2053|2083|2087|2096|8443) ;;
        *)
            warn "端口 ${TLS_PORT} 不在 Cloudflare 支持的 HTTPS 端口列表中"
            warn "(443 / 2053 / 2083 / 2087 / 2096 / 8443)，Cloudflare 可能无法正常代理"
            ;;
    esac
}

collect_cert() {
    mkdir -p "$CERT_DIR"

    if [[ ! -s "$CERT_PATH" ]]; then
        info "未检测到证书文件：${CERT_PATH}"
        echo "请粘贴 Cloudflare Origin Certificate 内容（含 BEGIN/END 行），粘贴完成后按 Ctrl+D："
        cat > "$CERT_PATH"
    else
        info "检测到已有证书文件，跳过粘贴：${CERT_PATH}"
    fi

    if [[ ! -s "$KEY_PATH" ]]; then
        info "未检测到私钥文件：${KEY_PATH}"
        echo "请粘贴 Private Key 内容（含 BEGIN/END 行），粘贴完成后按 Ctrl+D："
        cat > "$KEY_PATH"
        chmod 600 "$KEY_PATH"
    else
        info "检测到已有私钥文件，跳过粘贴：${KEY_PATH}"
    fi

    if ! openssl x509 -in "$CERT_PATH" -noout -subject >/dev/null 2>&1; then
        error "证书文件无效：${CERT_PATH}"
        exit 1
    fi

    if ! openssl rsa -in "$KEY_PATH" -check -noout >/dev/null 2>&1; then
        error "私钥文件无效：${KEY_PATH}"
        exit 1
    fi

    chmod 600 "$KEY_PATH"
    success "证书与私钥校验通过"
}

# ------------------------------------------------------------
# nginx 反代配置
# ------------------------------------------------------------

configure_nginx() {

    mkdir -p "$NGINX_CONF_DIR"

    # 删除 nginx 自带的默认站点（监听 80），避免和其他服务（如已有的
    # 代理软件）抢占 80 端口；我们只需要 TLS_PORT，不需要 80。
    rm -f "${NGINX_CONF_DIR}/default.conf"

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

    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable nginx
        systemctl restart nginx
    else
        rc-update add nginx default
        rc-service nginx restart
    fi

    success "nginx 反向代理配置完成，监听 ${TLS_PORT}（已设置开机自启）"
}

# ------------------------------------------------------------
# 防火墙提示
# ------------------------------------------------------------

firewall_info() {
    if command -v ufw >/dev/null 2>&1; then
        if ufw status 2>/dev/null | grep -q "Status: active"; then
            warn "检测到 UFW 已启用，正在放行 ${TLS_PORT}/tcp"
            ufw allow "${TLS_PORT}/tcp" || true
        fi
    fi
}

# ------------------------------------------------------------
# 完成信息
# ------------------------------------------------------------

print_summary() {
    echo
    echo "============================================================"
    echo -e "${GREEN} 部署完成${NC}"
    echo "============================================================"
    echo
    echo "访问地址：https://${DOMAIN}:${TLS_PORT}/"
    echo
    echo "别忘了最后一步：去 Cloudflare 后台"
    echo "  SSL/TLS -> Overview -> 加密模式改为 Full (strict)"
    echo
    echo "webssh 监听：127.0.0.1:${WEBSSH_PORT}（本机内部，不对公网开放）"
    echo "nginx  监听：0.0.0.0:${TLS_PORT}（对外，走 Cloudflare 代理）"
    echo
    echo "服务管理："
    echo "  systemctl status webssh   /  rc-service webssh status"
    echo "  systemctl status nginx    /  rc-service nginx status"
    echo "  systemctl restart webssh  /  rc-service webssh restart"
    echo "  systemctl restart nginx   /  rc-service nginx restart"
    echo
    echo "============================================================"
}

# ------------------------------------------------------------
# 卸载 / 状态 / 重启
# ------------------------------------------------------------

uninstall() {
    echo
    warn "即将卸载 Jrohy WebSSH（不会卸载 nginx，也不会删除证书）"
    read -r -p "确认卸载？[y/N]: " ANSWER
    [[ "$ANSWER" =~ ^[Yy]$ ]] || exit 0

    if command -v systemctl >/dev/null 2>&1; then
        systemctl stop webssh 2>/dev/null || true
        systemctl disable webssh 2>/dev/null || true
        rm -f /etc/systemd/system/webssh.service
        systemctl daemon-reload
    fi

    if command -v rc-service >/dev/null 2>&1; then
        rc-service webssh stop 2>/dev/null || true
        rc-update del webssh default 2>/dev/null || true
        rm -f /etc/init.d/webssh
    fi

    rm -f "$BINARY"
    rm -rf "$CONFIG_DIR"

    success "WebSSH 已卸载"
}

status() {
    echo "--- webssh ---"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl status webssh --no-pager -l || true
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service webssh status || true
    fi

    echo
    echo "--- nginx ---"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl status nginx --no-pager -l || true
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service nginx status || true
    fi
}

restart() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl restart webssh
        systemctl restart nginx
    else
        rc-service webssh restart
        rc-service nginx restart
    fi
    success "webssh 与 nginx 已重启"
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
            get_latest_version
            download_webssh
            create_webssh_config
            install_webssh_service

            collect_domain
            collect_cert
            configure_nginx
            firewall_info
            print_summary
            ;;

        uninstall)
            uninstall
            ;;

        status)
            status
            ;;

        restart)
            restart
            ;;

        *)
            echo
            echo "用法："
            echo "  $0 install       安装 webssh + nginx TLS 反代"
            echo "  $0 uninstall     卸载 webssh（不动 nginx/证书）"
            echo "  $0 status        查看服务状态"
            echo "  $0 restart       重启 webssh 与 nginx"
            echo
            ;;
    esac
}

main "$@"
