#!/usr/bin/env bash
# ============================================================
# WebSSH 一键安装脚本（含 nginx + TLS 反代，配合 Cloudflare 使用）
#
# 覆盖内容：
#   1. 安装 Jrohy/webssh（自动识别系统架构，下载官方裸二进制）
#   2. 可选：开启账号密码登录验证
#   3. 安装 nginx，配置 TLS 反代（使用 Cloudflare Origin CA 证书）
#   4. 自动适配 Alpine(openrc) / Debian/Ubuntu(systemd)
#
# 重要：本脚本需要交互式粘贴证书内容，请先下载到本地再执行：
#   wget -O webssh-full-install.sh <脚本地址>
#   bash webssh-full-install.sh install
# 不要用 curl ... | bash 这种管道方式运行，否则粘贴证书那一步无法工作。
#
# 用法：
#   bash webssh-full-install.sh install       完整安装（webssh + nginx + TLS）
#   bash webssh-full-install.sh webssh-only   只装/重装 webssh，不碰 nginx
#   bash webssh-full-install.sh uninstall     卸载 webssh（不卸载 nginx）
#   bash webssh-full-install.sh status        查看 webssh 状态
# ============================================================

set -euo pipefail

REPO="Jrohy/webssh"
INSTALL_DIR="/usr/local/bin"
BINARY="${INSTALL_DIR}/webssh"
CONFIG_DIR="/etc/webssh"
SSL_DIR="/etc/nginx/ssl"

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

detect_arch() {
    MACHINE="$(uname -m)"

    case "$MACHINE" in
        x86_64|amd64)
            ARCH="amd64"
            ;;
        aarch64|arm64)
            ARCH="arm64"
            ;;
        *)
            error "webssh 官方 release 只提供 amd64 / arm64 二进制，当前架构 ${MACHINE} 不支持"
            exit 1
            ;;
    esac

    info "CPU 架构：${MACHINE} -> ${ARCH}"
}

# ------------------------------------------------------------
# 安装依赖
# ------------------------------------------------------------

install_deps() {
    info "安装依赖..."

    if [[ "$PKG" == "apt" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq \
            curl wget ca-certificates tar gzip openssh-client openssl
    elif [[ "$PKG" == "apk" ]]; then
        apk add --no-cache \
            curl wget ca-certificates tar gzip openssh-client openssl
    fi

    update-ca-certificates >/dev/null 2>&1 || true
}

install_nginx_pkg() {
    if command -v nginx >/dev/null 2>&1; then
        info "nginx 已安装，跳过"
        return
    fi

    info "安装 nginx..."
    if [[ "$PKG" == "apt" ]]; then
        apt-get install -y -qq nginx
    else
        apk add --no-cache nginx nginx-openrc
    fi
}

# ------------------------------------------------------------
# 安装 webssh 本体
# ------------------------------------------------------------

get_latest_version() {
    info "获取 WebSSH 最新版本..."
    VERSION="$(
        curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" |
        sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' |
        head -n1
    )"
    [[ -n "${VERSION}" ]] || { error "无法获取最新版本"; exit 1; }
    info "最新版本：${VERSION}"
}

install_webssh() {
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' RETURN

    RELEASE_JSON="${TMP_DIR}/release.json"
    curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" -o "$RELEASE_JSON"

    # webssh 的 release 资产是裸二进制，命名如 webssh_linux_amd64，
    # 不是 tar.gz 压缩包，直接按资产名精确匹配即可。
    ASSET_NAME="webssh_linux_${ARCH}"

    DOWNLOAD_URL="$(
        { grep -oE '"browser_download_url": *"[^"]+"' "$RELEASE_JSON" |
          sed 's/^"browser_download_url": *"//;s/"$//' |
          grep -E "/${ASSET_NAME}\$" || true; } |
        head -n1
    )"

    if [[ -z "$DOWNLOAD_URL" ]]; then
        error "没有找到适合 ${ASSET_NAME} 的 release 资产"
        echo "https://github.com/${REPO}/releases"
        exit 1
    fi

    info "下载：${DOWNLOAD_URL}"
    curl -fL --progress-bar "$DOWNLOAD_URL" -o "${TMP_DIR}/webssh"

    [[ -s "${TMP_DIR}/webssh" ]] || { error "下载失败或文件为空"; exit 1; }

    install -m 0755 "${TMP_DIR}/webssh" "$BINARY"
    success "WebSSH 二进制安装完成：${BINARY}"
}

# ------------------------------------------------------------
# 交互：webssh 运行参数
# ------------------------------------------------------------

