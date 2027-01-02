#!/usr/bin/env bash
# ============================================================
# Xray VLESS+WS+TLS 一键脚本（Rocky/Alma/CentOS Stream/RHEL 8/9/10）
# 说明：蒸馏自 mack-a/v2ray-agent install.sh，保留 Xray(VLESS+WS+TLS) 主流程与 BBR/DD 模块。
#       并扩展可选 LNMP/WordPress 。
#
# 【支持系统】
# - Rocky Linux / AlmaLinux / CentOS Stream / RHEL 8/9/10（x86_64 / aarch64）
#
# 【核心架构（Xray 模式）】
# - Xray 监听 443（VLESS TCP TLS Vision 前置入站）
# - /${customPath}ws 回落到 127.0.0.1:31297（VLESS WS 入站）
# - Nginx 监听 127.0.0.1:31300(http)/31302(h2) 作为回落伪装站
# - Nginx 监听 80：ACME 验证 + HTTP 跳转 HTTPS
# - TLS 证书由 acme.sh 申请，安装到 /etc/xray/tls（Xray 读取）
#
# 【LNMP / WordPress（可选）】
# - 检测到 Xray：复用回落架构（WordPress 通过 Xray 443 回落到 Nginx）
# - 未检测到 Xray：自动切换独立模式（Nginx 监听 80/443），并申请/安装 TLS 证书
# - 推荐版本：MariaDB 10.11 LTS + PHP 8.3（Remi）
#
# 【FTP（可选）】
# - 推荐 vsftpd + FTPS（显式 TLS，强制加密）；禁用匿名、chroot、固定被动端口、fail2ban
# - 生产建议优先 SFTP；必须 FTP 时使用本模块 FTPS 配置
#
# 【其他】
# - BBR/DD：调用 ylx2016/Linux-NetSpeed 的 tcpx.sh（外部脚本）
# - 日志：脚本同目录 xray_vless_ws_tls_*.log
# - 菜单/命令：install | show | add | remove | update | uninstall | status | lnmp | wordpress | ftp | bbr | menu
# ============================================================

set -euo pipefail

export LANG=en_US.UTF-8

# ---------- 基础路径/常量 / Paths & constants ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/xray_vless_ws_tls_$(date +%Y%m%d_%H%M%S).log"

SERVICE_NAME="xray"
XRAY_BIN="/usr/local/bin/xray"                 # Xray 二进制
XRAY_CONF_DIR="/etc/xray/conf"                   # Xray confdir（多文件配置）
XRAY_TLS_DIR="/etc/xray/tls"                     # 证书存放目录
XRAY_LOG_DIR="/var/log/xray"                     # Xray 日志目录
XRAY_SHARE_DIR="/usr/local/share/xray"           # geoip/geosite 数据目录
NGINX_CONF_DIR="/etc/nginx/conf.d"               # Nginx 配置目录（Alma/RHEL）
NGINX_WEB_ROOT="/web/nginx/html"                 # 伪装站点根目录
USERS_DB="/etc/xray/users.json"                  # 本地用户数据库（uuid/name）
META_FILE="/etc/xray/meta.env"                   # 安装元信息（域名/路径/端口）
XRAY_AUTO_UPDATE_CRON="/etc/cron.d/xray-auto-update" # Xray 内核自动更新 cron 任务
XRAY_AUTO_UPDATE_LOG="/var/log/xray-auto-update.log" # Xray 内核自动更新日志
XRAY_SCRIPT_INSTALL_PATH="/etc/xray-script/install.sh" # 脚本安装副本路径（供 cron/快捷命令使用）

# ---------- 输出与日志 / UI & logging ----------
echoType='echo -e'
printN=''

# 彩色输出封装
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

# 写日志到脚本同目录日志文件
log() {
    local msg="[$(date '+%F %T')] $*"
    printf '%s\n' "$msg" >>"$LOG_FILE"
}

# 执行命令并将输出写入日志（用于安装类命令）
run() {
    log "RUN: $*"
    "$@" >>"$LOG_FILE" 2>&1
}

# 报错并退出
die() {
    echoContent red "错误 / Error: $1"
    log "ERROR: $1"
    exit 1
}

# ---------- 全局变量 / Globals ----------
release=""            # 系统家族标识（此脚本固定为 centos/rhel 系）
centosVersion=""      # RHEL 主版本号
xrayArch=""           # Xray release 包名（按架构）
domain=""             # 用户域名
customPath=""         # WS 路径前缀（实际 WS 路径为 /${customPath}ws）
currentUUID=""        # 预留
XRAY_PORT=443         # Xray 前置监听端口（TLS）
WS_PORT=31297         # 本地 VLESS WS 入站端口（仅 127.0.0.1）
FALLBACK_PORT=31300   # Nginx 回落端口 http1.1（仅 127.0.0.1）
FALLBACK_H2_PORT=31302 # Nginx 回落端口 h2（仅 127.0.0.1）
totalProgress=1       # 步骤显示用

# ---------- 系统检查 / System checks ----------
# 必须 root 运行
checkRoot() {
    if [[ "$(id -u)" -ne 0 ]]; then
        die "请使用 root 运行 / Please run as root"
    fi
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
        *) echoContent yellow "警告: 未在 ${PRETTY_NAME:-$id $ver} (EL ${centosVersion}) 上充分测试，继续尝试 / Warning: untested version, continue anyway." ;;
    esac

    local arch
    arch=$(uname -m)
    case "${arch}" in
        x86_64|amd64) xrayArch="Xray-linux-64" ;;
        aarch64|arm64) xrayArch="Xray-linux-arm64-v8a" ;;
        *) die "不支持的架构 / Unsupported arch: ${arch}" ;;
    esac
}

# SELinux Enforcing 时切换为 Permissive（避免 Nginx/Xray 端口/证书访问问题）
checkSELinux() {
    if command -v getenforce >/dev/null 2>&1; then
        local s
        s=$(getenforce 2>/dev/null || true)
        if [[ "${s}" == "Enforcing" ]]; then
            echoContent yellow "检测到 SELinux Enforcing，临时切换为 Permissive 并写入配置 / SELinux is Enforcing; setting Permissive."
            setenforce 0 || true
            if [[ -f /etc/selinux/config ]]; then
                sed -i 's/^SELINUX=enforcing/SELINUX=permissive/i' /etc/selinux/config || true
            fi
        fi
    fi
}

# ---------- 工具函数 / Utilities ----------
# 生成随机字母数字字符串（用于默认路径前缀）
randomAlnum() {
    local len=${1:-12}
    # 避免 set -o pipefail 下 tr 被 SIGPIPE 中断导致脚本退出
    (LC_ALL=C tr -dc 'a-zA-Z0-9' </dev/urandom || true) | head -c "${len}"
}

# 生成随机 WS 路径前缀
initRandomPath() {
    customPath="$(randomAlnum 8)"
}

# 创建所需目录
ensureDirs() {
    mkdir -p "$XRAY_CONF_DIR" "$XRAY_TLS_DIR" "$XRAY_LOG_DIR" "$XRAY_SHARE_DIR" "$NGINX_WEB_ROOT" /etc/xray
    touch "$LOG_FILE"
}

# 读取已保存的安装元信息（domain/customPath/port）
loadMeta() {
    if [[ -f "$META_FILE" ]]; then
        # shellcheck disable=SC1090
        . "$META_FILE"
    fi
}

# 保存安装元信息
saveMeta() {
    cat >"$META_FILE" <<EOF
domain="${domain}"
customPath="${customPath}"
XRAY_PORT="${XRAY_PORT}"
EOF
    chmod 600 "$META_FILE"
}

# 初始化用户数据库文件
loadUsers() {
    if [[ ! -f "$USERS_DB" ]]; then
        mkdir -p /etc/xray
        printf '[]\n' >"$USERS_DB"
    fi
}

