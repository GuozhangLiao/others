#!/usr/bin/env bash
# ============================================================
# 域名更换 / 证书重签 一键脚本（Rocky/Alma/CentOS Stream/RHEL 8/9/10）
# 适用：已使用 install_xray_vless_ws_tls_almalinux.sh 完成安装后，
#       仅更换域名并重新申请/安装 TLS 证书（保持原有配置不变）。
#
# 【会做的事】
# - 更新域名（/etc/xray/meta.env）
# - 重新申请 Let's Encrypt 证书并安装到 /etc/xray/tls
# - 仅更新与域名/证书相关的配置：
#   * Xray：仅更新 02_VLESS_TCP_inbounds.json 的证书路径（不改用户/路由/WS/策略）
#   * Nginx：更新 server_name/跳转域名（Xray 回落模式 或 独立 LNMP 模式）
#   * vsftpd（若已安装）：更新 pasv_address 与证书路径
# - 重启相关服务
#
# 【不会做的事】
# - 不修改 /etc/xray/users.json（用户/UUID 不变）
# - 不修改 WS 路径、端口、数据库等业务配置
# - 不自动修改 WordPress 站点 URL（可选询问是否更新 siteurl/home）
#
# 用法：
#   bash change_domain_xray_lnmp_almalinux.sh
#   bash change_domain_xray_lnmp_almalinux.sh <new-domain>
# ============================================================

set -euo pipefail
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/change_domain_$(date +%Y%m%d_%H%M%S).log"

XRAY_BIN="/usr/local/bin/xray"
XRAY_CONF_DIR="/etc/xray/conf"
XRAY_TLS_DIR="/etc/xray/tls"
XRAY_LOG_DIR="/var/log/xray"
XRAY_SHARE_DIR="/usr/local/share/xray"
NGINX_CONF_DIR="/etc/nginx/conf.d"
NGINX_WEB_ROOT="/web/nginx/html"
USERS_DB="/etc/xray/users.json"
META_FILE="/etc/xray/meta.env"

# ---------- 输出与日志 ----------
echoType='echo -e'
printN=''

echoContent() {
    case $1 in
    red)    ${echoType} "\033[31m${printN}$2\033[0m" ;;
    green)  ${echoType} "\033[32m${printN}$2\033[0m" ;;
    yellow) ${echoType} "\033[33m${printN}$2\033[0m" ;;
    skyBlue) ${echoType} "\033[1;36m${printN}$2\033[0m" ;;
    white)  ${echoType} "\033[37m${printN}$2\033[0m" ;;
    *)      ${echoType} "$2" ;;
    esac
}

log() {
    local msg="[$(date '+%F %T')] $*"
    printf '%s\n' "$msg" >>"$LOG_FILE"
}

run() {
    log "RUN: $*"
    "$@" >>"$LOG_FILE" 2>&1
}

die() {
    echoContent red "错误 / Error: $1"
    log "ERROR: $1"
    exit 1
}

# ---------- 全局变量 ----------
release=""
centosVersion=""
domain=""
customPath=""
XRAY_PORT=443
WS_PORT=31297
FALLBACK_PORT=31300
FALLBACK_H2_PORT=31302
LNMP_STANDALONE="false"
HAS_XRAY="false"
HAS_NGINX="false"
WP_SITE_DIR="${NGINX_WEB_ROOT}"
PHP_VERSION="8.3"
PHP_FPM_SERVICE="php-fpm"
PHP_FPM_SOCK="/run/php-fpm/www.sock"
FTP_PORT=21
FTP_PASV_MIN=40000
FTP_PASV_MAX=40100

# ---------- 基础检查 ----------
checkRoot() {
    [[ "$(id -u)" -eq 0 ]] || die "请使用 root 运行 / Please run as root"
}

# 检查系统类型与架构（支持 Rocky/Alma/CentOS Stream/RHEL 8/9/10）
checkSystem() {
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
    fi
    local idLike="${ID_LIKE:-}" id="${ID:-}" ver="${VERSION_ID:-}"
    if echo " ${id} ${idLike} " | grep -qiE 'rhel|fedora|centos|almalinux|rocky'; then
        release="centos"
    else
        die "本脚本仅支持 Rocky/Alma/CentOS Stream/RHEL 8/9/10。Detected: ${id:-unknown}"
    fi
    centosVersion=$(rpm -E %rhel 2>/dev/null || echo "${ver%%.*}")
    case "${centosVersion}" in
        8|9|10) ;;
        *) echoContent yellow "警告: 未在 ${PRETTY_NAME:-$id $ver} (EL ${centosVersion}) 上充分测试，继续尝试。" ;;
    esac
}

ensureDirs() {
    mkdir -p "$XRAY_TLS_DIR" "$NGINX_CONF_DIR" "$NGINX_WEB_ROOT" /etc/xray
    touch "$LOG_FILE"
}

loadMeta() {
    if [[ -f "$META_FILE" ]]; then
        # shellcheck disable=SC1090
        . "$META_FILE"
    fi
}