ask_webssh_params() {
    read -rp "$(echo -e "${BLUE}[?]${NC} webssh 内部监听端口 [默认 5032]: ")" WEBSSH_PORT
    WEBSSH_PORT="${WEBSSH_PORT:-5032}"

    read -rp "$(echo -e "${BLUE}[?]${NC} 是否开启账号密码登录验证？[y/N]: ")" ENABLE_AUTH
    if [[ "$ENABLE_AUTH" =~ ^[Yy]$ ]]; then
        read -rp "$(echo -e "${BLUE}[?]${NC} 设置用户名: ")" AUTH_USER
        read -rsp "$(echo -e "${BLUE}[?]${NC} 设置密码: ")" AUTH_PASS
        echo
        [[ -n "$AUTH_USER" && -n "$AUTH_PASS" ]] || { error "用户名密码不能为空"; exit 1; }
    fi
}

create_webssh_config() {
    mkdir -p "$CONFIG_DIR"
    {
        echo "WEBSSH_PORT=${WEBSSH_PORT}"
        [[ -n "${AUTH_USER:-}" ]] && echo "AUTH_INFO=${AUTH_USER}:${AUTH_PASS}"
    } > "${CONFIG_DIR}/webssh.env"
    chmod 600 "${CONFIG_DIR}/webssh.env"
}

webssh_exec_args() {
    local args="-p ${WEBSSH_PORT}"
    [[ -n "${AUTH_USER:-}" ]] && args="${args} -a ${AUTH_USER}:${AUTH_PASS}"
    echo "$args"
}

install_service() {
    local exec_args
    exec_args="$(webssh_exec_args)"

    if command -v systemctl >/dev/null 2>&1; then
        cat > /etc/systemd/system/webssh.service <<EOF
[Unit]
Description=Jrohy WebSSH
After=network.target

[Service]
Type=simple
ExecStart=${BINARY} ${exec_args}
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
        systemctl enable webssh >/dev/null 2>&1
        systemctl restart webssh
        sleep 2
        systemctl is-active --quiet webssh && success "webssh 服务启动成功" || {
            error "webssh 启动失败"; systemctl status webssh --no-pager -l || true; exit 1;
        }
    elif command -v rc-service >/dev/null 2>&1; then
        cat > /etc/init.d/webssh <<EOF
#!/sbin/openrc-run
name="webssh"
description="Jrohy WebSSH"
command="${BINARY}"
command_args="${exec_args}"
command_background="yes"
pidfile="/run/webssh.pid"

depend() {
    need net
}
EOF
        chmod +x /etc/init.d/webssh
        rc-update add webssh default >/dev/null 2>&1
        rc-service webssh restart
        sleep 2
        rc-service webssh status >/dev/null 2>&1 && success "webssh 服务启动成功" || warn "请检查：rc-service webssh status"
    else
        error "系统既没有 systemd 也没有 openrc，无法创建服务"
        exit 1
    fi
}

# ------------------------------------------------------------
# nginx + TLS 反代
# ------------------------------------------------------------

CF_HTTPS_PORTS="443 2053 2083 2087 2096 8443"

ask_nginx_params() {
    read -rp "$(echo -e "${BLUE}[?]${NC} 对外访问的域名 (需已在 Cloudflare 代理，橙色云朵): ")" DOMAIN
    [[ -n "$DOMAIN" ]] || { error "域名不能为空"; exit 1; }

    while true; do
        read -rp "$(echo -e "${BLUE}[?]${NC} 对外 HTTPS 端口 [443/2053/2083/2087/2096/8443，默认 2083]: ")" HTTPS_PORT
        HTTPS_PORT="${HTTPS_PORT:-2083}"
        if [[ " $CF_HTTPS_PORTS " == *" $HTTPS_PORT "* ]]; then
            break
        else
            warn "该端口不在 Cloudflare 支持的 HTTPS 端口列表内，请重新输入"
        fi
    done

    if ss -tlnp 2>/dev/null | grep -q ":${HTTPS_PORT} "; then
        warn "端口 ${HTTPS_PORT} 当前已被占用，nginx 可能无法启动，请自行确认占用进程"
    fi
}

read_multiline() {
    local prompt="$1"
    local content=""
    local line
    echo -e "${BLUE}[?]${NC} ${prompt}"
    echo "    (粘贴完成后，另起一行输入 END 并回车结束)"
    while IFS= read -r line; do
        [[ "$line" == "END" ]] && break
        content+="${line}"$'\n'
    done
    printf '%s' "$content"
}

setup_origin_cert() {
    mkdir -p "$SSL_DIR"

    if [[ -n "${ORIGIN_CERT_PATH:-}" && -n "${ORIGIN_KEY_PATH:-}" ]]; then
        cp "$ORIGIN_CERT_PATH" "${SSL_DIR}/origin.pem"
        cp "$ORIGIN_KEY_PATH" "${SSL_DIR}/origin.key"
    else
        info "请到 Cloudflare 后台: SSL/TLS → Origin Server → Create Certificate 生成证书"
        read_multiline "粘贴 Origin Certificate 内容：" > "${SSL_DIR}/origin.pem"
        read_multiline "粘贴 Private Key 内容：" > "${SSL_DIR}/origin.key"
    fi

    chmod 600 "${SSL_DIR}/origin.key"

    if ! openssl x509 -in "${SSL_DIR}/origin.pem" -noout -subject >/dev/null 2>&1; then
        error "证书内容无效，请检查是否完整粘贴（包含 BEGIN/END 行）"
        exit 1
    fi
    if ! openssl rsa -in "${SSL_DIR}/origin.key" -check -noout >/dev/null 2>&1; then
        error "私钥内容无效，请检查是否完整粘贴"
        exit 1
    fi
    success "证书校验通过"
}