# 获取本机公网 IPv4（用于 DNS 对比提示）
getPublicIP() {
    local ip=""
    ip=$(curl -4 -s --max-time 5 https://api.ipify.org 2>/dev/null || true)
    if [[ -z "$ip" ]]; then
        ip=$(curl -4 -s --max-time 5 https://ipinfo.io/ip 2>/dev/null || true)
    fi
    printf '%s' "$ip"
}

# ---------- 依赖安装 / Dependencies ----------
installTools() {
    echoContent skyBlue "\n[1/${totalProgress}] 安装依赖 / Install dependencies"
    run dnf -y install epel-release || run yum -y install epel-release || true

    # 基础依赖：下载/解压/JSON/证书/端口检查/定时任务/二维码/防火墙/DNS 查询
    local pkgs=(curl wget tar unzip jq openssl socat lsof cronie qrencode firewalld bind-utils)
    for p in "${pkgs[@]}"; do
        if ! rpm -q "$p" >/dev/null 2>&1; then
            echoContent green " ---> 安装 $p"
            run dnf -y install "$p" || run yum -y install "$p" || echoContent yellow "     跳过 $p (可稍后手动安装)"
        fi
    done

    # 启用 crond（acme.sh 自动续期依赖）与 firewalld
    systemctl enable --now crond >/dev/null 2>&1 || systemctl enable --now cron >/dev/null 2>&1 || true
    systemctl enable --now firewalld >/dev/null 2>&1 || true
}

# ---------- Nginx ----------
# 安装 Nginx（使用 nginx.org 官方仓库）
installNginx() {
    echoContent skyBlue "\n[2/${totalProgress}] 安装 Nginx / Install Nginx"
    if command -v nginx >/dev/null 2>&1; then
        echoContent green " ---> Nginx 已安装 / Nginx already installed"
    else
        # official nginx repo for RHEL/Alma
        cat >/etc/yum.repos.d/nginx.repo <<'REPO'
[nginx-stable]
name=nginx stable repo
baseurl=http://nginx.org/packages/centos/$releasever/$basearch/
gpgcheck=1
enabled=1
gpgkey=https://nginx.org/keys/nginx_signing.key
module_hotfixes=true
REPO
        run dnf -y install nginx || run yum -y install nginx || die "Nginx 安装失败 / Nginx install failed"
    fi
    mkdir -p "$NGINX_CONF_DIR" "$NGINX_WEB_ROOT"
    systemctl enable nginx >/dev/null 2>&1 || true
    removeNginxDefaultConf
}

# 删除 nginx.org 默认 default.conf（避免与 80.conf 冲突）
removeNginxDefaultConf() {
    if [[ -f "${NGINX_CONF_DIR}/default.conf" ]]; then
        rm -f "${NGINX_CONF_DIR}/default.conf" >>"$LOG_FILE" 2>&1 || true
        echoContent yellow " ---> 已移除 Nginx 默认 default.conf（避免端口/站点冲突）"
    fi
}

# 写入 Nginx 配置：
# 1) 127.0.0.1:31300/31302 作为 Xray Vision 的回落伪装站
# 2) 0.0.0.0:80 处理 ACME challenge 并跳转到 HTTPS
# 注意：若已部署 WordPress，则保留/生成 PHP 版回落配置，避免覆盖冲突
writeNginxFallback() {
    # 若已存在 WordPress，使用 PHP 版回落站点配置
    if [[ -f "${NGINX_WEB_ROOT}/wp-config.php" ]]; then
        echoContent yellow " ---> 检测到 WordPress，写入 PHP 版 Nginx 回落配置"
        configureNginxForPHP
        # 仍确保 80 配置存在（ACME + 跳转）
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
        return 0
    fi

    # Fallback site for Xray VLESS TCP TLS (dest 31300 http1.1, 31302 h2)
    cat >"${NGINX_CONF_DIR}/alone.conf" <<EOF
server {
    listen 127.0.0.1:${FALLBACK_PORT} default_server;
    listen 127.0.0.1:${FALLBACK_H2_PORT} http2 default_server;
    server_name ${domain};
    root ${NGINX_WEB_ROOT};
    index index.html index.htm;

    location / {
        try_files \$uri \$uri/ =404;
    }

    add_header Strict-Transport-Security "max-age=15552000; preload" always;
}
EOF

    # Port 80: ACME challenge + redirect to https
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

    # 清理独立 LNMP 模式可能遗留的 443 配置（Xray 模式下 443 由 Xray 监听）
    rm -f "${NGINX_CONF_DIR}/alone_ssl.conf" 2>/dev/null || true
}

# 下载并部署伪装页面（从指定地址下载 index.zip 并解压到站点根目录）
# 说明：若已检测到 WordPress（wp-config.php 存在），则跳过覆盖，避免破坏站点
setupWebRoot() {
    local zipUrl="https://raw.githubusercontent.com/GuozhangLiao/others/refs/heads/master/index.zip"
    local tmpZip="/tmp/xray_camouflage_index.zip"

    echoContent skyBlue "部署伪装页面 / Deploy camouflage page"
    mkdir -p "$NGINX_WEB_ROOT"

    # 已安装 WordPress 时不覆盖站点文件
    if [[ -f "${NGINX_WEB_ROOT}/wp-config.php" ]]; then
        echoContent yellow " ---> 检测到 WordPress（wp-config.php 已存在），跳过伪装页面覆盖"
        return 0
    fi

    # 下载伪装页面压缩包
    if curl -L -s --retry 3 -o "$tmpZip" "$zipUrl"; then
        echoContent green " ---> 伪装页面下载完成 / Downloaded camouflage zip"
    elif wget -q -O "$tmpZip" "$zipUrl"; then
        echoContent green " ---> 伪装页面下载完成(wget) / Downloaded camouflage zip (wget)"
    else
        echoContent yellow " ---> 伪装页面下载失败，使用默认首页 / Download failed, using default index.html"
        rm -f "$tmpZip"
        if [[ ! -f "${NGINX_WEB_ROOT}/index.html" ]]; then
            cat >"${NGINX_WEB_ROOT}/index.html" <<'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>Welcome</title></head>
<body><h1>It works.</h1></body></html>
HTML
        fi
        return 0
    fi

    # 解压到站点根目录（覆盖同名文件）
    if unzip -o "$tmpZip" -d "$NGINX_WEB_ROOT" >>"$LOG_FILE" 2>&1; then
        echoContent green " ---> 伪装页面解压完成 / Camouflage page extracted to ${NGINX_WEB_ROOT}"
    else
        echoContent yellow " ---> 伪装页面解压失败，使用默认首页 / Unzip failed, using default index.html"
        if [[ ! -f "${NGINX_WEB_ROOT}/index.html" ]]; then
            cat >"${NGINX_WEB_ROOT}/index.html" <<'HTML'
<!doctype html><html><head><meta charset="utf-8"><title>Welcome</title></head>
<body><h1>It works.</h1></body></html>
HTML
        fi
    fi

    rm -f "$tmpZip"
}

# Nginx 启停/重载封装
handleNginx() {
    local action=$1
    if [[ "$action" == "start" ]]; then
        nginx -t >>"$LOG_FILE" 2>&1 || { nginx -t || true; die "Nginx 配置测试失败 / nginx -t failed"; }
        systemctl restart nginx >>"$LOG_FILE" 2>&1 || systemctl start nginx >>"$LOG_FILE" 2>&1
    elif [[ "$action" == "stop" ]]; then
        systemctl stop nginx >>"$LOG_FILE" 2>&1 || true
    elif [[ "$action" == "reload" ]]; then
        nginx -t >>"$LOG_FILE" 2>&1 && systemctl reload nginx >>"$LOG_FILE" 2>&1
    fi
}

# ---------- 域名与 DNS / Domain & DNS ----------
# 输入域名（若已有安装记录则可回车复用）
inputDomain() {
    if [[ -n "${domain:-}" ]]; then
        read -r -p "检测到已配置域名 ${domain}，回车保留 / Press Enter to keep, or input new: " newDomain
        if [[ -n "${newDomain}" ]]; then
            domain="$newDomain"
        fi
    else
        read -r -p "请输入解析到本机的域名 / Enter your domain (e.g. example.com): " domain
    fi
    [[ -n "$domain" ]] || die "域名不能为空 / Domain is required"
}

# 检查域名 DNS A 记录是否指向本机公网 IP
checkDNS() {
    echoContent skyBlue "\n[3/${totalProgress}] 检查域名 DNS / Check DNS"
    local dnsIP publicIP
    dnsIP=$(dig +short A "${domain}" @1.1.1.1 2>/dev/null | grep -E '^[0-9.]+' | head -1 || true)
    if [[ -z "$dnsIP" ]]; then
        dnsIP=$(dig +short A "${domain}" @8.8.8.8 2>/dev/null | grep -E '^[0-9.]+' | head -1 || true)
    fi
    publicIP=$(getPublicIP)
    echoContent white "  域名解析 IP / DNS IP : ${dnsIP:-<empty>}"
    echoContent white "  本机公网 IP / Local  : ${publicIP:-<empty>}"

    if [[ -z "$dnsIP" ]]; then
        die "无法解析域名，请先将 A 记录指向本机 / DNS not resolved. Point A record to this server."
    fi
    if [[ -n "$publicIP" && "$dnsIP" != "$publicIP" ]]; then
        echoContent yellow "DNS IP 与本机公网 IP 不一致。若使用 CDN(Cloudflare 橙云/代理)请确认；可选择继续。"
        read -r -p "继续? / Continue anyway? [y/N]: " yn
        [[ "${yn}" == "y" || "${yn}" == "Y" ]] || die "已取消 / Aborted"
    else
        echoContent green " ---> DNS 校验通过 / DNS OK"
    fi
}

# ---------- TLS (acme.sh) ----------
# 安装 acme.sh（用于申请/续期证书）
installAcme() {
    echoContent skyBlue "\n[4/${totalProgress}] 安装 acme.sh / Install acme.sh"
    if [[ -f "$HOME/.acme.sh/acme.sh" ]]; then
        echoContent green " ---> acme.sh 已安装"
        return 0
    fi
    run systemctl stop nginx || true
    # 确保 80 端口空闲（standalone 模式需要）
    if lsof -i:80 -sTCP:LISTEN -t >/dev/null 2>&1; then
        echoContent yellow "端口 80 被占用，尝试临时停止 nginx / Port 80 in use, stopping nginx temporarily"
        systemctl stop nginx >/dev/null 2>&1 || true
    fi
    curl -s https://get.acme.sh | sh -s email=admin@${domain} >>"$LOG_FILE" 2>&1 || die "acme.sh 安装失败 / acme.sh install failed"
    "$HOME/.acme.sh/acme.sh" --upgrade --auto-upgrade >>"$LOG_FILE" 2>&1 || true
    echoContent green " ---> acme.sh 安装完成"
}

# 申请证书并安装到 Xray 证书目录
issueCert() {
    echoContent skyBlue "\n[5/${totalProgress}] 申请 TLS 证书 / Issue TLS certificate"
    mkdir -p "$XRAY_TLS_DIR" "$NGINX_WEB_ROOT"

    local certKey="$HOME/.acme.sh/${domain}_ecc/${domain}.key"
    local certCer="$HOME/.acme.sh/${domain}_ecc/${domain}.cer"
    if [[ -s "$certKey" && -s "$certCer" ]]; then
        echoContent green " ---> 证书已存在，跳过申请 / Cert exists, skip"
    else
        # 使用 standalone 模式申请（会短暂停止 nginx 占用的 80 端口）
        systemctl stop nginx >/dev/null 2>&1 || true
        if lsof -i:80 -sTCP:LISTEN -t >/dev/null 2>&1; then
            local pid
            pid=$(lsof -i:80 -sTCP:LISTEN -t | head -1)
            echoContent yellow "端口 80 仍被 PID ${pid} 占用，请释放后重试 / Port 80 still in use by PID ${pid}"
            lsof -i:80 -sTCP:LISTEN || true
            die "Port 80 busy"
        fi
        "$HOME/.acme.sh/acme.sh" --set-default-ca --server letsencrypt >>"$LOG_FILE" 2>&1 || true
        "$HOME/.acme.sh/acme.sh" --issue -d "${domain}" --standalone --keylength ec-256 >>"$LOG_FILE" 2>&1 \
            || "$HOME/.acme.sh/acme.sh" --issue -d "${domain}" --standalone --keylength ec-256 --force >>"$LOG_FILE" 2>&1 \
            || die "证书申请失败，请检查域名解析和 80 端口 / Cert issue failed. Check DNS and port 80."
        echoContent green " ---> 证书申请成功 / Cert issued"
    fi

    # 安装证书到 Xray 目录，并设置续期后自动重启 Xray
    "$HOME/.acme.sh/acme.sh" --installcert -d "${domain}" --ecc \
        --fullchain-file "${XRAY_TLS_DIR}/${domain}.crt" \
        --key-file "${XRAY_TLS_DIR}/${domain}.key" \
        --pre-hook "systemctl stop nginx >/dev/null 2>&1 || true" \
        --post-hook "systemctl start nginx >/dev/null 2>&1 || true" \
        --reloadcmd "systemctl restart xray 2>/dev/null || true" >>"$LOG_FILE" 2>&1 \
        || die "证书安装失败 / Cert install failed"

    chmod 644 "${XRAY_TLS_DIR}/${domain}.crt"
    chmod 600 "${XRAY_TLS_DIR}/${domain}.key"
    echoContent green " ---> 证书已安装到 ${XRAY_TLS_DIR}/"
}

# 确保证书自动续期任务生效（acme.sh 会安装 cron；这里再确认 reloadcmd）
installCronTLS() {
    echoContent skyBlue "\n[6/${totalProgress}] 配置证书自动续期 / Setup cert auto-renew"
    "$HOME/.acme.sh/acme.sh" --installcert -d "${domain}" --ecc \
        --fullchain-file "${XRAY_TLS_DIR}/${domain}.crt" \
        --key-file "${XRAY_TLS_DIR}/${domain}.key" \
        --pre-hook "systemctl stop nginx >/dev/null 2>&1 || true" \
        --post-hook "systemctl start nginx >/dev/null 2>&1 || true" \
        --reloadcmd "systemctl restart xray 2>/dev/null || true" >>"$LOG_FILE" 2>&1 || true
    echoContent green " ---> acme.sh 自动续期已配置（续期后重启 Xray）"
}

# ---------- Xray 安装 / Xray install ----------
# 从 XTLS/Xray-core 官方 GitHub Releases 下载并安装
installXray() {
    echoContent skyBlue "\n[7/${totalProgress}] 安装 Xray-core / Install Xray-core"
    local version
    version=$(curl -s https://api.github.com/repos/XTLS/Xray-core/releases/latest | jq -r .tag_name 2>/dev/null || true)
    if [[ -z "$version" || "$version" == "null" ]]; then
        version="v24.12.31"
        echoContent yellow "无法获取最新版本，使用回退版本 ${version} / Fallback version ${version}"
    else
        echoContent green " ---> Xray 最新版本 / Latest: ${version}"
    fi

    local tmp
    tmp=$(mktemp -d)
    local url="https://github.com/XTLS/Xray-core/releases/download/${version}/${xrayArch}.zip"
    echoContent white "  下载: ${url}"
    curl -L -s -o "${tmp}/xray.zip" "$url" || die "Xray 下载失败 / Download failed"
    unzip -o "${tmp}/xray.zip" -d "${tmp}/xray" >>"$LOG_FILE" 2>&1 || die "Xray 解压失败 / Unzip failed"

    install -m 755 "${tmp}/xray/xray" "$XRAY_BIN"
    # 安装 geo 数据文件（路由规则可能用到）
    mkdir -p "$XRAY_SHARE_DIR"
    [[ -f "${tmp}/xray/geoip.dat" ]] && install -m 644 "${tmp}/xray/geoip.dat" "${XRAY_SHARE_DIR}/geoip.dat"
    [[ -f "${tmp}/xray/geosite.dat" ]] && install -m 644 "${tmp}/xray/geosite.dat" "${XRAY_SHARE_DIR}/geosite.dat"
    rm -rf "$tmp"
    echoContent green " ---> Xray 安装完成: $(${XRAY_BIN} version | head -1)"
}

# 创建 systemd 服务
installXrayService() {
    echoContent skyBlue "\n[8/${totalProgress}] 配置 Xray systemd 服务 / Setup systemd service"
    cat >/etc/systemd/system/xray.service <<EOF
[Unit]
Description=Xray Service
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=${XRAY_BIN} run -confdir ${XRAY_CONF_DIR}
Restart=on-failure
RestartPreventExitStatus=23
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >>"$LOG_FILE" 2>&1
    systemctl enable xray >>"$LOG_FILE" 2>&1
}

# ---------- 配置生成 / Config generation ----------
# 确保至少有一个用户
initUsers() {
    loadUsers
    local count
    count=$(jq 'length' "$USERS_DB" 2>/dev/null || echo 0)
    if [[ "$count" == "0" ]]; then
        local uuid name
        uuid=$(${XRAY_BIN} uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid)
        name="user-$(randomAlnum 4)"
        jq -n --arg uuid "$uuid" --arg name "$name" '[{"uuid":$uuid,"name":$name}]' >"$USERS_DB"
        echoContent green " ---> 已生成初始用户 / Initial user created: ${name}"
    fi
}

readFirstUserUUID() {
    jq -r '.[0].uuid' "$USERS_DB"
}

readFirstUserName() {
    jq -r '.[0].name // "user"' "$USERS_DB"
}

# 构造 VLESS TCP TLS Vision 客户端列表（flow: xtls-rprx-vision）
buildClientsVision() {
    jq -c '[.[] | {id:.uuid, flow:"xtls-rprx-vision", email:((.name // "user") + "-VLESS_TCP/TLS_Vision")}]' "$USERS_DB"
}

# 构造 VLESS WS 客户端列表
buildClientsWS() {
    jq -c '[.[] | {id:.uuid, email:((.name // "user") + "-VLESS_WS")}]' "$USERS_DB"
}

# 生成 Xray confdir 配置（多文件，便于维护）
# 关键点（与 v2ray-agent 保持一致）：
# - 02_VLESS_TCP_inbounds.json: 443 入口，TLS 由 Xray 终止，fallback 到 nginx(31300/31302) 和 WS(31297)
# - 03_VLESS_WS_inbounds.json:  127.0.0.1:31297 的 WS 入站，path=/customPath + "ws"
initXrayConfig() {
    echoContent skyBlue "\n[9/${totalProgress}] 生成 Xray 配置 / Generate Xray config"
    initUsers
    local clientsVision clientsWS
    clientsVision=$(buildClientsVision)
    clientsWS=$(buildClientsWS)

    # 00_log.json - 日志配置（对齐上游 install.sh：关闭 dnsLog）
    cat >"${XRAY_CONF_DIR}/00_log.json" <<EOF
{
  "log": {
    "error": "${XRAY_LOG_DIR}/error.log",
    "loglevel": "warning",
    "dnsLog": false
  }
}
EOF

    # 12_policy.json - 连接策略（对齐上游 install.sh：随机握手/空闲超时）
    local policyHandshake policyConnIdle
    policyHandshake=$((1 + RANDOM % 4))
    policyConnIdle=$((250 + RANDOM % 51))
    cat >"${XRAY_CONF_DIR}/12_policy.json" <<EOF
{
  "policy": {
    "levels": {
      "0": {
        "handshake": ${policyHandshake},
        "connIdle": ${policyConnIdle}
      }
    }
  }
}
EOF

    # 02_VLESS_TCP_inbounds.json - VLESS TCP TLS Vision 前置入站（443）
    # fallbacks: 默认回落到 nginx 伪装站；/customPathws 回落到本地 WS 入站
    cat >"${XRAY_CONF_DIR}/02_VLESS_TCP_inbounds.json" <<EOF
{
  "inbounds": [
    {
      "port": ${XRAY_PORT},
      "protocol": "vless",
      "tag": "VLESSTCP",
      "settings": {
        "clients": ${clientsVision},
        "decryption": "none",
        "fallbacks": [
          {"dest": ${FALLBACK_PORT}, "xver": 0},
          {"alpn": "h2", "dest": ${FALLBACK_H2_PORT}, "xver": 0},
          {"path": "/${customPath}ws", "dest": ${WS_PORT}, "xver": 1}
        ]
      },
      "streamSettings": {
        "network": "tcp",
        "security": "tls",
        "tlsSettings": {
          "rejectUnknownSni": true,
          "minVersion": "1.2",
          "certificates": [
            {
              "certificateFile": "${XRAY_TLS_DIR}/${domain}.crt",
              "keyFile": "${XRAY_TLS_DIR}/${domain}.key",
              "ocspStapling": 3600
            }
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    }
  ]
}
EOF

    # 03_VLESS_WS_inbounds.json - VLESS WS 入站（仅本地监听，由 443 fallback 转入）
    cat >"${XRAY_CONF_DIR}/03_VLESS_WS_inbounds.json" <<EOF
{
  "inbounds": [
    {
      "port": ${WS_PORT},
      "listen": "127.0.0.1",
      "protocol": "vless",
      "tag": "VLESSWS",
      "settings": {
        "clients": ${clientsWS},
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "acceptProxyProtocol": true,
          "path": "/${customPath}ws"
        }
      }
    }
  ]
}
EOF

    # 09_routing.json - 基础路由（私网直连）
    cat >"${XRAY_CONF_DIR}/09_routing.json" <<'EOF'
{
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "direct"
      }
    ]
  }
}
EOF

    # 10_outbounds.json - 默认出站
    cat >"${XRAY_CONF_DIR}/10_outbounds.json" <<'EOF'
{
  "outbounds": [
    {"protocol": "freedom", "tag": "direct"},
    {"protocol": "blackhole", "tag": "block"}
  ]
}
EOF

    echoContent green " ---> 配置已生成 / Config generated at ${XRAY_CONF_DIR}"
}

# ---------- 防火墙 / Firewall ----------
openFirewall() {
    echoContent skyBlue "\n[10/${totalProgress}] 配置防火墙 / Configure firewall"
    if systemctl is-active --quiet firewalld 2>/dev/null; then
        firewall-cmd --permanent --add-port=80/tcp >>"$LOG_FILE" 2>&1 || true
        firewall-cmd --permanent --add-port=443/tcp >>"$LOG_FILE" 2>&1 || true
        firewall-cmd --reload >>"$LOG_FILE" 2>&1 || true
        echoContent green " ---> firewalld 已放行 80/443"
    else
        echoContent yellow " ---> firewalld 未运行，跳过（请确保云安全组放行 80/443）"
    fi
}

# ---------- 服务启动 / Service control ----------
startAll() {
    echoContent skyBlue "\nStart/Restart services"
    nginx -t >>"$LOG_FILE" 2>&1 || { nginx -t || true; die "Nginx 配置错误 / Nginx config error"; }
    systemctl restart nginx >>"$LOG_FILE" 2>&1 || die "Nginx 启动失败 / Nginx start failed"
    echoContent green " ---> Nginx 已启动"

    # 若已安装 PHP-FPM（LNMP 模块），一并重启
    if command -v php-fpm >/dev/null 2>&1 || systemctl list-unit-files --type=service 2>/dev/null | grep -q 'php.*fpm'; then
        detectPhpFpm 2>/dev/null || true
        systemctl restart "${PHP_FPM_SERVICE:-php-fpm}" >>"$LOG_FILE" 2>&1 || true
    fi

    # 若已安装 vsftpd（FTP 模块），一并重启
    if systemctl list-unit-files --type=service 2>/dev/null | grep -q '^vsftpd.service'; then
        systemctl restart vsftpd >>"$LOG_FILE" 2>&1 || true
        echoContent green " ---> vsftpd 已启动"
    fi


    # Xray: restart only when installed (LNMP-only mode has no Xray)
    if [[ -x "${XRAY_BIN}" ]] || systemctl list-unit-files --type=service 2>/dev/null | grep -q '^xray.service'; then
        systemctl restart xray >>"$LOG_FILE" 2>&1 || {
            echoContent red "Xray 启动失败，请手动执行以下命令查看错误："
            echoContent yellow "  ${XRAY_BIN} run -confdir ${XRAY_CONF_DIR}"
            ${XRAY_BIN} run -confdir ${XRAY_CONF_DIR} &
            local pid=$!
            sleep 1
            kill $pid >/dev/null 2>&1 || true
            die "Xray start failed"
        }
        sleep 1
        if systemctl is-active --quiet xray; then
            echoContent green " ---> Xray 已启动"
        else
            die "Xray 未处于运行状态 / Xray not running"
        fi
    else
        echoContent yellow " ---> Xray not installed, skip (OK for LNMP-only)"
    fi
}

# ---------- 账号展示 / Account display ----------
showAccounts() {
    loadMeta
    loadUsers
    if [[ -z "${domain:-}" || ! -f "$USERS_DB" ]]; then
        die "未检测到安装信息 / No installation found"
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
    echoContent white "日志 / Log         : ${LOG_FILE}"
    echo

    local count
    count=$(jq 'length' "$USERS_DB")
    local i
    for ((i=0; i<count; i++)); do
        local uuid name email
        uuid=$(jq -r ".[$i].uuid" "$USERS_DB")
        name=$(jq -r ".[$i].name" "$USERS_DB")
        email="${name}-VLESS_WS"

        # VLESS WS TLS 分享链接
        local vlessWsLink="vless://${uuid}@${domain}:${XRAY_PORT}?encryption=none&security=tls&type=ws&host=${domain}&sni=${domain}&fp=chrome&path=%2F${customPath}ws#${email}"
        # 同架构附带的 Vision 链接（前置协议，保留展示）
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

# ---------- 用户管理 / User management ----------
# 添加用户（批量录入，最后统一写入并重启 Xray）
addUser() {
    loadMeta
    loadUsers
    [[ -n "${domain:-}" ]] || die "未检测到安装信息 / Not installed"

    local countInput userCount
    read -r -p "要添加几个用户? [1] / How many users to add? [1]: " countInput
    countInput="${countInput:-1}"
    [[ "${countInput}" =~ ^[0-9]+$ ]] || { echoContent red "输入无效，请输入正整数 / Invalid input, please enter a positive integer"; return 1; }
    userCount=$((10#${countInput}))
    if (( userCount < 1 )); then
        echoContent red "用户数量必须 >= 1 / User count must be >= 1"
        return 1
    fi

    local -a newNames=()
    local -a newUUIDs=()
    local i name inputUUID uuid
    for ((i=1; i<=userCount; i++)); do
        echoContent skyBlue "\n--- 录入第 ${i}/${userCount} 个用户 / Enter user ${i}/${userCount} ---"

        while true; do
            read -r -p "输入用户名(留空自动生成) / User name (empty=auto): " name
            if [[ -z "$name" ]]; then
                name="user-$(randomAlnum 4)"
            fi
            if jq -e --arg n "$name" '.[] | select(.name==$n)' "$USERS_DB" >/dev/null 2>&1; then
                echoContent red "用户名已存在于现有用户中 / User already exists: ${name}"
                continue
            fi
            local dupName="false"
            local existingName
            if (( ${#newNames[@]} > 0 )); then
                for existingName in "${newNames[@]}"; do
                    if [[ "${existingName}" == "${name}" ]]; then
                        dupName="true"
                        break
                    fi
                done
            fi
            if [[ "${dupName}" == "true" ]]; then
                echoContent red "用户名与本批次录入重复 / Duplicate in current batch: ${name}"
                continue
            fi
            break
        done

        while true; do
            read -r -p "输入自定义 UUID(留空自动生成) / Custom UUID (empty=auto): " inputUUID
            if [[ -z "${inputUUID}" ]]; then
                uuid=$(${XRAY_BIN} uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid)
            else
                if [[ ! "${inputUUID}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
                    echoContent red "UUID 格式无效 / Invalid UUID format: ${inputUUID}"
                    continue
                fi
                uuid="${inputUUID}"
            fi

            if jq -e --arg u "$uuid" '.[] | select(.uuid==$u)' "$USERS_DB" >/dev/null 2>&1; then
                echoContent red "UUID 已存在于现有用户中 / UUID already exists: ${uuid}"
                continue
            fi
            local dupUUID="false"
            local existingUUID
            if (( ${#newUUIDs[@]} > 0 )); then
                for existingUUID in "${newUUIDs[@]}"; do
                    if [[ "${existingUUID}" == "${uuid}" ]]; then
                        dupUUID="true"
                        break
                    fi
                done
            fi
            if [[ "${dupUUID}" == "true" ]]; then
                echoContent red "UUID 与本批次录入重复 / Duplicate UUID in current batch: ${uuid}"
                continue
            fi
            break
        done

        newNames+=("${name}")
        newUUIDs+=("${uuid}")
        echoContent green " ---> 已记录待添加用户: ${name} (${uuid})"
    done

    local tmp batchJson
    batchJson='[]'
    for ((i=0; i<${#newNames[@]}; i++)); do
        batchJson=$(printf '%s' "$batchJson" | jq --arg name "${newNames[$i]}" --arg uuid "${newUUIDs[$i]}" '. + [{"uuid":$uuid,"name":$name}]')
    done

    tmp=$(mktemp)
    jq --argjson newUsers "$batchJson" '. + $newUsers' "$USERS_DB" >"$tmp"
    mv "$tmp" "$USERS_DB"

    initXrayConfig
    systemctl restart xray >>"$LOG_FILE" 2>&1

    echoContent green "\n ---> 已新增 ${#newNames[@]} 个用户 / Added ${#newNames[@]} user(s):"
    for ((i=0; i<${#newNames[@]}; i++)); do
        echoContent white "  - ${newNames[$i]} (${newUUIDs[$i]})"
    done
    showAccounts
}

# 删除用户（至少保留一个；按序号多选并确认）
removeUser() {
    loadMeta
    loadUsers
    [[ -n "${domain:-}" ]] || die "未检测到安装信息 / Not installed"
    local count
    count=$(jq 'length' "$USERS_DB")
    if [[ "$count" -le 1 ]]; then
        echoContent red "当前仅有 ${count} 个用户，不能执行删除操作 / Only ${count} user exists, cannot delete."
        return 0
    fi

    echoContent yellow "现有用户 / Existing users:"
    local i name uuid
    for ((i=0; i<count; i++)); do
        name=$(jq -r ".[$i].name" "$USERS_DB")
        uuid=$(jq -r ".[$i].uuid" "$USERS_DB")
        echoContent white "  [$((i+1))] ${name} (${uuid})"
    done

    local input
    read -r -p "请输入要删除的用户序号(多个用英文逗号分隔) / Enter user indexes to remove (comma-separated): " input
    input=${input// /}
    [[ -n "${input}" ]] || { echoContent red "未输入序号 / No index entered"; return 0; }
    [[ "${input}" =~ ^[0-9]+(,[0-9]+)*$ ]] || { echoContent red "输入格式无效，请使用逗号分隔的序号 / Invalid format, use comma-separated indexes"; return 0; }

    local -a indexes=()
    local -a seen=()
    local idx
    IFS=',' read -r -a rawIndexes <<< "${input}"
    for idx in "${rawIndexes[@]}"; do
        [[ -n "${idx}" ]] || continue
        if (( idx < 1 || idx > count )); then
            echoContent red "序号超出范围 / Index out of range: ${idx}"
            return 0
        fi
        if [[ " ${seen[*]} " == *" ${idx} "* ]]; then
            continue
        fi
        seen+=("${idx}")
        indexes+=("$((idx-1))")
    done

    if (( ${#indexes[@]} == 0 )); then
        echoContent red "未选择有效用户 / No valid users selected"
        return 0
    fi
    if (( ${#indexes[@]} >= count )); then
        echoContent red "至少保留一个用户，不能删除全部用户 / Must keep at least one user"
        return 0
    fi

    echoContent yellow "将删除以下用户 / Users to delete:"
    local targetIndex targetName targetUUID
    local -a deletedNames=()
    for targetIndex in "${indexes[@]}"; do
        targetName=$(jq -r ".[$targetIndex].name" "$USERS_DB")
        targetUUID=$(jq -r ".[$targetIndex].uuid" "$USERS_DB")
        echoContent white "  [$((targetIndex+1))] ${targetName} (${targetUUID})"
        deletedNames+=("${targetName}")
    done

    local confirm
    read -r -p "确认删除以上用户? [y/N]: " confirm
    if [[ "${confirm}" != "y" && "${confirm}" != "Y" ]]; then
        echoContent yellow "已取消删除 / Cancelled"
        return 0
    fi

    local delJson
    delJson=$(printf '%s\n' "${indexes[@]}" | jq -s 'map(tonumber)')
    local tmp
    tmp=$(mktemp)
    jq --argjson del "$delJson" '[ . as $a | range(0;length) as $i | select(($del|index($i))|not) | $a[$i] ]' "$USERS_DB" >"$tmp"
    mv "$tmp" "$USERS_DB"

    initXrayConfig
    systemctl restart xray >>"$LOG_FILE" 2>&1

    echoContent green " ---> 已删除用户 / Deleted users:"
    for name in "${deletedNames[@]}"; do
        echoContent white "  - ${name}"
    done
}
# ---------- 更新 / 卸载 / Update & uninstall ----------
# 更新 Xray 内核到最新稳定版（manual=交互确认，auto=自动升级）
updateXrayCore() {
    local mode="${1:-manual}"
    echoContent skyBlue "\n更新 Xray 内核 / Update Xray-core"
    if [[ ! -x "$XRAY_BIN" ]]; then
        die "Xray 未安装 / Xray not installed"
    fi
    if [[ -z "${xrayArch:-}" ]]; then
        checkSystem
    fi

    local localVersionLine localVersion latestVersion latestVersionNormalized localVersionNormalized
    localVersionLine=$($XRAY_BIN version 2>/dev/null | head -1 || true)
    localVersion=$(printf '%s\n' "$localVersionLine" | awk '{for(i=1;i<=NF;i++){if($i ~ /^v?[0-9]+(\.[0-9]+)+$/){gsub(/^v/,"",$i); print $i; exit}}}')
    [[ -n "$localVersion" ]] || localVersion="unknown"

    latestVersion=$(curl -s https://api.github.com/repos/XTLS/Xray-core/releases/latest | jq -r .tag_name 2>/dev/null || true)
    [[ -n "$latestVersion" && "$latestVersion" != "null" ]] || die "无法获取最新版本 / Cannot fetch latest version"
    latestVersionNormalized="${latestVersion#v}"
    localVersionNormalized="${localVersion#v}"

    echoContent white "  本地版本 / Local version : ${localVersion}"
    echoContent white "  最新版本 / Latest version: ${latestVersionNormalized}"

    if [[ "$localVersionNormalized" != "unknown" && "$localVersionNormalized" == "$latestVersionNormalized" ]]; then
        echoContent green " ---> 当前已是最新版本，无需升级 / Already up to date, no upgrade needed"
        return 0
    fi

    if [[ "$localVersionNormalized" == "unknown" ]]; then
        echoContent yellow " ---> 无法识别本地版本号，将按升级流程处理 / Cannot detect local version, continue with upgrade flow"
    else
        echoContent yellow " ---> 检测到新版本可升级 / New version available"
    fi

    if [[ "${mode}" != "auto" ]]; then
        read -r -p "是否升级到 ${latestVersionNormalized}? / Upgrade to ${latestVersionNormalized}? [y/N]: " confirmUpgrade
        if [[ "${confirmUpgrade}" != "y" && "${confirmUpgrade}" != "Y" ]]; then
            echoContent yellow " ---> 已取消升级 / Upgrade cancelled"
            return 0
        fi
    else
        echoContent yellow " ---> 自动更新模式：开始升级到 ${latestVersionNormalized} / Auto mode: upgrading to ${latestVersionNormalized}"
    fi

    local tmp
    tmp=$(mktemp -d)
    local url="https://github.com/XTLS/Xray-core/releases/download/${latestVersion}/${xrayArch}.zip"
    curl -L -s -o "${tmp}/xray.zip" "$url" || die "下载失败 / Download failed"
    unzip -o "${tmp}/xray.zip" -d "${tmp}/xray" >>"$LOG_FILE" 2>&1 || die "解压失败 / Unzip failed"
    systemctl stop xray >>"$LOG_FILE" 2>&1 || true
    install -m 755 "${tmp}/xray/xray" "$XRAY_BIN"
    [[ -f "${tmp}/xray/geoip.dat" ]] && install -m 644 "${tmp}/xray/geoip.dat" "${XRAY_SHARE_DIR}/geoip.dat"
    [[ -f "${tmp}/xray/geosite.dat" ]] && install -m 644 "${tmp}/xray/geosite.dat" "${XRAY_SHARE_DIR}/geosite.dat"
    rm -rf "$tmp"
    systemctl start xray >>"$LOG_FILE" 2>&1 || die "Xray 启动失败 / Xray failed to start"

    local afterVersionLine afterVersion
    afterVersionLine=$($XRAY_BIN version 2>/dev/null | head -1 || true)
    afterVersion=$(printf '%s\n' "$afterVersionLine" | awk '{for(i=1;i<=NF;i++){if($i ~ /^v?[0-9]+(\.[0-9]+)+$/){gsub(/^v/,"",$i); print $i; exit}}}')
    [[ -n "$afterVersion" ]] || afterVersion="$afterVersionLine"
    echoContent green " ---> 更新完成 / Updated"
    echoContent white "  before: ${localVersion}"
    echoContent white "  after : ${afterVersion}"
}

# 设置 Xray 内核自动更新（cron）
setupXrayAutoUpdate() {
    echoContent skyBlue "\n设置 Xray 内核自动更新 / Setup Xray auto-update"
    if ! command -v crontab >/dev/null 2>&1 && ! systemctl list-unit-files --type=service 2>/dev/null | grep -q '^crond\.service'; then
        installTools
    fi
    systemctl enable --now crond >/dev/null 2>&1 || systemctl enable --now cron >/dev/null 2>&1 || true

    aliasInstall
    if [[ ! -f "${XRAY_SCRIPT_INSTALL_PATH}" ]]; then
        die "未找到脚本安装副本：${XRAY_SCRIPT_INSTALL_PATH} / Script copy not found"
    fi

    local cronSchedule cronInput
    cronSchedule="30 4 * * 0"
    echoContent white "默认计划：每周一次（周日 04:30）/ Default: weekly (Sun 04:30)"
    echoContent white "Cron 表达式默认：${cronSchedule}"
    read -r -p "输入自定义 cron 表达式(留空使用默认): " cronInput
    if [[ -n "${cronInput}" ]]; then
        cronSchedule="${cronInput}"
    fi

    cat >"${XRAY_AUTO_UPDATE_CRON}" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
${cronSchedule} root ${XRAY_SCRIPT_INSTALL_PATH} update --auto >> ${XRAY_AUTO_UPDATE_LOG} 2>&1
EOF
    chmod 644 "${XRAY_AUTO_UPDATE_CRON}"
    systemctl restart crond >/dev/null 2>&1 || systemctl restart cron >/dev/null 2>&1 || true

    echoContent green " ---> 已设置 Xray 内核自动更新 / Auto-update enabled"
    echoContent white "  cron 文件: ${XRAY_AUTO_UPDATE_CRON}"
    echoContent white "  执行计划: ${cronSchedule}"
    echoContent white "  执行命令: ${XRAY_SCRIPT_INSTALL_PATH} update --auto"
    echoContent white "  日志文件: ${XRAY_AUTO_UPDATE_LOG}"
}

# 取消 Xray 内核自动更新（cron）
removeXrayAutoUpdate() {
    echoContent skyBlue "\n取消 Xray 内核自动更新 / Remove Xray auto-update"
    if [[ -f "${XRAY_AUTO_UPDATE_CRON}" ]]; then
        rm -f "${XRAY_AUTO_UPDATE_CRON}"
        systemctl restart crond >/dev/null 2>&1 || systemctl restart cron >/dev/null 2>&1 || true
        echoContent green " ---> 已取消 Xray 内核自动更新 / Auto-update disabled"
    else
        echoContent yellow " ---> 未检测到自动更新任务 / No auto-update cron found"
    fi
}

# 更新 Xray 内核菜单
updateXray() {
    echoContent skyBlue "\n更新 Xray 内核 / Update Xray-core"
    echoContent white "  [1] 立即检查并手动更新 / Check and update now (manual)"
    echoContent white "  [2] 设置自动更新（计划任务，每周一次默认）/ Enable auto-update (cron, weekly default)"
    echoContent white "  [3] 取消自动更新 / Disable auto-update"
    echoContent white "  [0] 返回 / Back"
    read -r -p "请选择 / Select: " updateChoice
    case "${updateChoice}" in
        1) updateXrayCore "manual" ;;
        2) setupXrayAutoUpdate ;;
        3) removeXrayAutoUpdate ;;
        0) return 0 ;;
        *) echoContent red "无效选项 / Invalid choice" ;;
    esac
}

# 卸载 Xray（保留 Nginx，避免影响站点）
uninstallAll() {
    echoContent yellow "将卸载 Xray 配置与服务（Nginx 保留）。/ Will remove Xray service & config (Nginx kept)."
    read -r -p "确认卸载? / Confirm uninstall? [y/N]: " yn
    [[ "${yn}" == "y" || "${yn}" == "Y" ]] || return 0
    systemctl stop xray >>"$LOG_FILE" 2>&1 || true
    systemctl disable xray >>"$LOG_FILE" 2>&1 || true
    rm -f /etc/systemd/system/xray.service
    systemctl daemon-reload >>"$LOG_FILE" 2>&1 || true
    rm -rf /etc/xray "$XRAY_LOG_DIR"
    rm -f "$XRAY_BIN"
    echoContent green " ---> Xray 已卸载 / Xray removed"
}

# ---------- 一键安装流程 / Install flow ----------
installAll() {
    totalProgress=11
    checkRoot
    checkSystem
    checkSELinux
    ensureDirs
    loadMeta

    installTools
    installNginx

    inputDomain
    checkDNS

    installAcme
    issueCert
    installCronTLS

    installXray
    installXrayService

    # WS 路径前缀（实际路径为 /${customPath}ws；不能以 ws 结尾，避免与分流冲突）
    if [[ -z "${customPath:-}" ]]; then
        echoContent yellow "自定义 WS 路径前缀（留空随机，不要以 ws 结尾） / Custom path prefix (empty=random, must NOT end with 'ws'):"
        read -r -p "path: " inputPath
        if [[ -z "${inputPath}" ]]; then
            initRandomPath
        else
            if [[ "${inputPath}" == *ws ]]; then
                die "路径不能以 ws 结尾 / Path must not end with 'ws'"
            fi
            customPath="${inputPath}"
        fi
    else
        echoContent green " ---> 使用已有路径 / Using existing path: ${customPath}"
    fi
    echoContent white "  WS Path = /${customPath}ws"

    saveMeta
    initXrayConfig

    writeNginxFallback
    setupWebRoot
    openFirewall
    startAll
    aliasInstall
    showAccounts

    echoContent green "\n安装完成 / Install complete."
    echoContent white "日志文件 / Log: ${LOG_FILE}"
}


# ---------- LNMP / WordPress（可选模块）----------
# 说明：
# - Nginx 已由 Xray 流程安装，本模块复用现有 Nginx（回落站点 127.0.0.1:31300/31302）
# - 启用 PHP-FPM 后，可在同一域名部署 WordPress
# - 443 端口由 Xray(VLESS TCP TLS Vision) 占用；普通网页流量通过 Xray 回落到 Nginx 127.0.0.1:31300
# - 推荐版本：MariaDB 10.11 LTS，PHP 8.3（适配 AlmaLinux 8/9/10 + WordPress）
# - 若未检测到 Xray，会自动切换为“独立 LNMP 模式”（Nginx 直接监听 80/443）

MARIADB_VERSION="10.11"          # MariaDB LTS（推荐）
MARIADB_DATADIR="/data/mysql"    # MariaDB 数据目录（自定义）
PHP_VERSION="8.3"                # PHP 8.3（WordPress 推荐）
WP_SITE_DIR="${NGINX_WEB_ROOT}"  # 部署到 Xray 回落站点根目录（同域名）
WP_DB_NAME="wordpress"
WP_DB_USER="wpuser"
WP_DB_HOST="localhost"
PHP_FPM_SERVICE="php-fpm"
PHP_FPM_SOCK="/run/php-fpm/www.sock"
LNMP_STANDALONE="false"          # true=独立 LNMP（无 Xray）；false=复用 Xray 回落架构

# 部署 LNMP 前检测 Nginx/Xray 环境，决定使用回落模式还是独立模式
checkNginxForLNMP() {
    echoContent skyBlue "\n[LNMP] 环境检测（Nginx / Xray）"

    # 检测 Nginx
    if command -v nginx >/dev/null 2>&1; then
        local nginxVer
        nginxVer=$(nginx -v 2>&1 | awk -F'/' '{print $2}')
        echoContent green " ---> 已检测到 Nginx: ${nginxVer:-installed}"
        if systemctl is-active --quiet nginx 2>/dev/null; then
            echoContent green " ---> Nginx 服务运行中"
        else
            echoContent yellow " ---> Nginx 已安装但当前未运行"
        fi
        # 显示关键端口占用（便于判断冲突）
        if command -v ss >/dev/null 2>&1; then
            local listen80 listen443
            listen80=$(ss -ltnp 2>/dev/null | grep -E ':80\s' | awk '{print $4}' | head -3 | tr '\n' ' ' || true)
            listen443=$(ss -ltnp 2>/dev/null | grep -E ':443\s' | awk '{print $4}' | head -3 | tr '\n' ' ' || true)
            [[ -n "$listen80" ]] && echoContent white "     80 端口监听: ${listen80}"
            [[ -n "$listen443" ]] && echoContent white "     443 端口监听: ${listen443}"
        fi
    else
        echoContent yellow " ---> 未检测到 Nginx，将自动安装"
    fi

    # 检测 Xray（决定是否走回落架构）
    local hasXray="false"
    if [[ -x "${XRAY_BIN}" ]] || systemctl list-unit-files --type=service 2>/dev/null | grep -q '^xray.service'; then
        hasXray="true"
    fi
    if [[ -d "${XRAY_CONF_DIR}" ]] && ls "${XRAY_CONF_DIR}"/*.json >/dev/null 2>&1; then
        hasXray="true"
    fi

    if [[ "${hasXray}" == "true" ]]; then
        LNMP_STANDALONE="false"
        echoContent green " ---> 检测到 Xray，将复用 Xray 443 回落架构（Nginx 仅监听 127.0.0.1:${FALLBACK_PORT}/${FALLBACK_H2_PORT}）"
        # 检查回落端口是否被非 nginx 占用
        if command -v ss >/dev/null 2>&1; then
            local fbOcc
            fbOcc=$(ss -ltnp 2>/dev/null | grep -E ":(${FALLBACK_PORT}|${FALLBACK_H2_PORT})\\s" | grep -v nginx | head -1 || true)
            if [[ -n "$fbOcc" ]]; then
                echoContent yellow " ---> 警告：回落端口 ${FALLBACK_PORT}/${FALLBACK_H2_PORT} 被非 Nginx 进程占用，请确认"
                echoContent white "     ${fbOcc}"
            fi
        fi
    else
        LNMP_STANDALONE="true"
        echoContent yellow " ---> 未检测到 Xray：将使用独立 LNMP 模式（Nginx 直接监听 80/443，不依赖 Xray 回落）"
        echoContent yellow "     如需“同域名由 Xray 443 回落到 WordPress”的架构，请先执行菜单 [01] 安装 Xray。"
        read -r -p "未检测到 Xray，仍按独立 LNMP 模式继续? [y/N]: " yn
        [[ "${yn}" == "y" || "${yn}" == "Y" ]] || die "已取消 / Aborted"
    fi
}

setupStandaloneTLS() {
    [[ "${LNMP_STANDALONE}" == "true" ]] || return 0

    echoContent skyBlue "\n[LNMP] 独立模式：配置 TLS 证书（Let's Encrypt / acme.sh）"
    if [[ -z "${domain:-}" ]]; then
        read -r -p "请输入用于申请 TLS 的域名（留空则跳过 TLS，仅 HTTP）: " domain
    else
        read -r -p "用于 TLS 的域名（回车保留 ${domain}，输入 0 跳过 TLS）: " newDomain
        if [[ "${newDomain}" == "0" ]]; then
            echoContent yellow " ---> 已选择跳过 TLS（仅 HTTP）"
            return 0
        fi
        [[ -n "${newDomain}" ]] && domain="$newDomain"
    fi
    if [[ -z "${domain:-}" ]]; then
        echoContent yellow " ---> 未提供域名，跳过 TLS（仅 HTTP）"
        return 0
    fi

    checkDNS

    # 安装 acme.sh（不重启 xray）
    if [[ ! -f "$HOME/.acme.sh/acme.sh" ]]; then
        echoContent white "  安装 acme.sh..."
        run systemctl stop nginx || true
        if lsof -i:80 -sTCP:LISTEN -t >/dev/null 2>&1; then
            echoContent yellow "端口 80 被占用，尝试临时停止 nginx / Port 80 in use, stopping nginx temporarily"
            systemctl stop nginx >/dev/null 2>&1 || true
        fi
        curl -s https://get.acme.sh | sh -s email=admin@${domain} >>"$LOG_FILE" 2>&1 || die "acme.sh 安装失败 / acme.sh install failed"
        "$HOME/.acme.sh/acme.sh" --upgrade --auto-upgrade >>"$LOG_FILE" 2>&1 || true
    else
        echoContent green " ---> acme.sh 已安装"
    fi

    mkdir -p "$XRAY_TLS_DIR" "$NGINX_WEB_ROOT"
    local certKey="$HOME/.acme.sh/${domain}_ecc/${domain}.key"
    local certCer="$HOME/.acme.sh/${domain}_ecc/${domain}.cer"
    if [[ -s "$certKey" && -s "$certCer" ]]; then
        echoContent green " ---> 证书已存在，跳过申请 / Cert exists, skip"
    else
        # 申请证书前确保 80 空闲（standalone）
        systemctl stop nginx >/dev/null 2>&1 || true
        if lsof -i:80 -sTCP:LISTEN -t >/dev/null 2>&1; then
            local pid
            pid=$(lsof -i:80 -sTCP:LISTEN -t | head -1)
            echoContent yellow "端口 80 仍被 PID ${pid} 占用，请释放后重试 / Port 80 still in use by PID ${pid}"
            lsof -i:80 -sTCP:LISTEN || true
            die "Port 80 busy"
        fi
        "$HOME/.acme.sh/acme.sh" --set-default-ca --server letsencrypt >>"$LOG_FILE" 2>&1 || true
        "$HOME/.acme.sh/acme.sh" --issue -d "${domain}" --standalone --keylength ec-256 >>"$LOG_FILE" 2>&1 \
            || "$HOME/.acme.sh/acme.sh" --issue -d "${domain}" --standalone --keylength ec-256 --force >>"$LOG_FILE" 2>&1 \
            || die "证书申请失败，请检查域名解析和 80 端口 / Cert issue failed. Check DNS and port 80."
        echoContent green " ---> 证书申请成功 / Cert issued"
    fi

    # 安装证书到本地目录（续期时先停 nginx 释放 80 端口，签发后重载 nginx）
    "$HOME/.acme.sh/acme.sh" --installcert -d "${domain}" --ecc \
        --fullchain-file "${XRAY_TLS_DIR}/${domain}.crt" \
        --key-file "${XRAY_TLS_DIR}/${domain}.key" \
        --pre-hook "systemctl stop nginx >/dev/null 2>&1 || true" \
        --post-hook "systemctl start nginx >/dev/null 2>&1 || true" \
        --reloadcmd "systemctl reload nginx 2>/dev/null || systemctl restart nginx 2>/dev/null || true" >>"$LOG_FILE" 2>&1 \
        || die "证书安装失败 / Cert install failed"
    chmod 644 "${XRAY_TLS_DIR}/${domain}.crt"
    chmod 600 "${XRAY_TLS_DIR}/${domain}.key"
    echoContent green " ---> 证书已安装（续期后自动重载 Nginx）"
}

# 检测 PHP-FPM 服务名与 socket（兼容 Remi）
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

# 配置 MariaDB 数据目录（默认 /data/mysql）
# 说明：仅改变 datadir，socket 保持 /var/lib/mysql/mysql.sock 以兼容 localhost 客户端
configureMariaDBDatadir() {
    local target="${MARIADB_DATADIR:-/data/mysql}"
    local defaultDatadir="/var/lib/mysql"

    echoContent skyBlue "\n[LNMP] 配置 MariaDB 数据目录 / Configure MariaDB datadir: ${target}"
    mkdir -p "${target}"
    chown mysql:mysql "${target}" >>"$LOG_FILE" 2>&1 || true
    chmod 750 "${target}" >>"$LOG_FILE" 2>&1 || true

    # 已在目标目录则仅确保配置存在
    local activeDatadir=""
    activeDatadir=$(mysql -NBe "SELECT @@datadir;" 2>/dev/null || true)
    activeDatadir="${activeDatadir%/}"
    local targetNorm="${target%/}"

    if [[ -n "${activeDatadir}" && "${activeDatadir}" == "${targetNorm}" ]]; then
        echoContent green " ---> MariaDB 数据目录已是 ${target}"
        return 0
    fi

    # 目标已有 mysql 系统库则直接切换配置；否则迁移默认数据
    if [[ ! -d "${target}/mysql" ]]; then
        systemctl stop mariadb >>"$LOG_FILE" 2>&1 || true
        if [[ -d "${defaultDatadir}/mysql" ]]; then
            echoContent white "  迁移数据 ${defaultDatadir} -> ${target} ..."
            cp -a "${defaultDatadir}/." "${target}/" >>"$LOG_FILE" 2>&1 || die "MariaDB 数据迁移失败 / datadir migration failed"
        else
            echoContent white "  初始化 MariaDB 数据目录 ${target} ..."
            mariadb-install-db --user=mysql --datadir="${target}" >>"$LOG_FILE" 2>&1 \
                || mysql_install_db --user=mysql --datadir="${target}" >>"$LOG_FILE" 2>&1 \
                || true
        fi
    fi

    mkdir -p /etc/my.cnf.d
    cat >/etc/my.cnf.d/99-z-datadir.cnf <<EOF
[mysqld]
datadir=${target}
socket=/var/lib/mysql/mysql.sock

[client]
socket=/var/lib/mysql/mysql.sock
EOF

    # 确保 socket 目录与权限
    mkdir -p /var/lib/mysql
    chown mysql:mysql /var/lib/mysql >>"$LOG_FILE" 2>&1 || true
    chown -R mysql:mysql "${target}" >>"$LOG_FILE" 2>&1 || true
    chmod 750 "${target}" >>"$LOG_FILE" 2>&1 || true

    systemctl restart mariadb >>"$LOG_FILE" 2>&1 || die "MariaDB 重启失败（datadir 切换后），请检查日志 / MariaDB restart failed after datadir change"
    echoContent green " ---> MariaDB 数据目录已设置为 ${target}（socket 保持 /var/lib/mysql/mysql.sock）"
}

# 获取已安装 MariaDB/MySQL 版本号
getInstalledMariaDBVersion() {
    local ver=""
    ver=$(mariadb --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    if [[ -z "$ver" ]]; then
        ver=$(mysql --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
    fi
    printf '%s' "$ver"
}

# 备份并卸载不匹配的 MariaDB/MySQL（安装目标版本前）
removeMismatchedMariaDB() {
    local installedVer="$1"
    local backupDir="/root/mariadb-backup-$(date +%Y%m%d_%H%M%S)"
    local doBackup="n"
    echoContent yellow " ---> 检测到已安装 MariaDB/MySQL 版本 ${installedVer}，与目标 ${MARIADB_VERSION} 不匹配"
    echoContent yellow "     将卸载旧版本后安装 MariaDB ${MARIADB_VERSION}（官方仓库）"
    read -r -p "确认卸载旧版本并继续安装 MariaDB ${MARIADB_VERSION}? [y/N]: " yn
    [[ "${yn}" == "y" || "${yn}" == "Y" ]] || die "已取消 / Aborted"

    read -r -p "是否备份旧 MariaDB 数据/配置到 ${backupDir}? [Y/n]: " bk
    if [[ -z "${bk}" || "${bk}" == "y" || "${bk}" == "Y" ]]; then
        doBackup="y"
    fi

    systemctl stop mariadb >>"$LOG_FILE" 2>&1 || true
    systemctl stop mysqld >>"$LOG_FILE" 2>&1 || true
    systemctl stop mysql >>"$LOG_FILE" 2>&1 || true

    if [[ "${doBackup}" == "y" ]]; then
        mkdir -p "$backupDir"
        # 备份常见数据目录（若存在）
        for d in /var/lib/mysql "${MARIADB_DATADIR:-/data/mysql}"; do
            if [[ -d "$d" ]]; then
                local base
                base=$(basename "$d")
                echoContent white "  备份 ${d} -> ${backupDir}/${base}"
                cp -a "$d" "${backupDir}/${base}" >>"$LOG_FILE" 2>&1 || true
            fi
        done
        [[ -d /etc/my.cnf.d ]] && cp -a /etc/my.cnf.d "${backupDir}/my.cnf.d" >>"$LOG_FILE" 2>&1 || true
        [[ -f /etc/my.cnf ]] && cp -a /etc/my.cnf "${backupDir}/my.cnf" >>"$LOG_FILE" 2>&1 || true
        echoContent green " ---> 旧 MariaDB/MySQL 数据/配置已备份到 ${backupDir}"
    else
        echoContent yellow " ---> 已跳过备份（按用户选择）"
    fi

    # 卸载发行版/官方包（尽量覆盖常见包名）
    local pkgs=()
    while read -r p; do [[ -n "$p" ]] && pkgs+=("$p"); done < <(rpm -qa --qf '%{NAME}\n' | grep -E '^(MariaDB|mariadb-server|mariadb|mysql-server|mysql|galera)' | grep -vE '^(php-|perl-)' || true)
    if [[ ${#pkgs[@]} -gt 0 ]]; then
        echoContent white "  卸载旧包: ${pkgs[*]}"
        run dnf -y remove "${pkgs[@]}" || run yum -y remove "${pkgs[@]}" || true
    fi

    # 清理冲突的 repo 配置（后续重新写入目标版本）
    rm -f /etc/yum.repos.d/MariaDB.repo >>"$LOG_FILE" 2>&1 || true
    echoContent green " ---> 旧 MariaDB/MySQL 已卸载"
}

# 安装 MariaDB（官方仓库，默认 10.11 LTS）
installMariaDB() {
    echoContent skyBlue "\n[LNMP] 安装 MariaDB ${MARIADB_VERSION}"

    # 检测已安装版本：版本匹配则跳过安装；不匹配则备份并卸载后重装
    if command -v mariadb >/dev/null 2>&1 || command -v mysql >/dev/null 2>&1 || rpm -qa | grep -qE '^(MariaDB-server|mariadb-server|mysql-server)'; then
        local installedVer
        installedVer=$(getInstalledMariaDBVersion)
        if [[ -n "$installedVer" && "$installedVer" == ${MARIADB_VERSION}.* ]]; then
            echoContent green " ---> 已安装 MariaDB ${installedVer}（匹配目标 ${MARIADB_VERSION}），跳过重装"
            systemctl enable --now mariadb >>"$LOG_FILE" 2>&1 || systemctl enable --now mysqld >>"$LOG_FILE" 2>&1 || true
            configureMariaDBDatadir
            return 0
        fi
        if [[ -z "$installedVer" ]]; then
            installedVer="unknown"
        fi
        removeMismatchedMariaDB "$installedVer"
    fi

    cat >/etc/yum.repos.d/MariaDB.repo <<EOF
[mariadb]
name = MariaDB
baseurl = https://mirror.mariadb.org/yum/${MARIADB_VERSION}/rhel/${centosVersion}/x86_64
gpgkey=https://mirror.mariadb.org/yum/RPM-GPG-KEY-MariaDB
gpgcheck=1
enabled=1
EOF
    # aarch64 仓库路径修正
    if [[ "$(uname -m)" == "aarch64" || "$(uname -m)" == "arm64" ]]; then
        sed -i "s#x86_64#aarch64#g" /etc/yum.repos.d/MariaDB.repo
    fi

    # 避免与发行版 MariaDB 模块冲突（AlmaLinux 8/9）
    run dnf -y module reset mariadb || true
    run dnf -y module disable mariadb || true

    run dnf -y install MariaDB-server MariaDB-client || run yum -y install MariaDB-server MariaDB-client || die "MariaDB 安装失败 / MariaDB install failed"
    systemctl enable --now mariadb >>"$LOG_FILE" 2>&1 || die "MariaDB 启动失败 / MariaDB start failed"
    configureMariaDBDatadir
    echoContent green " ---> MariaDB ${MARIADB_VERSION} 已安装并启动"
}

# 获取 MariaDB root 执行命令（兼容无密码/已有 .my.cnf/交互输入密码）
resolveMariaDBRootCmd() {
    MARIADB_ROOT_CMD=()
    if mysql -uroot -e "SELECT 1" >/dev/null 2>&1; then
        MARIADB_ROOT_CMD=(mysql -uroot)
        return 0
    fi
    if [[ -f /root/.my.cnf ]] && mysql --defaults-file=/root/.my.cnf -e "SELECT 1" >/dev/null 2>&1; then
        MARIADB_ROOT_CMD=(mysql --defaults-file=/root/.my.cnf)
        return 0
    fi

    echoContent yellow " ---> 无法自动登录 MariaDB root（可能已设置密码且 /root/.my.cnf 不存在）"
    echoContent yellow "     请输入 MariaDB root 密码以继续（输入将隐藏）"
    local inputRootPass=""
    read -r -s -p "MariaDB root password: " inputRootPass
    echo
    [[ -n "$inputRootPass" ]] || return 1
    umask 077
    cat >/root/.my.cnf <<EOF
[client]
user=root
password="${inputRootPass}"
EOF
    chmod 600 /root/.my.cnf
    if mysql --defaults-file=/root/.my.cnf -e "SELECT 1" >/dev/null 2>&1; then
        MARIADB_ROOT_CMD=(mysql --defaults-file=/root/.my.cnf)
        return 0
    fi
    return 1
}

# MariaDB 基础安全加固（非交互优先，必要时提示 root 密码）
secureMariaDB() {
    echoContent skyBlue "\n[LNMP] MariaDB 基础安全加固"

    local canPasswordless="false"
    if mysql -uroot -e "SELECT 1" >/dev/null 2>&1; then
        canPasswordless="true"
        MARIADB_ROOT_CMD=(mysql -uroot)
    else
        resolveMariaDBRootCmd || die "无法登录 MariaDB root，无法继续加固/创建数据库 / Cannot login MariaDB root"
    fi

    if [[ "$canPasswordless" == "true" ]]; then
        local rootPass
        rootPass="$(randomAlnum 20)"
        "${MARIADB_ROOT_CMD[@]}" <<SQL >>"$LOG_FILE" 2>&1 || true
ALTER USER 'root'@'localhost' IDENTIFIED BY '${rootPass}';
DELETE FROM mysql.user WHERE User='';
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');
DROP DATABASE IF EXISTS test;
DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';
FLUSH PRIVILEGES;
SQL
        umask 077
        cat >/root/.my.cnf <<EOF
[client]
user=root
password="${rootPass}"
EOF
        chmod 600 /root/.my.cnf
        MARIADB_ROOT_CMD=(mysql --defaults-file=/root/.my.cnf)
        echoContent green " ---> MariaDB 已加固（root 密码已设置，已移除匿名用户/测试库/远程 root）"
        echoContent green " ---> root 凭据已保存到 /root/.my.cnf（chmod 600）"
    else
        # 已有凭据：执行幂等清理（不覆盖 root 密码）
        "${MARIADB_ROOT_CMD[@]}" <<SQL >>"$LOG_FILE" 2>&1 || true
DELETE FROM mysql.user WHERE User='';
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');
DROP DATABASE IF EXISTS test;
DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';
FLUSH PRIVILEGES;
SQL
        echoContent green " ---> MariaDB 基础清理已完成（保留现有 root 凭据）"
    fi

    # 防御性加固：仅监听本机（WordPress/PHP 本机连接）
    mkdir -p /etc/my.cnf.d
    cat >/etc/my.cnf.d/99-z-hardening.cnf <<'EOF'
[mysqld]
bind-address = 127.0.0.1
local-infile = 0
symbolic-links = 0
EOF
    systemctl restart mariadb >>"$LOG_FILE" 2>&1 || echoContent yellow " ---> MariaDB 重启失败，请检查 /etc/my.cnf.d/99-z-hardening.cnf"
    echoContent green " ---> 已写入 MariaDB 本机监听加固（bind-address=127.0.0.1）"
}

# 安装 PHP（Remi，默认 8.3）及 WordPress 常用扩展
installPHP() {
    echoContent skyBlue "\n[LNMP] 安装 PHP ${PHP_VERSION}（Remi）"
    run dnf -y install epel-release || true
    run dnf -y install "https://rpms.remirepo.net/enterprise/remi-release-${centosVersion}.rpm" || true
    run dnf -y module reset php -y || true
    run dnf -y module enable "php:remi-${PHP_VERSION}" -y || true

    local pkgs=(
        php php-fpm php-mysqlnd php-cli php-common php-gd php-xml php-mbstring
        php-curl php-zip php-intl php-opcache php-json php-pecl-imagick
    )
    run dnf -y install "${pkgs[@]}" || run yum -y install "${pkgs[@]}" || die "PHP 安装失败 / PHP install failed"

    detectPhpFpm

    # php.ini 基础安全加固与调优
    local phpIni="/etc/php.ini"
    [[ -f "$phpIni" ]] || phpIni="$(php --ini 2>/dev/null | awk -F': ' '/Loaded Configuration File/{print $2}')"
    if [[ -n "${phpIni}" && -f "${phpIni}" ]]; then
        sed -i 's/^[; ]*expose_php *=.*/expose_php = Off/i' "$phpIni" || true
        sed -i 's/^[; ]*cgi.fix_pathinfo *=.*/cgi.fix_pathinfo=0/i' "$phpIni" || true
        sed -i 's/^[; ]*upload_max_filesize *=.*/upload_max_filesize = 64M/i' "$phpIni" || true
        sed -i 's/^[; ]*post_max_size *=.*/post_max_size = 64M/i' "$phpIni" || true
        sed -i 's/^[; ]*max_execution_time *=.*/max_execution_time = 120/i' "$phpIni" || true
        sed -i 's/^[; ]*memory_limit *=.*/memory_limit = 256M/i' "$phpIni" || true
        # 禁用高风险函数（如业务需要可在 php.ini 手动调整）
        if grep -qE '^[; ]*disable_functions *=' "$phpIni"; then
            sed -i 's/^[; ]*disable_functions *=.*/disable_functions = exec,shell_exec,system,passthru,popen,proc_open,pcntl_exec,show_source/i' "$phpIni" || true
        else
            echo 'disable_functions = exec,shell_exec,system,passthru,popen,proc_open,pcntl_exec,show_source' >> "$phpIni"
        fi
    fi

    # 将 php-fpm pool 运行用户/组对齐为 nginx
    local pool="/etc/php-fpm.d/www.conf"
    [[ -f "$pool" ]] || pool="/etc/opt/remi/php${PHP_VERSION//./}/php-fpm.d/www.conf"
    if [[ -f "$pool" ]]; then
        sed -i 's/^user = .*/user = nginx/' "$pool" || true
        sed -i 's/^group = .*/group = nginx/' "$pool" || true
        sed -i 's/^;*listen.owner = .*/listen.owner = nginx/' "$pool" || true
        sed -i 's/^;*listen.group = .*/listen.group = nginx/' "$pool" || true
        sed -i 's/^;*listen.mode = .*/listen.mode = 0660/' "$pool" || true
        sed -i 's/^;*listen.acl_users = .*/;listen.acl_users = apache,nginx/' "$pool" || true
    fi

    systemctl enable --now "${PHP_FPM_SERVICE}" >>"$LOG_FILE" 2>&1 || systemctl enable --now php-fpm >>"$LOG_FILE" 2>&1 || die "PHP-FPM 启动失败 / PHP-FPM start failed"
    detectPhpFpm
    echoContent green " ---> PHP ${PHP_VERSION} / PHP-FPM 已安装并启动（${PHP_FPM_SERVICE}）"
}

# 配置 Nginx 支持 PHP/WordPress
# - Xray 模式：监听 127.0.0.1:31300/31302 作为 Xray 回落站点
# - 独立模式：监听 80/443（无 Xray 时），便于仅部署 LNMP 的场景
configureNginxForPHP() {
    detectPhpFpm
    loadMeta
    local serverName="${domain:-_}"

    if [[ "${LNMP_STANDALONE}" == "true" ]]; then
        echoContent skyBlue "\n[LNMP] 配置 Nginx 支持 PHP/WordPress（独立模式：80/443）"
        local certFile="${XRAY_TLS_DIR}/${serverName}.crt"
        local keyFile="${XRAY_TLS_DIR}/${serverName}.key"
        local hasCert="false"
        [[ -s "$certFile" && -s "$keyFile" ]] && hasCert="true"

        if [[ "${hasCert}" == "true" ]]; then
            # 独立模式 + 已有证书：80 跳转 HTTPS，443 提供站点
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

    location ~* \\.(js|css|png|jpg|jpeg|gif|ico|svg|webp|woff|woff2|ttf|eot)$ {
        expires 30d;
        access_log off;
        try_files \$uri =404;
    }

    # 拦截敏感文件
    location ~* /(wp-config\\.php|readme\\.html|license\\.txt|xmlrpc\\.php)$ {
        deny all;
    }
    location ~ /\\. {
        deny all;
    }
    location ~* /(?:uploads|files)/.*\\.php$ {
        deny all;
    }

    location ~ \\.php$ {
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
            echoContent green " ---> 已启用 80(跳转)+443(HTTPS)"
        else
            # 独立模式无证书：仅 HTTP 站点
            cat >"${NGINX_CONF_DIR}/alone.conf" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${serverName};
    root ${WP_SITE_DIR};
    index index.php index.html index.htm;

    # 基础安全响应头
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

    location ~* \\.(js|css|png|jpg|jpeg|gif|ico|svg|webp|woff|woff2|ttf|eot)$ {
        expires 30d;
        access_log off;
        try_files \$uri =404;
    }

    # 拦截敏感文件
    location ~* /(wp-config\\.php|readme\\.html|license\\.txt|xmlrpc\\.php)$ {
        deny all;
    }
    location ~ /\\. {
        deny all;
    }
    location ~* /(?:uploads|files)/.*\\.php$ {
        deny all;
    }

    location ~ \\.php$ {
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
            echoContent yellow " ---> 未检测到证书，仅启用 80(HTTP)。如需 HTTPS 请先配置证书后重载 Nginx。"
        fi
        # 独立模式不使用 80.conf 跳转模板，避免冲突
        rm -f "${NGINX_CONF_DIR}/80.conf" 2>/dev/null || true
    else
        echoContent skyBlue "\n[LNMP] 配置 Nginx 支持 PHP/WordPress（Xray 回落站点）"
        cat >"${NGINX_CONF_DIR}/alone.conf" <<EOF
server {
    listen 127.0.0.1:${FALLBACK_PORT} default_server;
    listen 127.0.0.1:${FALLBACK_H2_PORT} http2 default_server;
    server_name ${serverName};
    root ${WP_SITE_DIR};
    index index.php index.html index.htm;

    # 基础安全响应头
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Strict-Transport-Security "max-age=15552000; preload" always;

    client_max_body_size 64m;

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~* \\.(js|css|png|jpg|jpeg|gif|ico|svg|webp|woff|woff2|ttf|eot)$ {
        expires 30d;
        access_log off;
        try_files \$uri =404;
    }

    # 拦截敏感文件
    location ~* /(wp-config\\.php|readme\\.html|license\\.txt|xmlrpc\\.php)$ {
        deny all;
    }
    location ~ /\\. {
        deny all;
    }
    location ~* /(?:uploads|files)/.*\\.php$ {
        deny all;
    }

    location ~ \\.php$ {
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
        # Xray 模式下确保 80.conf 存在（ACME + 跳转）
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
        # 清理独立模式可能遗留的 SSL 配置
        rm -f "${NGINX_CONF_DIR}/alone_ssl.conf" 2>/dev/null || true
    fi

    removeNginxDefaultConf
    nginx -t >>"$LOG_FILE" 2>&1 || { nginx -t || true; die "Nginx PHP 配置测试失败（nginx -t）"; }
    systemctl reload nginx >>"$LOG_FILE" 2>&1 || systemctl restart nginx >>"$LOG_FILE" 2>&1 || true
    if [[ "${LNMP_STANDALONE}" == "true" ]]; then
        echoContent green " ---> Nginx 独立站点配置完成（PHP/WordPress）"
    else
        echoContent green " ---> Nginx PHP 回落站点配置完成"
    fi
}

# 校验数据库标识符（库名/用户名）
validateDbIdentifier() {
    local name="$1"
    local label="$2"
    [[ -n "$name" ]] || die "${label} 不能为空 / ${label} cannot be empty"
    [[ "$name" =~ ^[A-Za-z0-9_]{1,64}$ ]] || die "${label} 仅允许字母/数字/下划线，长度 1-64 / ${label} allows [A-Za-z0-9_], length 1-64: ${name}"
}

# 创建 WordPress 数据库与用户
createWordPressDB() {
    echoContent skyBlue "\n[LNMP] 创建 WordPress 数据库"
    local dbName dbUser dbPass
    dbName="${WP_DB_NAME}"
    dbUser="${WP_DB_USER}"
    dbPass="$(randomAlnum 20)"

    read -r -p "DB name [${dbName}]: " input
    [[ -n "$input" ]] && dbName="$input"
    read -r -p "DB user [${dbUser}]: " input
    [[ -n "$input" ]] && dbUser="$input"
    validateDbIdentifier "$dbName" "DB name"
    validateDbIdentifier "$dbUser" "DB user"

    resolveMariaDBRootCmd || die "无法登录 MariaDB root，无法创建数据库 / Cannot login MariaDB root"

    "${MARIADB_ROOT_CMD[@]}" <<SQL >>"$LOG_FILE" 2>&1 || die "创建数据库失败 / Create DB failed"
CREATE DATABASE IF NOT EXISTS \`${dbName}\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${dbUser}'@'localhost' IDENTIFIED BY '${dbPass}';
ALTER USER '${dbUser}'@'localhost' IDENTIFIED BY '${dbPass}';
GRANT ALL PRIVILEGES ON \`${dbName}\`.* TO '${dbUser}'@'localhost';
FLUSH PRIVILEGES;
SQL

    WP_DB_NAME="$dbName"
    WP_DB_USER="$dbUser"
    WP_DB_PASS="$dbPass"
    echoContent green " ---> 数据库已创建：${WP_DB_NAME}（用户：${WP_DB_USER}）"
}

# 下载并配置 WordPress（可直接进入网页安装向导上线）
installWordPress() {
    echoContent skyBlue "\n[LNMP] 安装 WordPress"
    loadMeta
    [[ -n "${domain:-}" ]] || read -r -p "Enter site domain: " domain
    [[ -n "${domain:-}" ]] || die "Domain required"

    mkdir -p "$WP_SITE_DIR"
    if [[ -f "${WP_SITE_DIR}/wp-config.php" ]]; then
        echoContent yellow "检测到 wp-config.php 已存在，跳过 WordPress 下载与配置（如需重装请先清理目录）"
        return 0
    fi

    createWordPressDB

    local tmp
    tmp=$(mktemp -d)
    echoContent white "  正在下载 WordPress..."
    curl -L -s -o "${tmp}/wordpress.tar.gz" "https://wordpress.org/latest.tar.gz" || die "WordPress 下载失败 / WordPress download failed"
    tar -xzf "${tmp}/wordpress.tar.gz" -C "${tmp}" >>"$LOG_FILE" 2>&1 || die "WordPress 解压失败 / WordPress extract failed"

    cp -a "${tmp}/wordpress/." "${WP_SITE_DIR}/"
    rm -rf "$tmp"

    # 生成 wp-config.php
    cp "${WP_SITE_DIR}/wp-config-sample.php" "${WP_SITE_DIR}/wp-config.php"
    sed -i "s/database_name_here/${WP_DB_NAME}/" "${WP_SITE_DIR}/wp-config.php"
    sed -i "s/username_here/${WP_DB_USER}/" "${WP_SITE_DIR}/wp-config.php"
    sed -i "s/password_here/${WP_DB_PASS}/" "${WP_SITE_DIR}/wp-config.php"
    sed -i "s/localhost/${WP_DB_HOST}/" "${WP_SITE_DIR}/wp-config.php"

    # 填充安全 salts（优先官方 API，本地 openssl 兜底）
    local salts
    salts=$(curl -fsSL https://api.wordpress.org/secret-key/1.1/salt/ 2>/dev/null || true)
    if [[ -n "$salts" ]] && echo "$salts" | grep -q "define('AUTH_KEY'"; then
        local tmpPy
        tmpPy=$(mktemp /tmp/wp_salts_XXXXXX.py)
        cat >"$tmpPy" <<'PY'
import sys, re
path = sys.argv[1]
salts = sys.stdin.read()
s = open(path, encoding='utf-8', errors='ignore').read()
block = r"(define\(\s*'AUTH_KEY'[\s\S]*?define\(\s*'NONCE_SALT'[\s\S]*?\);\s*)"
if re.search(block, s):
    open(path, 'w', encoding='utf-8').write(re.sub(block, salts.rstrip() + "\n", s, count=1))
PY
        printf '%s\n' "$salts" | python3 "$tmpPy" "${WP_SITE_DIR}/wp-config.php" >>"$LOG_FILE" 2>&1 || true
        rm -f "$tmpPy"
    else
        for key in AUTH_KEY SECURE_AUTH_KEY LOGGED_IN_KEY NONCE_KEY AUTH_SALT SECURE_AUTH_SALT LOGGED_IN_SALT NONCE_SALT; do
            local val
            val=$(openssl rand -base64 48 | tr -d '\n' | sed "s/'/\"/g")
            sed -i "s|define( '${key}', 'put your unique phrase here' );|define( '${key}', '${val}' );|" "${WP_SITE_DIR}/wp-config.php" || true
        done
    fi

    # 强制 HTTPS（适配 Xray 回落）并写入基础加固配置
    cat >>"${WP_SITE_DIR}/wp-config.php" <<'PHP'

// --- Added by install script (HTTPS behind Xray fallback / hardening) ---
if (isset($_SERVER['HTTP_X_FORWARDED_PROTO']) && $_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') {
    $_SERVER['HTTPS'] = 'on';
}
if (!defined('FORCE_SSL_ADMIN')) {
    define('FORCE_SSL_ADMIN', true);
}
define('FS_METHOD', 'direct');
define('DISALLOW_FILE_EDIT', true);
PHP

    # 设置目录/文件权限（2775/664 兼容 FTP+PHP-FPM 共享组写入，避免后续 FTP 冲突）
    chown -R nginx:nginx "${WP_SITE_DIR}"
    find "${WP_SITE_DIR}" -type d -exec chmod 2775 {} \;
    find "${WP_SITE_DIR}" -type f -exec chmod 664 {} \;
    chmod 640 "${WP_SITE_DIR}/wp-config.php" || true

    echoContent green " ---> WordPress 已部署到 ${WP_SITE_DIR}"
    if [[ "${LNMP_STANDALONE}" == "true" && ( ! -s "${XRAY_TLS_DIR}/${domain}.crt" || ! -s "${XRAY_TLS_DIR}/${domain}.key" ) ]]; then
        echoContent green " ---> 请访问 http://${domain}/ 完成 WordPress 网页安装向导"
    else
        echoContent green " ---> 请访问 https://${domain}/ 完成 WordPress 网页安装向导"
    fi
}

# 基础安全加固（SELinux 上下文 / fail2ban sshd 防护）
hardenBasics() {
    echoContent skyBlue "\n[LNMP] 基础安全加固"
    # SELinux Web 目录上下文（启用时）
    if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null)" != "Disabled" ]]; then
        run dnf -y install policycoreutils-python-utils || true
        semanage fcontext -a -t httpd_sys_content_t "${WP_SITE_DIR}(/.*)?" >>"$LOG_FILE" 2>&1 || true
        semanage fcontext -a -t httpd_sys_rw_content_t "${WP_SITE_DIR}/wp-content(/.*)?" >>"$LOG_FILE" 2>&1 || true
        restorecon -Rv "${WP_SITE_DIR}" >>"$LOG_FILE" 2>&1 || true
        setsebool -P httpd_can_network_connect 1 >>"$LOG_FILE" 2>&1 || true
        setsebool -P httpd_can_network_connect_db 1 >>"$LOG_FILE" 2>&1 || true
        echoContent green " ---> SELinux Web 上下文/布尔值已设置"
    fi

    # fail2ban（可选但推荐）
    if ! command -v fail2ban-client >/dev/null 2>&1; then
        run dnf -y install fail2ban || true
    fi
    if command -v fail2ban-client >/dev/null 2>&1; then
        mkdir -p /etc/fail2ban/jail.d
        cat >/etc/fail2ban/jail.d/sshd.local <<'EOF'
[sshd]
enabled = true
maxretry = 3
findtime = 10m
bantime = 1h
# 逐步增加重复攻击者的封禁时间
bantime.increment = true
bantime.factor = 1
bantime.maxtime = 1w
EOF
        # recidive：重复攻击 IP 长期封禁（24h 内被封禁 3 次 -> 封禁 7 天，封禁所有端口）
        cat >/etc/fail2ban/jail.d/recidive.local <<'EOF'
[recidive]
enabled = true
logpath = /var/log/fail2ban.log
banaction = %(banaction_allports)s
bantime = 7d
findtime = 1d
maxretry = 3
EOF
        systemctl enable --now fail2ban >>"$LOG_FILE" 2>&1 || true
        echoContent green " ---> fail2ban 已启用（sshd 基础防护 + recidive 长期封禁）"
    else
        echoContent yellow " ---> fail2ban 未安装成功，跳过"
    fi
}

# 一键安装 LNMP + WordPress（可选模块）
installLNMPWordPress() {
    checkRoot
    checkSystem
    checkSELinux
    ensureDirs
    loadMeta

    echoContent skyBlue "\n============================================================"
    echoContent green "  LNMP + WordPress 一键部署（可选）"
    echoContent white  "  Nginx：复用现有 | MariaDB：${MARIADB_VERSION} LTS | PHP：${PHP_VERSION}"
    echoContent white  "  有 Xray 时走 443 回落；无 Xray 时自动切换独立模式并配置 TLS"
    echoContent skyBlue "============================================================"
    read -r -p "确认开始安装 LNMP + WordPress? [y/N]: " yn
    [[ "${yn}" == "y" || "${yn}" == "Y" ]] || return 0

    # 部署前检测 Nginx/Xray 环境（支持仅部署 LNMP 的场景）
    checkNginxForLNMP

    installTools
    # 独立模式（无 Xray）下先申请 TLS 证书，后续 Nginx 将启用 443
    setupStandaloneTLS
    openFirewall
    installNginx
    installMariaDB
    secureMariaDB
    installPHP
    installWordPress
    configureNginxForPHP
    hardenBasics

    # 可选：安装 FTP（vsftpd + FTPS），用于 WordPress 文件上传/维护
    read -r -p "是否安装 FTP 文件服务（vsftpd + FTPS，推荐生产使用）? [y/N]: " ynFtp
    if [[ "${ynFtp}" == "y" || "${ynFtp}" == "Y" ]]; then
        installVsftpd
    else
        echoContent yellow " ---> 已跳过 FTP 安装（需要时可执行菜单 [12] 或命令 ftp）"
    fi

    detectPhpFpm
    systemctl restart "${PHP_FPM_SERVICE}" >>"$LOG_FILE" 2>&1 || systemctl restart php-fpm >>"$LOG_FILE" 2>&1 || true
    systemctl restart mariadb >>"$LOG_FILE" 2>&1 || true
    nginx -t >>"$LOG_FILE" 2>&1 && systemctl reload nginx >>"$LOG_FILE" 2>&1 || true

    echoContent green "\nLNMP + WordPress 部署完成"
    echoContent white "站点目录     : ${WP_SITE_DIR}"
    echoContent white "数据库名     : ${WP_DB_NAME}"
    echoContent white "数据库用户   : ${WP_DB_USER}"
    echoContent white "数据库密码   : ${WP_DB_PASS}"
    echoContent white "MariaDB 数据目录 : ${MARIADB_DATADIR:-/data/mysql}"
    echoContent white "MariaDB root 凭据 : /root/.my.cnf"
    if [[ "${LNMP_STANDALONE}" == "true" ]]; then
        echoContent yellow "当前为独立 LNMP 模式（未检测到 Xray）。"
        if [[ -s "${XRAY_TLS_DIR}/${domain:-_}.crt" && -s "${XRAY_TLS_DIR}/${domain:-_}.key" ]]; then
            echoContent yellow "请访问：https://${domain}/ 完成 WordPress 安装向导（TLS 已配置）。"
        else
            echoContent yellow "请访问：http://${domain:-<服务器IP>}/ 完成 WordPress 安装向导（当前未配置 TLS）。"
        fi
    else
        echoContent yellow "请访问：https://${domain}/ 完成 WordPress 安装向导。"
    fi
    echoContent yellow "安全提示：完成 WP 初始化后请设置强密码，并保持主题/插件及时更新。"
}

# 仅安装 LNMP（不部署 WordPress）
installLNMPOnly() {
    checkRoot
    checkSystem
    checkSELinux
    ensureDirs
    loadMeta
    echoContent skyBlue "\n============================================================"
    echoContent green "  仅安装 LNMP（不部署 WordPress）"
    echoContent white  "  Nginx: 复用现有 | MariaDB: ${MARIADB_VERSION} LTS | PHP: ${PHP_VERSION}"
    echoContent skyBlue "============================================================"
    read -r -p "确认开始安装 LNMP? [y/N]: " yn
    [[ "${yn}" == "y" || "${yn}" == "Y" ]] || return 0

    # 部署前检测 Nginx/Xray 环境（支持仅部署 LNMP 的场景）
    checkNginxForLNMP

    installTools
    # 独立模式（无 Xray）下先申请 TLS 证书，后续 Nginx 将启用 443
    setupStandaloneTLS
    openFirewall
    installNginx
    installMariaDB
    secureMariaDB
    installPHP
    configureNginxForPHP
    hardenBasics

    # 可选：安装 FTP（vsftpd + FTPS），用于站点文件上传/维护
    read -r -p "是否安装 FTP 文件服务（vsftpd + FTPS，推荐生产使用）? [y/N]: " ynFtp
    if [[ "${ynFtp}" == "y" || "${ynFtp}" == "Y" ]]; then
        installVsftpd
    else
        echoContent yellow " ---> 已跳过 FTP 安装（需要时可执行菜单 [12] 或命令 ftp）"
    fi

    systemctl restart "${PHP_FPM_SERVICE}" >>"$LOG_FILE" 2>&1 || systemctl restart php-fpm >>"$LOG_FILE" 2>&1 || true
    nginx -t >>"$LOG_FILE" 2>&1 && systemctl reload nginx >>"$LOG_FILE" 2>&1 || true
    echoContent green "\nLNMP 安装完成"
    echoContent white "MariaDB root 凭据：/root/.my.cnf"
    if [[ "${LNMP_STANDALONE}" == "true" ]]; then
        echoContent yellow "当前为独立 LNMP 模式（未检测到 Xray），Nginx 已按 80/443 独立站点配置。"
    else
        echoContent yellow "当前为 Xray 回落模式，Nginx 监听 127.0.0.1:${FALLBACK_PORT}/${FALLBACK_H2_PORT}。"
    fi
}

# ---------- FTP（可选模块，推荐 vsftpd + FTPS）----------
# 说明：
# - 推荐 vsftpd：Alma/RHEL 官方仓库可用、稳定、轻量，适合生产环境
# - 默认启用 FTPS（显式 TLS，强制加密登录与数据传输），禁用匿名登录
# - 默认将 FTP 用户锁定在站点目录（chroot），便于 WordPress/LNMP 上传维护
# - 生产建议：优先使用 SFTP；如业务必须 FTP，则使用本模块的 FTPS 配置

FTP_SERVICE="vsftpd"
FTP_USER_DEFAULT="ftpwp"
FTP_PORT=21
FTP_PASV_MIN=40000
FTP_PASV_MAX=40100

# 创建/更新 FTP 本地用户（用于站点上传）
ensureFTPUser() {
    local ftpUser ftpHome
    ftpUser="${1:-${FTP_USER_DEFAULT}}"
    ftpHome="${2:-${WP_SITE_DIR}}"
    [[ "$ftpUser" =~ ^[A-Za-z0-9_]{1,32}$ ]] || die "FTP 用户名仅允许字母/数字/下划线，长度 1-32 / invalid FTP username"

    if ! id "$ftpUser" >/dev/null 2>&1; then
        useradd -m -d "$ftpHome" -s /sbin/nologin "$ftpUser" >>"$LOG_FILE" 2>&1 || die "创建 FTP 用户失败 / create FTP user failed"
        echoContent green " ---> 已创建 FTP 用户：${ftpUser}"
    else
        usermod -d "$ftpHome" -s /sbin/nologin "$ftpUser" >>"$LOG_FILE" 2>&1 || true
        echoContent yellow " ---> FTP 用户已存在，已更新家目录/登录限制：${ftpUser}"
    fi

    echoContent yellow "请为 FTP 用户设置密码（用于 FTP/FTPS 登录）"
    passwd "$ftpUser" || die "设置 FTP 密码失败 / failed to set FTP password"

    mkdir -p "$ftpHome"
    # 让 FTP 用户与 nginx 共享组权限，避免破坏 PHP-FPM/WordPress 写入
    usermod -aG nginx "$ftpUser" >>"$LOG_FILE" 2>&1 || true
    chown -R nginx:nginx "$ftpHome" >>"$LOG_FILE" 2>&1 || true
    find "$ftpHome" -type d -exec chmod 2775 {} \; >>"$LOG_FILE" 2>&1 || true
    find "$ftpHome" -type f -exec chmod 664 {} \; >>"$LOG_FILE" 2>&1 || true
    # wp-config.php 保持更严格权限
    [[ -f "$ftpHome/wp-config.php" ]] && chmod 640 "$ftpHome/wp-config.php" || true
}

# 配置 vsftpd（FTPS 强制 + chroot + 被动端口）
configureVsftpd() {
    local ftpUser ftpHome certFile keyFile
    ftpUser="${1:-${FTP_USER_DEFAULT}}"
    ftpHome="${2:-${WP_SITE_DIR}}"
    loadMeta 2>/dev/null || true

    mkdir -p /etc/vsftpd /var/log
    touch /etc/vsftpd/user_list /etc/vsftpd/chroot_list

    # 仅允许指定 FTP 用户
    printf '%s\n' "$ftpUser" > /etc/vsftpd/user_list
    : > /etc/vsftpd/chroot_list

    # 证书：优先使用站点域名证书；否则生成自签名证书（FTPS 必需）
    certFile="${XRAY_TLS_DIR}/${domain:-}.crt"
    keyFile="${XRAY_TLS_DIR}/${domain:-}.key"
    if [[ ! -s "$certFile" || ! -s "$keyFile" ]]; then
        certFile="/etc/vsftpd/vsftpd-selfsigned.crt"
        keyFile="/etc/vsftpd/vsftpd-selfsigned.key"
        if [[ ! -s "$certFile" || ! -s "$keyFile" ]]; then
            echoContent yellow " ---> 未找到域名证书，生成 vsftpd 自签名证书（可用但客户端会提示）"
            openssl req -x509 -nodes -newkey rsa:2048 \
                -keyout "$keyFile" -out "$certFile" -days 3650 \
                -subj "/CN=${domain:-localhost}/O=LNMP-FTP" >>"$LOG_FILE" 2>&1 || die "生成自签名证书失败 / self-signed cert failed"
            chmod 600 "$keyFile"
            chmod 644 "$certFile"
        fi
    fi

    cp -a /etc/vsftpd/vsftpd.conf "/etc/vsftpd/vsftpd.conf.bak.$(date +%s)" 2>/dev/null || true
    cat >/etc/vsftpd/vsftpd.conf <<EOF
# === 基础 ===
listen=YES
listen_ipv6=NO
anonymous_enable=NO
local_enable=YES
write_enable=YES
local_umask=002
use_localtime=YES
dirmessage_enable=YES
xferlog_enable=YES
xferlog_std_format=YES
log_ftp_protocol=YES
connect_from_port_20=YES
idle_session_timeout=600
data_connection_timeout=120
ftpd_banner=Authorized access only.

# === 目录/权限（锁定到站点目录）===
chroot_local_user=YES
allow_writeable_chroot=YES
user_sub_token=\$USER
local_root=${ftpHome}
passwd_chroot_enable=NO
secure_chroot_dir=/var/run/vsftpd/empty

# === 访问控制（仅允许白名单用户）===
userlist_enable=YES
userlist_deny=NO
userlist_file=/etc/vsftpd/user_list
pam_service_name=vsftpd
tcp_wrappers=NO

# === 被动模式（生产环境固定端口范围）===
pasv_enable=YES
pasv_min_port=${FTP_PASV_MIN}
pasv_max_port=${FTP_PASV_MAX}
pasv_address=${domain:-}
pasv_addr_resolve=YES

# === 连接限制 ===
max_clients=20
max_per_ip=5

# === FTPS（强制 TLS）===
ssl_enable=YES
allow_anon_ssl=NO
force_local_data_ssl=YES
force_local_logins_ssl=YES
ssl_tlsv1=NO
ssl_sslv2=NO
ssl_sslv3=NO
ssl_tlsv1_1=NO
ssl_tlsv1_2=YES
# ssl_tlsv1_3 可按系统/客户端支持情况启用
# ssl_tlsv1_3=YES
require_ssl_reuse=NO
ssl_ciphers=HIGH
rsa_cert_file=${certFile}
rsa_private_key_file=${keyFile}
EOF

    # 防火墙放行 FTP 控制端口和被动端口
    if systemctl is-active --quiet firewalld 2>/dev/null; then
        firewall-cmd --permanent --add-port=${FTP_PORT}/tcp >>"$LOG_FILE" 2>&1 || true
        firewall-cmd --permanent --add-port=${FTP_PASV_MIN}-${FTP_PASV_MAX}/tcp >>"$LOG_FILE" 2>&1 || true
        firewall-cmd --reload >>"$LOG_FILE" 2>&1 || true
        echoContent green " ---> firewalld 已放行 FTP ${FTP_PORT} 与被动端口 ${FTP_PASV_MIN}-${FTP_PASV_MAX}"
    else
        echoContent yellow " ---> firewalld 未运行，请手动放行 ${FTP_PORT} 和 ${FTP_PASV_MIN}-${FTP_PASV_MAX}/tcp"
    fi

    systemctl enable --now vsftpd >>"$LOG_FILE" 2>&1 || systemctl restart vsftpd >>"$LOG_FILE" 2>&1 || die "vsftpd 启动失败 / vsftpd start failed"
    echoContent green " ---> vsftpd 已启用（FTPS 强制，匿名已禁用，chroot 已启用）"
}

# fail2ban 增加 vsftpd 防护
hardenVsftpdFail2ban() {
    if ! command -v fail2ban-client >/dev/null 2>&1; then
        run dnf -y install fail2ban || true
    fi
    if command -v fail2ban-client >/dev/null 2>&1; then
        mkdir -p /etc/fail2ban/jail.d
        cat >/etc/fail2ban/jail.d/vsftpd.local <<'EOF'
[vsftpd]
enabled = true
port = ftp,ftp-data,ftps,ftps-data
filter = vsftpd
logpath = /var/log/vsftpd.log
maxretry = 3
findtime = 10m
bantime = 1h
# 逐步增加重复攻击者的封禁时间
bantime.increment = true
bantime.factor = 1
bantime.maxtime = 1w
EOF
        # recidive：重复攻击 IP 长期封禁（24h 内被封禁 3 次 -> 封禁 7 天，封禁所有端口）
        cat >/etc/fail2ban/jail.d/recidive.local <<'EOF'
[recidive]
enabled = true
logpath = /var/log/fail2ban.log
banaction = %(banaction_allports)s
bantime = 7d
findtime = 1d
maxretry = 3
EOF
        systemctl enable --now fail2ban >>"$LOG_FILE" 2>&1 || true
        systemctl restart fail2ban >>"$LOG_FILE" 2>&1 || true
        echoContent green " ---> fail2ban 已启用 vsftpd 防护 + recidive 长期封禁"
    fi
}

# 一键安装/配置 FTP（vsftpd + FTPS）
installVsftpd() {
    checkRoot
    checkSystem
    checkSELinux
    ensureDirs
    loadMeta

    echoContent skyBlue "\n============================================================"
    echoContent green "  安装/配置 FTP（推荐：vsftpd + FTPS）"
    echoContent white  "  场景：WordPress/LNMP 文件上传维护（生产环境建议优先 SFTP）"
    echoContent white  "  安全：禁用匿名、强制 FTPS、chroot、固定被动端口、fail2ban"
    echoContent skyBlue "============================================================"
    read -r -p "确认安装并配置 vsftpd? [y/N]: " yn
    [[ "${yn}" == "y" || "${yn}" == "Y" ]] || return 0

    run dnf -y install vsftpd openssl || run yum -y install vsftpd openssl || die "vsftpd 安装失败 / vsftpd install failed"

    local ftpUser ftpHome
    ftpUser="${FTP_USER_DEFAULT}"
    read -r -p "FTP 用户名 [${ftpUser}]: " input
    [[ -n "$input" ]] && ftpUser="$input"
    ftpHome="${WP_SITE_DIR:-/usr/share/nginx/html}"
    read -r -p "FTP 根目录（建议站点目录）[${ftpHome}]: " input
    [[ -n "$input" ]] && ftpHome="$input"
    [[ -d "$ftpHome" ]] || mkdir -p "$ftpHome"

    ensureFTPUser "$ftpUser" "$ftpHome"
    configureVsftpd "$ftpUser" "$ftpHome"
    hardenVsftpdFail2ban

    echoContent green "\nFTP（vsftpd + FTPS）配置完成"
    echoContent white "FTP 用户    : ${ftpUser}"
    echoContent white "FTP 根目录  : ${ftpHome}"
    echoContent white "FTP 端口    : ${FTP_PORT} (显式 FTPS)"
    echoContent white "被动端口    : ${FTP_PASV_MIN}-${FTP_PASV_MAX}"
    echoContent white "配置文件    : /etc/vsftpd/vsftpd.conf"
    echoContent yellow "客户端连接请使用：FTP over TLS / Explicit FTP over TLS（不要用明文 FTP）"
    echoContent yellow "若在云服务器上，需同步放行安全组端口：${FTP_PORT} 和 ${FTP_PASV_MIN}-${FTP_PASV_MAX}/tcp"
}

# ---------- BBR / DD 脚本（可选模块，移植自原脚本）----------
# 说明：
# - 调用 ylx2016/Linux-NetSpeed 的 tcpx.sh，支持 BBR 加速与 DD 系统重装等功能
# - 属于外部脚本，执行前请自行确认风险；本脚本仅做入口封装
bbrInstall() {
    echoContent red "\n=============================================================="
    echoContent green "BBR / DD 脚本使用 ylx2016 的成熟作品"
    echoContent green "项目地址：https://github.com/ylx2016/Linux-NetSpeed"
    echoContent yellow "[1]. 安装/管理 BBR、DD（调用 tcpx.sh）"
    echoContent yellow "[2]. 返回主菜单"
    echoContent red "=============================================================="
    read -r -p "请选择编号 / Select [1-2]: " installBBRStatus
    if [[ "${installBBRStatus}" == "1" || "${installBBRStatus}" == "01" ]]; then
        wget -O tcpx.sh "https://github.com/ylx2016/Linux-NetSpeed/raw/master/tcpx.sh" && chmod +x tcpx.sh && ./tcpx.sh
    else
        menu
    fi
}

# ---------- 状态与菜单 / Status & menu ----------
# 显示核心服务运行状态
showStatus() {
    echoContent skyBlue "\n=== 服务状态 / Service status ==="
    systemctl status xray --no-pager -l 2>/dev/null | sed -n '1,12p' || true
    echo
    systemctl status nginx --no-pager -l 2>/dev/null | sed -n '1,10p' || true
    echo
    # PHP-FPM / MariaDB（若已安装 LNMP）
    local phpSvc="php-fpm"
    if command -v detectPhpFpm >/dev/null 2>&1; then
        detectPhpFpm 2>/dev/null || true
        phpSvc="${PHP_FPM_SERVICE:-php-fpm}"
    fi
    systemctl status "${phpSvc}" --no-pager -l 2>/dev/null | sed -n '1,8p' || true
    echo
    systemctl status mariadb --no-pager -l 2>/dev/null | sed -n '1,8p' || true
    echo
    systemctl status vsftpd --no-pager -l 2>/dev/null | sed -n '1,8p' || true
}

# 主菜单
menu() {
    checkRoot
    checkSystem
    ensureDirs
    loadMeta

    echoContent skyBlue "\n============================================================"
    echoContent green "  Xray VLESS+WS+TLS 一键脚本 (Rocky/Alma/CentOS Stream/RHEL 8/9/10)"
    echoContent green "  Xray VLESS+WS+TLS installer (distilled from v2ray-agent)"
    echoContent skyBlue "============================================================"
    echoContent white "  [01]. 安装 Xray (VLESS+WS+TLS) / Install Xray"
    echoContent white "  [02]. 查看账号 / Show accounts"
    echoContent white "  [03]. 添加用户 / Add user"
    echoContent white "  [04]. 删除用户 / Remove user"
    echoContent white "  [05]. 更新 Xray 内核 / Update Xray-core"
    echoContent white "  [06]. 重启服务 / Restart services"
    echoContent white "  [07]. 查看状态 / Status"
    echoContent white "  [08]. 卸载 Xray / Uninstall Xray"
    echoContent skyBlue "  -------- LNMP / WordPress（可选）--------"
    echoContent white "  [09]. 一键安装 LNMP (Nginx复用+MariaDB+PHP)"
    echoContent white "  [10]. 一键部署 LNMP + WordPress（可直接上线）"
    echoContent white "  [12]. 安装/配置 FTP（vsftpd + FTPS，生产加固）"
    echoContent skyBlue "  -------- 系统工具（可选）--------"
    echoContent white "  [11]. 安装 BBR / DD 脚本（ylx2016 tcpx.sh）"
    echoContent white "  [13]. 创建/修复 [xscript] 快捷命令（重新打开脚本）"
    echoContent white "  [00]. 退出 / Exit"
    echoContent skyBlue "============================================================"
    read -r -p "请选择编号 / Select [00-13]: " choice
    case "${choice}" in
        1|01) installAll ;;
        2|02) showAccounts ;;
        3|03) addUser ;;
        4|04) removeUser ;;
        5|05) updateXray ;;
        6|06) startAll; showStatus ;;
        7|07) showStatus ;;
        8|08) uninstallAll ;;
        9|09) installLNMPOnly ;;
        10) installLNMPWordPress ;;
        11) bbrInstall ;;
        12) installVsftpd ;;
        13) aliasInstall ;;
        0|00) exit 0 ;;
        *) echoContent red "无效选项 / Invalid choice" ;;
    esac
}

# ---------- 快捷方式 / Alias ----------
# 创建 xscript 快捷命令，方便后续直接执行脚本
aliasInstall() {
    local srcScript
    srcScript="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")"
    local scriptDir="/etc/xray-script"
    local scriptPath="${scriptDir}/install.sh"

    mkdir -p "${scriptDir}" >/dev/null 2>&1 || true
    if [[ -f "${srcScript}" ]]; then
        cp -f "${srcScript}" "${scriptPath}" >/dev/null 2>&1 || true
        chmod 700 "${scriptPath}" >/dev/null 2>&1 || true
    fi

    local vasmaType=""
    if [[ -d "/usr/bin/" ]]; then
        if [[ ! -f "/usr/bin/xscript" ]]; then
            ln -s "${scriptPath}" /usr/bin/xscript
            chmod 700 /usr/bin/xscript
            vasmaType="true"
        fi
    fi
    if [[ -d "/usr/sbin" ]]; then
        if [[ ! -f "/usr/sbin/xscript" ]]; then
            ln -s "${scriptPath}" /usr/sbin/xscript
            chmod 700 /usr/sbin/xscript
            vasmaType="true"
        fi
    fi

    if [[ "${vasmaType}" == "true" ]]; then
        echoContent green "快捷方式创建成功，可执行[xscript]重新打开脚本"
    fi
}

# ---------- 入口 / Entry ----------
# 命令行入口：支持子命令直调，也支持无参数进入菜单
main() {
    mkdir -p "$SCRIPT_DIR" 2>/dev/null || true
    touch "$LOG_FILE" 2>/dev/null || true
    log "========== start args: $* =========="
    case "${1:-menu}" in
        install) installAll ;;
        show) showAccounts ;;
        add) addUser ;;
        remove) removeUser ;;
        update)
            if [[ "${2:-}" == "--auto" || "${2:-}" == "auto" ]]; then
                updateXrayCore "auto"
            else
                updateXray
            fi
            ;;
        uninstall) uninstallAll ;;
        status) showStatus ;;
        lnmp) installLNMPOnly ;;
        wordpress|wp) installLNMPWordPress ;;
        ftp) installVsftpd ;;
        bbr|dd) bbrInstall ;;
        alias) aliasInstall ;;
        menu|"") menu ;;
        *)
            echo "Usage: $0 [install|show|add|remove|update [--auto]|uninstall|status|lnmp|wordpress|ftp|bbr|alias|menu]"
            exit 1
            ;;
    esac
}

main "$@"