saveMeta() {
    cat >"$META_FILE" <<EOF
domain="${domain}"
customPath="${customPath}"
XRAY_PORT="${XRAY_PORT}"
EOF
    chmod 600 "$META_FILE"
}

loadUsers() {
    if [[ ! -f "$USERS_DB" ]]; then
        mkdir -p /etc/xray
        printf '[]\n' >"$USERS_DB"
    fi
}

randomAlnum() {
    local len=${1:-12}
    # 避免 set -o pipefail 下 tr 被 SIGPIPE 中断导致脚本退出
    (LC_ALL=C tr -dc 'a-zA-Z0-9' </dev/urandom || true) | head -c "${len}"
}

getPublicIP() {
    local ip=""
    ip=$(curl -4 -s --max-time 5 https://api.ipify.org 2>/dev/null || true)
    if [[ -z "$ip" ]]; then
        ip=$(curl -4 -s --max-time 5 https://ipinfo.io/ip 2>/dev/null || true)
    fi
    printf '%s' "$ip"
}

# ---------- 环境检测 ----------
detectEnvironment() {
    HAS_XRAY="false"
    HAS_NGINX="false"
    LNMP_STANDALONE="false"

    command -v nginx >/dev/null 2>&1 && HAS_NGINX="true"

    if [[ -x "${XRAY_BIN}" ]] || systemctl list-unit-files --type=service 2>/dev/null | grep -q '^xray.service'; then
        HAS_XRAY="true"
    fi
    if [[ -d "${XRAY_CONF_DIR}" ]] && ls "${XRAY_CONF_DIR}"/*.json >/dev/null 2>&1; then
        HAS_XRAY="true"
    fi

    if [[ "${HAS_XRAY}" == "true" ]]; then
        LNMP_STANDALONE="false"
    else
        # 无 Xray 时按独立模式处理（Nginx 直接对外提供站点）
        LNMP_STANDALONE="true"
    fi

    echoContent skyBlue "\n[环境检测]"
    echoContent white "  Nginx        : ${HAS_NGINX}"
    echoContent white "  Xray         : ${HAS_XRAY}"
    echoContent white "  独立 LNMP 模式: ${LNMP_STANDALONE}（无 Xray 时为 true）"
    echoContent white "  当前域名(meta): ${domain:-<未设置>}"
    echoContent white "  WS 路径前缀   : ${customPath:-<未设置>}"
}

# ---------- 域名与 DNS ----------
inputNewDomain() {
    local argDomain="${1:-}"
    local newDomain=""

    if [[ -n "${argDomain}" ]]; then
        newDomain="${argDomain}"
    else
        if [[ -n "${domain:-}" ]]; then
            echoContent yellow "当前域名: ${domain}"
            read -r -p "请输入新域名（留空取消）: " newDomain
        else
            read -r -p "请输入新域名: " newDomain
        fi
    fi

    [[ -n "${newDomain}" ]] || die "未输入新域名，已取消"
    [[ "${newDomain}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,61}[A-Za-z0-9])?$ ]] || die "域名格式不合法: ${newDomain}"
    if [[ "${newDomain}" == "${domain:-}" ]]; then
        echoContent yellow "新域名与当前域名相同：${newDomain}"
        read -r -p "仍继续重新申请/安装证书? [y/N]: " yn
        [[ "${yn}" == "y" || "${yn}" == "Y" ]] || die "已取消"
    fi

    domain="${newDomain}"
    echoContent green " ---> 将使用新域名: ${domain}"
}

checkDNS() {
    echoContent skyBlue "\n[DNS 检查]"
    local dnsIP publicIP
    dnsIP=$(dig +short A "${domain}" @1.1.1.1 2>/dev/null | grep -E '^[0-9.]+' | head -1 || true)
    [[ -n "$dnsIP" ]] || dnsIP=$(dig +short A "${domain}" @8.8.8.8 2>/dev/null | grep -E '^[0-9.]+' | head -1 || true)
    publicIP=$(getPublicIP)
    echoContent white "  域名解析 IP: ${dnsIP:-<empty>}"
    echoContent white "  本机公网 IP: ${publicIP:-<empty>}"

    if [[ -z "$dnsIP" ]]; then
        die "无法解析域名，请先将 A 记录指向本机 / DNS not resolved"
    fi
    if [[ -n "$publicIP" && "$dnsIP" != "$publicIP" ]]; then
        echoContent yellow "DNS IP 与本机公网 IP 不一致。若使用 CDN(Cloudflare 橙云/代理)请确认。"
        read -r -p "继续? [y/N]: " yn
        [[ "${yn}" == "y" || "${yn}" == "Y" ]] || die "已取消"
    else
        echoContent green " ---> DNS 校验通过"
    fi
}

# ---------- acme.sh / 证书 ----------
ensureAcme() {
    echoContent skyBlue "\n[acme.sh]"
    if [[ -f "$HOME/.acme.sh/acme.sh" ]]; then
        echoContent green " ---> acme.sh 已安装"
        return 0
    fi

    # 确保 80 端口空闲
    systemctl stop nginx >/dev/null 2>&1 || true
    if lsof -i:80 -sTCP:LISTEN -t >/dev/null 2>&1; then
        local pid
        pid=$(lsof -i:80 -sTCP:LISTEN -t | head -1)
        die "端口 80 被 PID ${pid} 占用，无法安装 acme.sh（standalone）"
    fi

    curl -s https://get.acme.sh | sh -s email=admin@${domain} >>"$LOG_FILE" 2>&1 || die "acme.sh 安装失败"
    "$HOME/.acme.sh/acme.sh" --upgrade --auto-upgrade >>"$LOG_FILE" 2>&1 || true
    echoContent green " ---> acme.sh 安装完成"
}

issueAndInstallCert() {
    echoContent skyBlue "\n[申请并安装 TLS 证书]"
    mkdir -p "$XRAY_TLS_DIR" "$NGINX_WEB_ROOT"

    local certKey="$HOME/.acme.sh/${domain}_ecc/${domain}.key"
    local certCer="$HOME/.acme.sh/${domain}_ecc/${domain}.cer"

    # standalone 模式申请证书需要 80 端口空闲
    if [[ ! -s "$certKey" || ! -s "$certCer" ]]; then
        systemctl stop nginx >/dev/null 2>&1 || true
        if lsof -i:80 -sTCP:LISTEN -t >/dev/null 2>&1; then
            local pid
            pid=$(lsof -i:80 -sTCP:LISTEN -t | head -1)
            echoContent red "端口 80 仍被占用（PID ${pid}），无法申请证书"
            lsof -i:80 -sTCP:LISTEN || true
            die "Port 80 busy"
        fi
        "$HOME/.acme.sh/acme.sh" --set-default-ca --server letsencrypt >>"$LOG_FILE" 2>&1 || true
        "$HOME/.acme.sh/acme.sh" --issue -d "${domain}" --standalone --keylength ec-256 >>"$LOG_FILE" 2>&1 \
            || "$HOME/.acme.sh/acme.sh" --issue -d "${domain}" --standalone --keylength ec-256 --force >>"$LOG_FILE" 2>&1 \
            || die "证书申请失败，请检查域名解析和 80 端口"
        echoContent green " ---> 证书申请成功"
    else
        echoContent green " ---> acme.sh 本地已存在该域名证书，跳过申请"
    fi

    local reloadCmd
    if [[ "${HAS_XRAY}" == "true" ]]; then
        reloadCmd="systemctl restart xray 2>/dev/null || true"
    else
        reloadCmd="systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || true"
    fi

    "$HOME/.acme.sh/acme.sh" --installcert -d "${domain}" --ecc \
        --fullchain-file "${XRAY_TLS_DIR}/${domain}.crt" \
        --key-file "${XRAY_TLS_DIR}/${domain}.key" \
        --pre-hook "systemctl stop nginx >/dev/null 2>&1 || true" \
        --post-hook "systemctl start nginx >/dev/null 2>&1 || true" \
        --reloadcmd "${reloadCmd}" >>"$LOG_FILE" 2>&1 \
        || die "证书安装失败"

    chmod 644 "${XRAY_TLS_DIR}/${domain}.crt"
    chmod 600 "${XRAY_TLS_DIR}/${domain}.key"
    echoContent green " ---> 证书已安装到 ${XRAY_TLS_DIR}/${domain}.crt/.key"
    echoContent green " ---> 续期 reloadcmd: ${reloadCmd}"
}

# ---------- Xray 配置（仅更新域名/证书相关） ----------
# 说明：为严格保持“原配置不变”，这里只更新 02_VLESS_TCP_inbounds.json 中的证书路径；
# 不重写 00/03/09/10/12 等其他配置文件（用户/路由/策略/WS 路径等保持原样）。
regenerateXrayConfig() {
    [[ "${HAS_XRAY}" == "true" ]] || return 0
    [[ -d "${XRAY_CONF_DIR}" ]] || die "未找到 Xray 配置目录：${XRAY_CONF_DIR}"

    echoContent skyBlue "\n[更新 Xray 配置（仅证书路径）]"

    local tcpConf="${XRAY_CONF_DIR}/02_VLESS_TCP_inbounds.json"
    if [[ ! -f "$tcpConf" ]]; then
        die "未找到 ${tcpConf}，无法仅更新证书路径（请确认是否为本脚本安装的 Xray 结构）"
    fi

    if ! command -v jq >/dev/null 2>&1; then
        die "缺少 jq，无法安全更新 Xray 配置 / jq is required"
    fi

    local bak="${tcpConf}.bak.$(date +%Y%m%d_%H%M%S)"
    cp -a "$tcpConf" "$bak" >>"$LOG_FILE" 2>&1 || true

    local tmp
    tmp=$(mktemp)
    if jq --arg crt "${XRAY_TLS_DIR}/${domain}.crt" --arg key "${XRAY_TLS_DIR}/${domain}.key" '
        (.inbounds[]?.streamSettings.tlsSettings.certificates[]?) |= (.certificateFile=$crt | .keyFile=$key)
    ' "$tcpConf" >"$tmp" 2>>"$LOG_FILE"; then
        mv "$tmp" "$tcpConf"
        echoContent green " ---> 已更新 Xray TLS 证书路径（其他配置保持不变）"
        echoContent white "     备份: ${bak}"
    else
        rm -f "$tmp"
        die "更新 ${tcpConf} 失败（已保留原文件，备份：${bak}）"
    fi

    # 若 customPath 为空，尝试从现有 WS 配置中提取（仅用于展示/后续保存）
    if [[ -z "${customPath:-}" && -f "${XRAY_CONF_DIR}/03_VLESS_WS_inbounds.json" ]]; then
        local existingPath
        existingPath=$(jq -r '.inbounds[0].streamSettings.wsSettings.path // empty' "${XRAY_CONF_DIR}/03_VLESS_WS_inbounds.json" 2>/dev/null || true)
        if [[ -n "$existingPath" ]]; then
            existingPath="${existingPath#/}"
            existingPath="${existingPath%ws}"
            customPath="$existingPath"
            echoContent yellow " ---> 从现有配置恢复 WS 路径前缀: ${customPath}"
        fi
    fi
}

# ---------- Nginx 配置更新（仅域名/证书相关） ----------
detectPhpFpm() {
    PHP_FPM_SERVICE="php-fpm"
    if systemctl list-unit-files --type=service 2>/dev/null | grep -q "^php${PHP_VERSION//./}-php-fpm.service"; then
        PHP_FPM_SERVICE="php${PHP_VERSION//./}-php-fpm"
    elif systemctl list-unit-files --type=service 2>/dev/null | grep -q '^php-fpm.service'; then
        PHP_FPM_SERVICE="php-fpm"
    fi

    local candidates=(
        "/run/php-fpm/www.sock"
        "/var/run/php-fpm/www.sock"
        "/var/opt/remi/php${PHP_VERSION//./}/run/php-fpm/www.sock"
    )
    PHP_FPM_SOCK=""
    for c in "${candidates[@]}"; do
        if [[ -S "$c" ]]; then
            PHP_FPM_SOCK="$c"
            break
        fi
    done
    if [[ -z "$PHP_FPM_SOCK" ]]; then
        if [[ "$PHP_FPM_SERVICE" == "php${PHP_VERSION//./}-php-fpm" ]]; then
            PHP_FPM_SOCK="/var/opt/remi/php${PHP_VERSION//./}/run/php-fpm/www.sock"
        else
            PHP_FPM_SOCK="/run/php-fpm/www.sock"
        fi
    fi
}

removeNginxDefaultConf() {
    if [[ -f "${NGINX_CONF_DIR}/default.conf" ]]; then
        rm -f "${NGINX_CONF_DIR}/default.conf" >>"$LOG_FILE" 2>&1 || true
        echoContent yellow " ---> 已移除 Nginx 默认 default.conf"
    fi
}

hasWordPress() {
    [[ -f "${WP_SITE_DIR}/wp-config.php" ]]
}

configureNginxForPHP() {
    detectPhpFpm
    local serverName="${domain:-_}"

    if [[ "${LNMP_STANDALONE}" == "true" ]]; then
        echoContent skyBlue "\n[更新 Nginx 配置（独立 LNMP 模式）]"
        local certFile="${XRAY_TLS_DIR}/${serverName}.crt"
        local keyFile="${XRAY_TLS_DIR}/${serverName}.key"
        local hasCert="false"
        [[ -s "$certFile" && -s "$keyFile" ]] && hasCert="true"

        if [[ "${hasCert}" == "true" ]]; then
            cat >"${NGINX_CONF_DIR}/alone.conf" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${serverName};

    location /.well-known/acme-challenge/ {
        root ${NGINX_WEB_ROOT};
    }

    location / {
        return 301 https://${serverName}\$request_uri;
    }
}
EOF
            cat >"${NGINX_CONF_DIR}/alone_ssl.conf" <<EOF
server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name ${serverName};
    root ${WP_SITE_DIR};
    index index.php index.html index.htm;

    ssl_certificate ${certFile};
    ssl_certificate_key ${keyFile};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers on;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Strict-Transport-Security "max-age=15552000; preload" always;

    client_max_body_size 64m;

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~* \.(js|css|png|jpg|jpeg|gif|ico|svg|webp|woff|woff2|ttf|eot)$ {
        expires 30d;
        access_log off;
        try_files \$uri =404;
    }

    location ~* /(wp-config\.php|readme\.html|license\.txt|xmlrpc\.php)$ {
        deny all;
    }
    location ~ /\. {
        deny all;
    }
    location ~* /(?:uploads|files)/.*\.php$ {
        deny all;
    }

    location ~ \.php$ {
        try_files \$uri =404;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTPS on;
        fastcgi_param HTTP_X_FORWARDED_PROTO https;
        fastcgi_pass unix:${PHP_FPM_SOCK};
        fastcgi_index index.php;
        fastcgi_read_timeout 120;
    }
}
EOF
            echoContent green " ---> 已更新独立模式 Nginx 配置（80 跳转 + 443 HTTPS）"
        else
            cat >"${NGINX_CONF_DIR}/alone.conf" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${serverName};
    root ${WP_SITE_DIR};
    index index.php index.html index.htm;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    client_max_body_size 64m;

    location /.well-known/acme-challenge/ {
        root ${NGINX_WEB_ROOT};
    }

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~* \.(js|css|png|jpg|jpeg|gif|ico|svg|webp|woff|woff2|ttf|eot)$ {
        expires 30d;
        access_log off;
        try_files \$uri =404;
    }

    location ~* /(wp-config\.php|readme\.html|license\.txt|xmlrpc\.php)$ {
        deny all;
    }
    location ~ /\. {
        deny all;
    }
    location ~* /(?:uploads|files)/.*\.php$ {
        deny all;
    }

    location ~ \.php$ {
        try_files \$uri =404;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_pass unix:${PHP_FPM_SOCK};
        fastcgi_index index.php;
        fastcgi_read_timeout 120;
    }
}
EOF
            rm -f "${NGINX_CONF_DIR}/alone_ssl.conf" 2>/dev/null || true
            echoContent yellow " ---> 未找到证书，仅更新 HTTP 配置"
        fi
        rm -f "${NGINX_CONF_DIR}/80.conf" 2>/dev/null || true
    else
        echoContent skyBlue "\n[更新 Nginx 配置（Xray 回落模式）]"
        cat >"${NGINX_CONF_DIR}/alone.conf" <<EOF
server {
    listen 127.0.0.1:${FALLBACK_PORT} default_server;
    listen 127.0.0.1:${FALLBACK_H2_PORT} http2 default_server;
    server_name ${serverName};
    root ${WP_SITE_DIR};
    index index.php index.html index.htm;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Strict-Transport-Security "max-age=15552000; preload" always;

    client_max_body_size 64m;

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~* \.(js|css|png|jpg|jpeg|gif|ico|svg|webp|woff|woff2|ttf|eot)$ {
        expires 30d;
        access_log off;
        try_files \$uri =404;
    }

    location ~* /(wp-config\.php|readme\.html|license\.txt|xmlrpc\.php)$ {
        deny all;
    }
    location ~ /\. {
        deny all;
    }
    location ~* /(?:uploads|files)/.*\.php$ {
        deny all;
    }

    location ~ \.php$ {
        try_files \$uri =404;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTPS on;
        fastcgi_param HTTP_X_FORWARDED_PROTO https;
        fastcgi_pass unix:${PHP_FPM_SOCK};
        fastcgi_index index.php;
        fastcgi_read_timeout 120;
    }
}
EOF
        cat >"${NGINX_CONF_DIR}/80.conf" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${serverName};

    location /.well-known/acme-challenge/ {
        root ${NGINX_WEB_ROOT};
    }

    location / {
        return 301 https://${serverName}\$request_uri;
    }
}
EOF
        rm -f "${NGINX_CONF_DIR}/alone_ssl.conf" 2>/dev/null || true
        echoContent green " ---> 已更新 Xray 回落模式 Nginx 配置"
    fi

    removeNginxDefaultConf
}

backupNginxConfs() {
    local ts
    ts=$(date +%Y%m%d_%H%M%S)
    for f in "${NGINX_CONF_DIR}/alone.conf" "${NGINX_CONF_DIR}/80.conf" "${NGINX_CONF_DIR}/alone_ssl.conf"; do
        [[ -f "$f" ]] && cp -a "$f" "${f}.bak.${ts}" >>"$LOG_FILE" 2>&1 || true
    done
}

writeNginxFallback() {
    backupNginxConfs
    if hasWordPress; then
        echoContent yellow " ---> 检测到 WordPress，更新 PHP 版 Nginx 配置"
        configureNginxForPHP
        return 0
    fi

    if [[ "${LNMP_STANDALONE}" == "true" ]]; then
        configureNginxForPHP
        return 0
    fi

    cat >"${NGINX_CONF_DIR}/alone.conf" <<EOF
server {
    listen 127.0.0.1:${FALLBACK_PORT} default_server;
    listen 127.0.0.1:${FALLBACK_H2_PORT} http2 default_server;
    server_name ${domain};
    root ${NGINX_WEB_ROOT};
    index index.html index.htm index.php;

    location / {
        try_files \$uri \$uri/ =404;
    }

    add_header Strict-Transport-Security "max-age=15552000; preload" always;
}
EOF

    cat >"${NGINX_CONF_DIR}/80.conf" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${domain};

    location /.well-known/acme-challenge/ {
        root ${NGINX_WEB_ROOT};
    }

    location / {
        return 301 https://${domain}\$request_uri;
    }
}
EOF

    rm -f "${NGINX_CONF_DIR}/alone_ssl.conf" 2>/dev/null || true
    removeNginxDefaultConf
    echoContent green " ---> 已更新 Nginx 回落配置（静态站点）"
}

# ---------- vsftpd（若存在则同步更新域名/证书） ----------
updateVsftpdIfPresent() {
    if [[ ! -f /etc/vsftpd/vsftpd.conf ]]; then
        return 0
    fi
    if ! command -v vsftpd >/dev/null 2>&1 && ! systemctl list-unit-files --type=service 2>/dev/null | grep -q '^vsftpd.service'; then
        return 0
    fi

    echoContent skyBlue "\n[更新 vsftpd 域名/证书配置]"
    local certFile keyFile
    certFile="${XRAY_TLS_DIR}/${domain}.crt"
    keyFile="${XRAY_TLS_DIR}/${domain}.key"

    if grep -q '^pasv_address=' /etc/vsftpd/vsftpd.conf; then
        sed -i "s|^pasv_address=.*|pasv_address=${domain}|" /etc/vsftpd/vsftpd.conf
    else
        echo "pasv_address=${domain}" >> /etc/vsftpd/vsftpd.conf
    fi
    if grep -q '^pasv_addr_resolve=' /etc/vsftpd/vsftpd.conf; then
        sed -i "s|^pasv_addr_resolve=.*|pasv_addr_resolve=YES|" /etc/vsftpd/vsftpd.conf
    fi

    if [[ -s "$certFile" && -s "$keyFile" ]]; then
        if grep -q '^rsa_cert_file=' /etc/vsftpd/vsftpd.conf; then
            sed -i "s|^rsa_cert_file=.*|rsa_cert_file=${certFile}|" /etc/vsftpd/vsftpd.conf
        fi
        if grep -q '^rsa_private_key_file=' /etc/vsftpd/vsftpd.conf; then
            sed -i "s|^rsa_private_key_file=.*|rsa_private_key_file=${keyFile}|" /etc/vsftpd/vsftpd.conf
        fi
        echoContent green " ---> vsftpd 已更新为新域名证书"
    else
        echoContent yellow " ---> 未找到新域名证书，vsftpd 仅更新 pasv_address"
    fi

    systemctl restart vsftpd >>"$LOG_FILE" 2>&1 || echoContent yellow " ---> vsftpd 重启失败，请手动检查"
    echoContent green " ---> vsftpd 配置已更新"
}

# ---------- 服务重启 ----------
restartServices() {
    echoContent skyBlue "\n[重启服务]"

    if [[ "${HAS_NGINX}" == "true" ]] || command -v nginx >/dev/null 2>&1; then
        nginx -t >>"$LOG_FILE" 2>&1 || { nginx -t || true; die "Nginx 配置测试失败"; }
        systemctl restart nginx >>"$LOG_FILE" 2>&1 || die "Nginx 启动失败"
        echoContent green " ---> Nginx 已重启"
    fi

    if command -v php-fpm >/dev/null 2>&1 || systemctl list-unit-files --type=service 2>/dev/null | grep -q 'php.*fpm'; then
        detectPhpFpm
        systemctl restart "${PHP_FPM_SERVICE:-php-fpm}" >>"$LOG_FILE" 2>&1 || true
        echoContent green " ---> PHP-FPM 已重启（${PHP_FPM_SERVICE:-php-fpm}）"
    fi

    if [[ "${HAS_XRAY}" == "true" ]]; then
        systemctl restart xray >>"$LOG_FILE" 2>&1 || {
            echoContent red "Xray 启动失败，请手动执行："
            echoContent yellow "  ${XRAY_BIN} run -confdir ${XRAY_CONF_DIR}"
            die "Xray start failed"
        }
        if systemctl is-active --quiet xray; then
            echoContent green " ---> Xray 已重启"
        else
            die "Xray 未处于运行状态"
        fi
    fi
}

# ---------- 账号展示（Xray 模式） ----------
showAccounts() {
    loadMeta
    loadUsers
    if [[ "${HAS_XRAY}" != "true" ]]; then
        return 0
    fi
    if [[ -z "${domain:-}" || ! -f "$USERS_DB" ]]; then
        echoContent yellow "未检测到 Xray 账号信息，跳过账号展示"
        return 0
    fi

    local publicIP
    publicIP=$(getPublicIP)
    local wsPath="/${customPath}ws"

    echoContent skyBlue "\n================= 账号信息 / Accounts ================="
    echoContent white "域名 / Domain      : ${domain}"
    echoContent white "公网IP / Public IP : ${publicIP:-N/A}"
    echoContent white "端口 / Port        : ${XRAY_PORT}"
    echoContent white "WS Path            : ${wsPath}"
    echoContent white "传输 / Transport   : WS + TLS (Xray terminates TLS; Nginx fallback 127.0.0.1:${FALLBACK_PORT})"
    echoContent white "配置目录 / Conf    : ${XRAY_CONF_DIR}"
    echo

    local count
    count=$(jq 'length' "$USERS_DB" 2>/dev/null || echo 0)
    local i
    for ((i=0; i<count; i++)); do
        local uuid name email
        uuid=$(jq -r ".[$i].uuid" "$USERS_DB")
        name=$(jq -r ".[$i].name" "$USERS_DB")
        email="${name}-VLESS_WS"

        local vlessWsLink="vless://${uuid}@${domain}:${XRAY_PORT}?encryption=none&security=tls&type=ws&host=${domain}&sni=${domain}&fp=chrome&path=%2F${customPath}ws#${email}"
        local vlessVisionLink="vless://${uuid}@${domain}:${XRAY_PORT}?encryption=none&security=tls&type=tcp&host=${domain}&sni=${domain}&fp=chrome&flow=xtls-rprx-vision#${name}-VLESS_TCP_TLS_Vision"

        echoContent yellow "--- 用户 / User: ${name} ---"
        echoContent white "UUID: ${uuid}"
        echo
        echoContent green "VLESS+WS+TLS 链接 / Link:"
        echoContent white "  ${vlessWsLink}"
        echo
        echoContent green "VLESS+TCP+TLS+Vision 链接 / Link (fronting protocol, bonus):"
        echoContent white "  ${vlessVisionLink}"
        echo
        echoContent green "VLESS+WS+TLS 二维码 / QR:"
        if command -v qrencode >/dev/null 2>&1; then
            echo "${vlessWsLink}" | qrencode -t ANSIUTF8 -m 1 -s 1 || true
        else
            echoContent yellow "  qrencode 未安装，跳过二维码 / qrencode not installed"
        fi
        echo
    done
    echoContent skyBlue "========================================================"
}

# ---------- 展示结果 ----------
showResult() {
    local publicIP
    publicIP=$(getPublicIP)
    echoContent skyBlue "\n================= 更换完成 / Done ================="
    echoContent white "新域名 / Domain : ${domain}"
    echoContent white "公网IP / IP     : ${publicIP:-N/A}"
    echoContent white "证书 / Cert     : ${XRAY_TLS_DIR}/${domain}.crt"
    echoContent white "日志 / Log      : ${LOG_FILE}"
    if [[ "${HAS_XRAY}" == "true" ]]; then
        echoContent white "WS Path         : /${customPath}ws"
        echoContent white "VLESS 端口      : ${XRAY_PORT}"
        echoContent yellow "提示：客户端需将服务器地址/SNI/Host 更新为新域名（UUID/路径/端口不变）。"
    else
        echoContent yellow "提示：当前为独立 LNMP 模式（无 Xray），已更新 Nginx 域名与证书。"
    fi
    if [[ -f "${WP_SITE_DIR}/wp-config.php" ]]; then
        if [[ "${WP_DOMAIN_UPDATED:-false}" == "true" ]]; then
            echoContent green "WordPress siteurl/home 已更新为：https://${domain}"
        else
            echoContent yellow "提示：检测到 WordPress。若站点在 WP 后台绑定了旧域名，请在 WP 设置或数据库中同步修改 siteurl/home。"
        fi
    fi
    echoContent skyBlue "==================================================="
}


# ---------- WordPress 域名（可选） ----------
# 仅更新 wp_options 中的 siteurl/home 两项；默认不执行
updateWordPressDomainOptional() {
    [[ -f "${WP_SITE_DIR}/wp-config.php" ]] || return 0

    echoContent skyBlue "\n[WordPress 域名设置（可选）]"
    echoContent yellow "检测到 WordPress（${WP_SITE_DIR}/wp-config.php）。"
    echoContent white  "此步骤仅更新数据库中的 siteurl/home 两项，不修改文章内容/附件链接。"
    read -r -p "是否将 WordPress siteurl/home 更新为 https://${domain}? [y/N]: " yn
    [[ "${yn}" == "y" || "${yn}" == "Y" ]] || { echoContent yellow " ---> 已跳过 WordPress 域名更新"; return 0; }

    local wpConfig dbName dbUser dbPass dbHost dbPrefix
    wpConfig="${WP_SITE_DIR}/wp-config.php"
    dbName=$(grep -E "define\(\s*'DB_NAME'" "$wpConfig" | sed -E "s/.*define\(\s*'DB_NAME'\s*,\s*'([^']*)'.*/\1/" | head -1)
    dbUser=$(grep -E "define\(\s*'DB_USER'" "$wpConfig" | sed -E "s/.*define\(\s*'DB_USER'\s*,\s*'([^']*)'.*/\1/" | head -1)
    dbPass=$(grep -E "define\(\s*'DB_PASSWORD'" "$wpConfig" | sed -E "s/.*define\(\s*'DB_PASSWORD'\s*,\s*'([^']*)'.*/\1/" | head -1)
    dbHost=$(grep -E "define\(\s*'DB_HOST'" "$wpConfig" | sed -E "s/.*define\(\s*'DB_HOST'\s*,\s*'([^']*)'.*/\1/" | head -1)
    dbPrefix=$(grep -E "^\s*\\$table_prefix\s*=" "$wpConfig" | sed -E "s/.*=\s*'([^']*)'.*/\1/" | head -1)
    dbHost="${dbHost:-localhost}"
    dbPrefix="${dbPrefix:-wp_}"

    if [[ -z "$dbName" ]]; then
        echoContent red " ---> 无法从 wp-config.php 解析 DB_NAME，已跳过"
        return 0
    fi

    # 组装 mysql 连接参数（支持 localhost / 127.0.0.1 / host:port / host:socket）
    local mysqlArgs=()
    if [[ -f /root/.my.cnf ]]; then
        mysqlArgs=(mysql --defaults-file=/root/.my.cnf)
    else
        mysqlArgs=(mysql -u"$dbUser" -p"$dbPass")
    fi

    local hostOnly="$dbHost" portPart="" socketPart=""
    if [[ "$dbHost" == *":"* ]]; then
        hostOnly="${dbHost%%:*}"
        local rest="${dbHost#*:}"
        if [[ "$rest" == /* ]]; then
            socketPart="$rest"
        else
            portPart="$rest"
        fi
    fi
    [[ -n "$hostOnly" ]] && mysqlArgs+=( -h"$hostOnly" )
    [[ -n "$portPart" ]] && mysqlArgs+=( -P"$portPart" )
    [[ -n "$socketPart" ]] && mysqlArgs+=( --socket="$socketPart" )

    local newUrl="https://${domain}"
    local tableName="${dbPrefix}options"

    echoContent white "  DB_NAME : ${dbName}"
    echoContent white "  DB_HOST : ${dbHost}"
    echoContent white "  表      : ${tableName}"
    echoContent white "  新 URL  : ${newUrl}"

    # 显示当前值（尽量不因失败中断）
    local oldSite oldHome
    oldSite=$("${mysqlArgs[@]}" -NBe "SELECT option_value FROM \`${dbName}\`.\`${tableName}\` WHERE option_name='siteurl' LIMIT 1;" 2>/dev/null || true)
    oldHome=$("${mysqlArgs[@]}" -NBe "SELECT option_value FROM \`${dbName}\`.\`${tableName}\` WHERE option_name='home' LIMIT 1;" 2>/dev/null || true)
    [[ -n "$oldSite" ]] && echoContent white "  当前 siteurl: ${oldSite}"
    [[ -n "$oldHome" ]] && echoContent white "  当前 home   : ${oldHome}"

    read -r -p "确认执行更新? [y/N]: " yn2
    [[ "${yn2}" == "y" || "${yn2}" == "Y" ]] || { echoContent yellow " ---> 已取消 WordPress 域名更新"; return 0; }

    "${mysqlArgs[@]}" "$dbName" <<SQL >>"$LOG_FILE" 2>&1 || { echoContent red " ---> WordPress siteurl/home 更新失败，请手动检查数据库连接/权限"; return 0; }
UPDATE \`${tableName}\` SET option_value='${newUrl}' WHERE option_name='siteurl';
UPDATE \`${tableName}\` SET option_value='${newUrl}' WHERE option_name='home';
SQL

    echoContent green " ---> WordPress siteurl/home 已更新为 ${newUrl}"
    echoContent yellow "     说明：仅更新 siteurl/home；文章内容中的旧域名链接需另行搜索替换（如 wp search-replace）。"
    WP_DOMAIN_UPDATED="true"
}
# ---------- 主流程 ----------
main() {
    checkRoot
    checkSystem
    ensureDirs
    loadMeta
    detectEnvironment

    echoContent skyBlue "\n============================================================"
    echoContent green "  域名更换 / 证书重签（一键）"
    echoContent white  "  - 保留原用户/UUID/WS路径/端口/数据库等配置"
    echoContent white  "  - 仅更新域名与 TLS 证书（Xray / Nginx / vsftpd 按实际环境处理）"
    echoContent skyBlue "============================================================"

    if [[ "${HAS_XRAY}" != "true" && "${HAS_NGINX}" != "true" ]]; then
        echoContent yellow "未检测到 Xray 或 Nginx 安装痕迹，但仍可尝试仅签发证书。"
        read -r -p "继续? [y/N]: " yn
        [[ "${yn}" == "y" || "${yn}" == "Y" ]] || die "已取消"
    fi

    inputNewDomain "${1:-}"
    checkDNS
    ensureAcme
    issueAndInstallCert

    # 更新配置（域名相关）
    regenerateXrayConfig
    writeNginxFallback
    updateVsftpdIfPresent

    # 保存新域名元信息（保持 customPath / XRAY_PORT 不变）
    saveMeta

    restartServices
    updateWordPressDomainOptional
    showResult
    showAccounts
}

main "${1:-}"