write_nginx_conf() {
    mkdir -p "$NGINX_CONF_DIR"

    # 避免 nginx 自带默认站点抢占端口（常见于全新安装场景）
    if [[ -f "${NGINX_CONF_DIR}/default.conf" ]]; then
        warn "检测到 nginx 默认站点配置，为避免端口冲突将其禁用"
        mv "${NGINX_CONF_DIR}/default.conf" "${NGINX_CONF_DIR}/default.conf.disabled"
    fi

    cat > "${NGINX_CONF_DIR}/webssh.conf" <<EOF
server {
    listen ${HTTPS_PORT} ssl;
    listen [::]:${HTTPS_PORT} ssl;
    server_name ${DOMAIN};

    ssl_certificate     ${SSL_DIR}/origin.pem;
    ssl_certificate_key ${SSL_DIR}/origin.key;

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

    success "nginx 配置已写入：${NGINX_CONF_DIR}/webssh.conf"
}

start_nginx() {
    nginx -t

    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable nginx >/dev/null 2>&1
        systemctl restart nginx
        systemctl is-active --quiet nginx && success "nginx 启动成功" || {
            error "nginx 启动失败"; systemctl status nginx --no-pager -l || true; exit 1;
        }
    else
        rc-update add nginx default >/dev/null 2>&1
        rc-service nginx restart
        rc-service nginx status >/dev/null 2>&1 && success "nginx 启动成功" || {
            error "nginx 启动失败，请检查 rc-service nginx status"; exit 1;
        }
    fi
}

firewall_hint() {
    echo
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        warn "检测到 UFW 已启用，请放行端口："
        echo "    ufw allow ${HTTPS_PORT}/tcp"
    fi
}

# ------------------------------------------------------------
# 总结输出
# ------------------------------------------------------------

print_summary() {
    echo
    echo "============================================================"
    echo -e "${GREEN} 安装完成${NC}"
    echo "============================================================"
    echo
    echo "访问地址：https://${DOMAIN}:${HTTPS_PORT}/"
    echo
    echo "webssh 内部端口：127.0.0.1:${WEBSSH_PORT}（仅本机可访问，不要直接对外开放）"
    [[ -n "${AUTH_USER:-}" ]] && echo "已开启登录验证，用户名：${AUTH_USER}"
    echo
    echo -e "${YELLOW}最后一步（必须手动完成）：${NC}"
    echo "  登录 Cloudflare 后台 → 该域名 → SSL/TLS → Overview"
    echo "  把加密模式改为 Full (strict)"
    echo
    echo "服务管理："
    echo "  webssh: systemctl status webssh   /  rc-service webssh status"
    echo "  nginx:  systemctl status nginx    /  rc-service nginx status"
    echo "============================================================"
}

# ------------------------------------------------------------
# 卸载 / 状态
# ------------------------------------------------------------

uninstall_webssh() {
    echo
    warn "即将卸载 webssh（不会卸载 nginx）"
    read -rp "确认卸载？[y/N]: " ANSWER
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
    success "webssh 已卸载"
}

status_webssh() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl status webssh --no-pager -l
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service webssh status
    else
        error "无法检测服务"
    fi
}

# ------------------------------------------------------------
# 主流程
# ------------------------------------------------------------

full_install() {
    detect_os
    detect_arch
    install_deps
    install_nginx_pkg

    ask_webssh_params
    get_latest_version
    install_webssh
    create_webssh_config
    install_service

    ask_nginx_params
    setup_origin_cert
    write_nginx_conf
    start_nginx
    firewall_hint

    print_summary
}

webssh_only_install() {
    detect_os
    detect_arch
    install_deps

    ask_webssh_params
    get_latest_version
    install_webssh
    create_webssh_config
    install_service

    echo
    success "webssh 安装完成，监听端口 ${WEBSSH_PORT}（仅本机 127.0.0.1，需自行配置反代）"
}

main() {
    case "${1:-install}" in
        install)
            full_install
            ;;
        webssh-only)
            webssh_only_install
            ;;
        uninstall)
            uninstall_webssh
            ;;
        status)
            status_webssh
            ;;
        *)
            echo
            echo "用法："
            echo "  $0 install       完整安装（webssh + nginx + TLS 反代）"
            echo "  $0 webssh-only   只装 webssh，不配 nginx"
            echo "  $0 uninstall     卸载 webssh"
            echo "  $0 status        查看 webssh 状态"
            echo
            ;;
    esac
}

main "$@"
