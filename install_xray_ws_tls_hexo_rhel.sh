#!/usr/bin/env bash
# ============================================================
# Xray VLESS+WS+TLS + Hexo 一键脚本（Rocky/Alma/CentOS Stream/RHEL 8/9/10）
# 说明：基于 mack-a/v2ray-agent install.sh 蒸馏的 Xray(VLESS+WS+TLS) 主流程，保留 BBR/DD；
#       去除 LNMP/WordPress，新增 Hexo 静态建站（可选，发布到 Nginx 回落站点）。
#
# 【支持系统】
# - Rocky Linux / AlmaLinux / CentOS Stream / RHEL 8/9/10（x86_64 / aarch64）
#
# 【核心架构（Xray 模式，优先保证）】
# - Xray 监听 443（VLESS TCP TLS Vision 前置入站）
# - /${customPath}ws 回落到 127.0.0.1:31297（VLESS WS 入站）
# - Nginx 监听 127.0.0.1:31300(http)/31302(h2) 作为回落伪装站（静态站点）
# - Nginx 监听 80：ACME 验证 + HTTP 跳转 HTTPS
# - TLS 证书由 acme.sh 申请，安装到 /etc/xray/tls（Xray 读取）
#
# 【Hexo（可选，模式A：Git 推送发布，适合 Windows 本地构建 + VPS 轻量托管）】
# - 内容/源码在本地或外部 Git 管理；本地（如 Windows 11）构建静态文件（Hexo public/）
# - git push 到服务器 bare repo 后，post-receive hook 自动发布到 ${NGINX_WEB_ROOT}
# - 服务器无需 Node.js/Hexo 构建环境（仅需 git + nginx + xray），不改 Nginx/Xray 配置，不占用 80/443
#
# 【FTP（可选）】
# - vsftpd + FTPS（显式 TLS，强制加密）；禁用匿名、chroot、固定被动端口、fail2ban
# - 生产建议优先 SFTP；必须 FTP 时使用本模块 FTPS 配置
#
# 【其他】
# - BBR/DD：调用 ylx2016/Linux-NetSpeed 的 tcpx.sh（外部脚本）
# - 日志：脚本同目录 xray_vless_ws_tls_*.log
# - 菜单/命令：install | show | add | remove | update | uninstall | status |
#   hexo-git-setup | hexo-git-info | ftp | bbr | menu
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

# 写入 Nginx 配置：
# 1) 127.0.0.1:31300/31302 作为 Xray Vision 的回落伪装站（静态站点，适配 Hexo）
# 2) 0.0.0.0:80 处理 ACME challenge 并跳转到 HTTPS
writeNginxFallback() {
    # Fallback site for Xray VLESS TCP TLS (dest 31300 http1.1, 31302 h2)
    cat >"${NGINX_CONF_DIR}/alone.conf" <<EOF
server {
    listen 127.0.0.1:${FALLBACK_PORT} default_server;
    listen 127.0.0.1:${FALLBACK_H2_PORT} http2 default_server;
    server_name ${domain};
    root ${NGINX_WEB_ROOT};
    index index.html index.htm;

    location / {
        try_files \$uri \$uri/ /index.html =404;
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

    # 清理独立模式可能遗留的 443 配置（Xray 模式下 443 由 Xray 监听）
    rm -f "${NGINX_CONF_DIR}/alone_ssl.conf" 2>/dev/null || true
}

# 下载并部署伪装页面（从指定地址下载 index.zip 并解压到站点根目录）
# 说明：若已检测到 Hexo 已发布（.hexo_deployed 存在）或站点已由 Hexo 管理，则跳过覆盖
setupWebRoot() {
    local zipUrl="https://raw.githubusercontent.com/GuozhangLiao/others/refs/heads/master/index.zip"
    local tmpZip="/tmp/xray_camouflage_index.zip"

    echoContent skyBlue "部署伪装页面 / Deploy camouflage page"
    mkdir -p "$NGINX_WEB_ROOT"

    # 已部署 Hexo 静态站时不覆盖
    if [[ -f "${NGINX_WEB_ROOT}/.hexo_deployed" ]]; then
        echoContent yellow " ---> 检测到 Hexo 已发布（.hexo_deployed），跳过伪装页面覆盖"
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

# ---------- 服务启动 / Service control ----------
startAll() {
    echoContent skyBlue "\nStart/Restart services"
    nginx -t >>"$LOG_FILE" 2>&1 || { nginx -t || true; die "Nginx 配置错误 / Nginx config error"; }
    systemctl restart nginx >>"$LOG_FILE" 2>&1 || die "Nginx 启动失败 / Nginx start failed"
    echoContent green " ---> Nginx 已启动"

    # 若已安装 vsftpd（FTP 模块），一并重启
    if systemctl list-unit-files --type=service 2>/dev/null | grep -q '^vsftpd.service'; then
        systemctl restart vsftpd >>"$LOG_FILE" 2>&1 || true
        echoContent green " ---> vsftpd 已启动"
    fi

    # Xray: restart only when installed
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
        echoContent yellow " ---> Xray not installed, skip"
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
        echoContent skyBlue "
--- 录入第 ${i}/${userCount} 个用户 / Enter user ${i}/${userCount} ---"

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

    echoContent green "
 ---> 已新增 ${#newNames[@]} 个用户 / Added ${#newNames[@]} user(s):"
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
    echoContent skyBlue "
更新 Xray 内核 / Update Xray-core"
    if [[ ! -x "$XRAY_BIN" ]]; then
        die "Xray 未安装 / Xray not installed"
    fi
    if [[ -z "${xrayArch:-}" ]]; then
        checkSystem
    fi

    local localVersionLine localVersion latestVersion latestVersionNormalized localVersionNormalized
    localVersionLine=$($XRAY_BIN version 2>/dev/null | head -1 || true)
    localVersion=$(printf '%s
' "$localVersionLine" | awk '{for(i=1;i<=NF;i++){if($i ~ /^v?[0-9]+(\.[0-9]+)+$/){gsub(/^v/,"",$i); print $i; exit}}}')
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
    afterVersion=$(printf '%s
' "$afterVersionLine" | awk '{for(i=1;i<=NF;i++){if($i ~ /^v?[0-9]+(\.[0-9]+)+$/){gsub(/^v/,"",$i); print $i; exit}}}')
    [[ -n "$afterVersion" ]] || afterVersion="$afterVersionLine"
    echoContent green " ---> 更新完成 / Updated"
    echoContent white "  before: ${localVersion}"
    echoContent white "  after : ${afterVersion}"
}

# 设置 Xray 内核自动更新（cron）
setupXrayAutoUpdate() {
    echoContent skyBlue "
设置 Xray 内核自动更新 / Setup Xray auto-update"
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
    echoContent skyBlue "
取消 Xray 内核自动更新 / Remove Xray auto-update"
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
    echoContent skyBlue "
更新 Xray 内核 / Update Xray-core"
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



# ---------- Hexo（可选模块，Git 推送发布到 Nginx 回落目录）----------
# 说明：
# - 模式A：本地/外部（Windows 11 等）构建静态文件后 git push 到服务器 bare repo
# - post-receive hook 自动发布到 ${NGINX_WEB_ROOT}（Xray 回落站点目录）
# - 服务器无需 Node.js/Hexo 构建环境

HEXO_DEPLOY_MARKER=".hexo_deployed"

# Git 推送发布（模式A：推送静态文件 -> 自动发布到 NGINX_WEB_ROOT）
HEXO_DEPLOY_USER="${HEXO_DEPLOY_USER:-hexodeploy}"
HEXO_DEPLOY_GROUP="${HEXO_DEPLOY_GROUP:-hexodeploy}"
HEXO_GIT_DIR="${HEXO_GIT_DIR:-/home/${HEXO_DEPLOY_USER}/hexo-site.git}"
HEXO_DEPLOY_BRANCH="${HEXO_DEPLOY_BRANCH:-main}"
HEXO_DEPLOY_PUBKEY="${DEPLOY_PUBKEY:-${HEXO_DEPLOY_PUBKEY:-}}"
# ---------- Git 推送一键发布（模式A，静态文件发布，不影响 Xray）----------
# 设计目标：
# - 内容/源码在本地或外部 Git 管理；本地构建后 git push 静态文件到服务器即可发布
# - 服务器仅需 git + nginx（不要求 Node/Hexo）
# - 发布目标固定为 ${NGINX_WEB_ROOT}（Xray 回落站点目录），不修改 Nginx/Xray 配置与端口

ensureHexoDeployUser() {
    local user group home shell_bin
    user="$HEXO_DEPLOY_USER"
    group="$HEXO_DEPLOY_GROUP"
    home="/home/${user}"
    shell_bin="/usr/bin/git-shell"
    [[ -x "$shell_bin" ]] || shell_bin="/bin/bash"

    if ! getent group "$group" >/dev/null 2>&1; then
        groupadd "$group" >>"$LOG_FILE" 2>&1 || die "创建部署用户组失败: $group"
    fi
    if ! id "$user" >/dev/null 2>&1; then
        useradd -m -g "$group" -s "$shell_bin" "$user" >>"$LOG_FILE" 2>&1 || die "创建部署用户失败: $user"
    else
        usermod -g "$group" -s "$shell_bin" "$user" >>"$LOG_FILE" 2>&1 || true
    fi
    mkdir -p "$home"
    chown "$user:$group" "$home"
}

# 将 Hexo 部署用户追加到 sshd AllowUsers 白名单（若存在）
# 说明：仅在检测到 AllowUsers 时自动追加；未检测到则跳过（避免误创建白名单导致锁定）
ensureHexoDeployUserInSshdAllowUsers() {
    local user="$1"
    [[ -n "$user" ]] || return 0

    local -a candidates=()
    local f
    if [[ -f /etc/ssh/sshd_config ]]; then
        candidates+=(/etc/ssh/sshd_config)
    fi
    if compgen -G "/etc/ssh/sshd_config.d/*.conf" >/dev/null 2>&1; then
        for f in /etc/ssh/sshd_config.d/*.conf; do
            [[ -f "$f" ]] && candidates+=("$f")
        done
    fi

    local -a allowFiles=()
    for f in "${candidates[@]+"${candidates[@]}"}"; do
        if grep -Eq '^[[:space:]]*AllowUsers\b' "$f"; then
            allowFiles+=("$f")
        fi
    done

    if (( ${#allowFiles[@]} == 0 )); then
        echoContent yellow " ---> 未检测到 sshd AllowUsers 白名单，跳过自动追加用户: ${user}"
        return 0
    fi

    local alreadyAll=true
    for f in "${allowFiles[@]}"; do
        if ! grep -Eq "^[[:space:]]*AllowUsers\\b.*(^|[[:space:]])${user}([[:space:]]|$)" "$f"; then
            alreadyAll=false
            break
        fi
    done
    if [[ "$alreadyAll" == "true" ]]; then
        echoContent green " ---> sshd AllowUsers 已包含用户 ${user}，无需修改"
        return 0
    fi

    local ts backup changed=0
    ts=$(date +%Y%m%d_%H%M%S)
    local -a backups=()
    for f in "${allowFiles[@]}"; do
        if grep -Eq "^[[:space:]]*AllowUsers\\b.*(^|[[:space:]])${user}([[:space:]]|$)" "$f"; then
            continue
        fi
        backup="${f}.bak.hexo_allowusers.${ts}"
        cp -a "$f" "$backup"
        backups+=("${backup}::${f}")

        local tmpfile
        tmpfile=$(mktemp)
        awk -v u="$user" '
            /^[[:space:]]*AllowUsers([[:space:]]|$)/ {
                found=0
                n=split($0,a,/[[:space:]]+/)
                for(i=1;i<=n;i++){ if(a[i]==u) found=1 }
                if(!found){ sub(/[[:space:]]*$/, " " u) }
            }
            { print }
        ' "$f" > "$tmpfile" && cat "$tmpfile" > "$f"
        rm -f "$tmpfile"

        changed=1
        echoContent green " ---> 已将 ${user} 追加到 AllowUsers: ${f} (备份: ${backup})"
        log "Appended ${user} to AllowUsers in ${f} (backup: ${backup})"
    done

    if (( changed == 0 )); then
        echoContent green " ---> sshd AllowUsers 已包含用户 ${user}，无需修改"
        return 0
    fi

    if ! sshd -t >>"$LOG_FILE" 2>&1; then
        echoContent red " ---> sshd 配置校验失败，正在回滚 AllowUsers 修改"
        local pair b src
        for pair in "${backups[@]+"${backups[@]}"}"; do
            b="${pair%%::*}"
            src="${pair##*::}"
            [[ -f "$b" ]] && cp -a "$b" "$src"
        done
        sshd -t >>"$LOG_FILE" 2>&1 || true
        die "sshd 配置校验失败，已回滚 AllowUsers 修改 / sshd config test failed, rolled back"
    fi

    if ! (systemctl reload sshd >>"$LOG_FILE" 2>&1 || systemctl restart sshd >>"$LOG_FILE" 2>&1); then
        echoContent red " ---> sshd 重载失败，正在回滚 AllowUsers 修改"
        local pair b src
        for pair in "${backups[@]+"${backups[@]}"}"; do
            b="${pair%%::*}"
            src="${pair##*::}"
            [[ -f "$b" ]] && cp -a "$b" "$src"
        done
        sshd -t >>"$LOG_FILE" 2>&1 && (systemctl reload sshd >>"$LOG_FILE" 2>&1 || systemctl restart sshd >>"$LOG_FILE" 2>&1 || true)
        die "sshd 重载失败，已回滚 AllowUsers 修改 / sshd reload failed, rolled back"
    fi

    echoContent green " ---> sshd AllowUsers 已更新并完成重载"
}

configureHexoDeploySSH() {
    local user group home sshDir authFile pubkey input keyMode
    user="$HEXO_DEPLOY_USER"
    group="$HEXO_DEPLOY_GROUP"
    home="/home/${user}"
    sshDir="${home}/.ssh"
    authFile="${sshDir}/authorized_keys"

    install -d -o "$user" -g "$group" -m 700 "$sshDir"
    touch "$authFile"
    chown "$user:$group" "$authFile"
    chmod 600 "$authFile"

    pubkey="$HEXO_DEPLOY_PUBKEY"
    if [[ -n "$pubkey" && -f "$pubkey" ]]; then
        pubkey=$(cat "$pubkey")
    fi

    if [[ -n "$pubkey" ]]; then
        [[ "$pubkey" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]] ]] || die "公钥格式不正确"
        if ! grep -Fqx -- "$pubkey" "$authFile"; then
            printf '%s\n' "$pubkey" >> "$authFile"
        fi
        chown "$user:$group" "$authFile"
        chmod 600 "$authFile"
        echoContent green " ---> SSH 公钥已配置: ${authFile}"
    else
        echoContent yellow "请选择 SSH 密钥配置方式（可选）"
        echoContent white  "  [1] 导入指定公钥和私钥位置（需提前上传）"
        echoContent white  "  [2] 系统生成公钥和私钥对"
        echoContent white  "  [0] 跳过（稍后手动配置）"
        read -r -p "请选择 [0-2，默认0]: " keyMode || true
        keyMode="${keyMode:-0}"

        case "$keyMode" in
            1)
                local pub_src priv_src pub_name priv_name pub_dest priv_dest pub_line
                read -r -p "请输入公钥文件路径（必填）: " pub_src || true
                read -r -p "请输入私钥文件路径（必填）: " priv_src || true
                [[ -n "$pub_src" && -n "$priv_src" ]] || die "导入模式需要同时指定公钥和私钥文件路径"
                [[ -f "$pub_src" ]] || die "公钥文件不存在: $pub_src"
                [[ -f "$priv_src" ]] || die "私钥文件不存在: $priv_src"

                pub_name="$(basename "$pub_src")"
                priv_name="$(basename "$priv_src")"
                pub_dest="${sshDir}/${pub_name}"
                priv_dest="${sshDir}/${priv_name}"

                if [[ "$pub_src" != "$pub_dest" && -e "$pub_dest" ]]; then
                    die "目标公钥文件已存在，请先处理同名文件: $pub_dest"
                fi
                if [[ "$priv_src" != "$priv_dest" && -e "$priv_dest" ]]; then
                    die "目标私钥文件已存在，请先处理同名文件: $priv_dest"
                fi

                if [[ "$pub_src" != "$pub_dest" ]]; then
                    mv -f -- "$pub_src" "$pub_dest"
                    echoContent green " ---> 已移动公钥到: ${pub_dest}"
                else
                    echoContent green " ---> 公钥已在目标位置: ${pub_dest}"
                fi
                if [[ "$priv_src" != "$priv_dest" ]]; then
                    mv -f -- "$priv_src" "$priv_dest"
                    echoContent green " ---> 已移动私钥到: ${priv_dest}"
                else
                    echoContent green " ---> 私钥已在目标位置: ${priv_dest}"
                fi

                chown "$user:$group" "$pub_dest" "$priv_dest"
                chmod 644 "$pub_dest"
                chmod 600 "$priv_dest"

                pub_line="$(tr -d '\r' < "$pub_dest" | sed -n '1p')"
                [[ -n "$pub_line" ]] || die "公钥文件为空: $pub_dest"
                [[ "$pub_line" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]] ]] || die "公钥格式不正确: $pub_dest"
                if ! grep -Fqx -- "$pub_line" "$authFile"; then
                    printf '%s\n' "$pub_line" >> "$authFile"
                fi
                chown "$user:$group" "$authFile"
                chmod 600 "$authFile"
                echoContent green " ---> 已导入 SSH 公私钥并写入 authorized_keys"
                ;;
            2)
                local key_type key_file key_comment key_dir pub_generated default_key_file
                read -r -p "请选择密钥类型(ed25519/rsa) [ed25519]: " key_type || true
                key_type="${key_type:-ed25519}"
                case "$key_type" in
                    ed25519|rsa) ;;
                    *) die "不支持的密钥类型: ${key_type}（仅支持 ed25519|rsa）" ;;
                esac

                if [[ "$key_type" == "rsa" ]]; then
                    default_key_file="${sshDir}/id_rsa"
                else
                    default_key_file="${sshDir}/id_ed25519"
                fi
                read -r -p "请输入私钥保存路径 [${default_key_file}]: " key_file || true
                key_file="${key_file:-$default_key_file}"
                case "$key_file" in
                    "${sshDir}/"*) ;;
                    *)
                        echoContent yellow " ---> 私钥路径不在 ${sshDir} 下，将改为 ${sshDir}/$(basename "$key_file")"
                        key_file="${sshDir}/$(basename "$key_file")"
                        ;;
                esac

                read -r -p "请输入 SSH 密钥注释 [${user}@$(hostname -s 2>/dev/null || echo localhost)]: " key_comment || true
                key_comment="${key_comment:-${user}@$(hostname -s 2>/dev/null || echo localhost)}"

                command -v ssh-keygen >/dev/null 2>&1 || run dnf -y install openssh-clients
                command -v ssh-keygen >/dev/null 2>&1 || die "未找到 ssh-keygen，请先安装 openssh-clients"

                key_dir="$(dirname "$key_file")"
                install -d -o "$user" -g "$group" -m 700 "$key_dir"
                if [[ -f "$key_file" || -f "${key_file}.pub" ]]; then
                    die "密钥文件已存在，请更换路径: ${key_file}（或 .pub）"
                fi

                if [[ "$key_type" == "rsa" ]]; then
                    run ssh-keygen -t rsa -b 4096 -C "$key_comment" -f "$key_file" -N ""
                else
                    run ssh-keygen -t ed25519 -C "$key_comment" -f "$key_file" -N ""
                fi

                chown "$user:$group" "$key_file" "${key_file}.pub"
                chmod 600 "$key_file"
                chmod 644 "${key_file}.pub"

                pub_generated="$(tr -d '\r' < "${key_file}.pub" | sed -n '1p')"
                [[ -n "$pub_generated" ]] || die "生成的公钥为空: ${key_file}.pub"
                if ! grep -Fqx -- "$pub_generated" "$authFile"; then
                    printf '%s\n' "$pub_generated" >> "$authFile"
                fi
                chown "$user:$group" "$authFile"
                chmod 600 "$authFile"
                echoContent green " ---> SSH 密钥对已生成: ${key_file}"
                echoContent green " ---> 公钥已写入: ${authFile}"
                ;;
            0)
                echoContent yellow " ---> 未配置 SSH 公钥（稍后可手动写入 ${authFile}）"
                ;;
            *)
                die "无效选项: ${keyMode}（仅支持 0/1/2）"
                ;;
        esac
    fi

    echoContent yellow " ---> 注意：若 sshd 启用了 AllowUsers 白名单，脚本会自动检测并尝试追加 ${user}（未检测到 AllowUsers 时将跳过，不自动创建）。若自动处理失败，请手动加入后再 reload sshd（例：AllowUsers <admin> ${user}；先 sshd -t 再 systemctl reload sshd）"
}

installHexoPostReceiveHook() {
    local hook
    hook="${HEXO_GIT_DIR}/hooks/post-receive"
    mkdir -p "${HEXO_GIT_DIR}/hooks"

    cat >"$hook" <<HOOK_EOF
#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

GIT_DIR="${HEXO_GIT_DIR}"
WEB_ROOT="${NGINX_WEB_ROOT}"
BRANCH="${HEXO_DEPLOY_BRANCH}"
MARKER="${HEXO_DEPLOY_MARKER}"

while read -r oldrev newrev refname; do
    [ "\$refname" = "refs/heads/\${BRANCH}" ] || continue
    echo "[hexo-git] publishing branch \${BRANCH} to \${WEB_ROOT} ..."
    mkdir -p "\$WEB_ROOT"
    git --git-dir="\$GIT_DIR" --work-tree="\$WEB_ROOT" checkout -f "\$BRANCH"
    git --git-dir="\$GIT_DIR" --work-tree="\$WEB_ROOT" clean -fd
    printf 'hexo-git\n' > "\${WEB_ROOT}/\${MARKER}"
    chmod -R a+rX "\$WEB_ROOT" 2>/dev/null || true
    echo "[hexo-git] done."
done
HOOK_EOF

    chown "$HEXO_DEPLOY_USER:$HEXO_DEPLOY_GROUP" "$hook"
    chmod 750 "$hook"
}

setupHexoGitDeploy() {
    checkRoot
    checkSystem
    ensureDirs
    loadMeta

    echoContent skyBlue "\n[Hexo] 配置 Git 推送一键发布（模式A：推送静态文件）"
    echoContent white  "  原理：本地/外部 Git 构建静态站点 -> git push -> 服务器 post-receive 自动发布"
    echoContent white  "  发布目录：${NGINX_WEB_ROOT}（Xray 回落站点目录，不改 Nginx/Xray 配置）"

    run dnf -y install git || true
    command -v git >/dev/null 2>&1 || die "git 未安装 / git not installed"

    read -r -p "部署用户名 [${HEXO_DEPLOY_USER}]: " input
    [[ -n "${input:-}" ]] && HEXO_DEPLOY_USER="$input" && HEXO_DEPLOY_GROUP="$input" && HEXO_GIT_DIR="/home/${HEXO_DEPLOY_USER}/hexo-site.git"
    read -r -p "裸仓库路径 [${HEXO_GIT_DIR}]: " input
    [[ -n "${input:-}" ]] && HEXO_GIT_DIR="$input"
    read -r -p "发布分支 [${HEXO_DEPLOY_BRANCH}]: " input
    [[ -n "${input:-}" ]] && HEXO_DEPLOY_BRANCH="$input"

    if [[ "$HEXO_GIT_DIR" == "/" || "$HEXO_GIT_DIR" == "$NGINX_WEB_ROOT" || "$HEXO_GIT_DIR" == "$XRAY_CONF_DIR" ]]; then
        die "裸仓库路径不安全: $HEXO_GIT_DIR"
    fi

    ensureHexoDeployUser
    ensureHexoDeployUserInSshdAllowUsers "${HEXO_DEPLOY_USER}"
    configureHexoDeploySSH

    mkdir -p "$NGINX_WEB_ROOT"
    chown -R "${HEXO_DEPLOY_USER}:${HEXO_DEPLOY_GROUP}" "$NGINX_WEB_ROOT" >>"$LOG_FILE" 2>&1 || true
    chmod -R u+rwX,g+rX,o+rX "$NGINX_WEB_ROOT" >>"$LOG_FILE" 2>&1 || true

    if [[ -e "$HEXO_GIT_DIR" && ! -d "$HEXO_GIT_DIR" ]]; then
        die "目标路径已存在但不是目录: $HEXO_GIT_DIR"
    fi
    if [[ -d "$HEXO_GIT_DIR" && -n "$(ls -A "$HEXO_GIT_DIR" 2>/dev/null)" && ! -d "$HEXO_GIT_DIR/.git" && ! -f "$HEXO_GIT_DIR/HEAD" ]]; then
        die "目标目录非空且不是 bare repo，拒绝覆盖: $HEXO_GIT_DIR"
    fi
    mkdir -p "$HEXO_GIT_DIR"
    # 裸仓库目录需归属部署用户，否则 git init --bare（以 hexodeploy 执行）会因权限失败
    chown "$HEXO_DEPLOY_USER:$HEXO_DEPLOY_GROUP" "$HEXO_GIT_DIR" 2>/dev/null || true
    if [[ ! -f "$HEXO_GIT_DIR/HEAD" ]]; then
        runuser -u "$HEXO_DEPLOY_USER" -- git init --bare "$HEXO_GIT_DIR" >>"$LOG_FILE" 2>&1 || die "初始化 bare repo 失败"
    fi
    runuser -u "$HEXO_DEPLOY_USER" -- git --git-dir="$HEXO_GIT_DIR" symbolic-ref HEAD "refs/heads/${HEXO_DEPLOY_BRANCH}" >>"$LOG_FILE" 2>&1 || true

    installHexoPostReceiveHook
    chown -R "${HEXO_DEPLOY_USER}:${HEXO_DEPLOY_GROUP}" "$HEXO_GIT_DIR" >>"$LOG_FILE" 2>&1 || true

    # 若 SELinux 启用，允许 httpd 读取站点目录（不影响 Xray）
    if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce)" != "Disabled" ]]; then
        if command -v semanage >/dev/null 2>&1; then
            semanage fcontext -a -t httpd_sys_content_t "${NGINX_WEB_ROOT}(/.*)?" >>"$LOG_FILE" 2>&1 || \
            semanage fcontext -m -t httpd_sys_content_t "${NGINX_WEB_ROOT}(/.*)?" >>"$LOG_FILE" 2>&1 || true
            restorecon -Rv "$NGINX_WEB_ROOT" >>"$LOG_FILE" 2>&1 || true
        fi
    fi

    echoContent green " ---> Git 推送发布已配置完成"
    showHexoGitDeployInfo
}

showHexoGitDeployInfo() {
    loadMeta
    local sshPort host
    sshPort="${SSH_PORT:-22}"
    host="${domain:-<server-ip-or-domain>}"
    echoContent skyBlue "\n=== Hexo Git 推送发布信息 ==="
    echoContent white "部署用户    : ${HEXO_DEPLOY_USER}"
    echoContent white "裸仓库      : ${HEXO_GIT_DIR}"
    echoContent white "发布分支    : ${HEXO_DEPLOY_BRANCH}"
    echoContent white "发布目录    : ${NGINX_WEB_ROOT} (Xray 回落站点目录)"
    echoContent white "推送地址    : ssh://${HEXO_DEPLOY_USER}@${host}:${sshPort}${HEXO_GIT_DIR}"
    echoContent yellow "本地首次关联示例（在你的 Hexo 静态产物仓库/目录中执行）："
    echoContent white "  git init"
    echoContent white "  git remote add prod ssh://${HEXO_DEPLOY_USER}@${host}:${sshPort}${HEXO_GIT_DIR}"
    echoContent white "  git add -A && git commit -m \"deploy\""
    echoContent white "  git push -u prod ${HEXO_DEPLOY_BRANCH}"
    echoContent yellow "模式A说明：推送的是“已构建的静态文件”（如 Hexo public/ 内容），不是源码。"
}

# ---------- FTP（可选模块，推荐 vsftpd + FTPS）----------
# 说明：
# - 推荐 vsftpd：Alma/RHEL 官方仓库可用、稳定、轻量，适合生产环境
# - 默认启用 FTPS（显式 TLS，强制加密登录与数据传输），禁用匿名登录
# - 默认将 FTP 用户锁定在站点目录（chroot），便于 WordPress/LNMP 上传维护
# - 生产建议：优先使用 SFTP；如业务必须 FTP，则使用本模块的 FTPS 配置

FTP_SERVICE="vsftpd"
FTP_USER_DEFAULT="ftpweb"
FTP_PORT=21
FTP_PASV_MIN=40000
FTP_PASV_MAX=40100

# 创建/更新 FTP 本地用户（用于站点上传）
ensureFTPUser() {
    local ftpUser ftpHome
    ftpUser="${1:-${FTP_USER_DEFAULT}}"
    ftpHome="${2:-${NGINX_WEB_ROOT}}"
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
    # 让 FTP 用户与 nginx 共享组权限，避免破坏站点文件写入
    usermod -aG nginx "$ftpUser" >>"$LOG_FILE" 2>&1 || true
    chown -R nginx:nginx "$ftpHome" >>"$LOG_FILE" 2>&1 || true
    find "$ftpHome" -type d -exec chmod 2775 {} \; >>"$LOG_FILE" 2>&1 || true
    find "$ftpHome" -type f -exec chmod 664 {} \; >>"$LOG_FILE" 2>&1 || true
}

# 配置 vsftpd（FTPS 强制 + chroot + 被动端口）
configureVsftpd() {
    local ftpUser ftpHome certFile keyFile
    ftpUser="${1:-${FTP_USER_DEFAULT}}"
    ftpHome="${2:-${NGINX_WEB_ROOT}}"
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
    echoContent white  "  场景：站点文件上传维护（生产环境建议优先 SFTP）"
    echoContent white  "  安全：禁用匿名、强制 FTPS、chroot、固定被动端口、fail2ban"
    echoContent skyBlue "============================================================"
    read -r -p "确认安装并配置 vsftpd? [y/N]: " yn
    [[ "${yn}" == "y" || "${yn}" == "Y" ]] || return 0

    run dnf -y install vsftpd openssl || run yum -y install vsftpd openssl || die "vsftpd 安装失败 / vsftpd install failed"

    local ftpUser ftpHome
    ftpUser="${FTP_USER_DEFAULT}"
    read -r -p "FTP 用户名 [${ftpUser}]: " input
    [[ -n "$input" ]] && ftpUser="$input"
    ftpHome="${NGINX_WEB_ROOT:-/usr/share/nginx/html}"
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
    systemctl status vsftpd --no-pager -l 2>/dev/null | sed -n '1,8p' || true
}

# 主菜单
menu() {
    checkRoot
    checkSystem
    ensureDirs
    loadMeta

    echoContent skyBlue "\n============================================================"
    echoContent green "  Xray VLESS+WS+TLS + Hexo 一键脚本 (Rocky/Alma/CentOS Stream/RHEL 8/9/10)"
    echoContent green "  Xray VLESS+WS+TLS + Hexo installer (distilled from v2ray-agent)"
    echoContent skyBlue "============================================================"
    echoContent white "  [01]. 安装 Xray (VLESS+WS+TLS) / Install Xray"
    echoContent white "  [02]. 查看账号 / Show accounts"
    echoContent white "  [03]. 添加用户 / Add user"
    echoContent white "  [04]. 删除用户 / Remove user"
    echoContent white "  [05]. 更新 Xray 内核 / Update Xray-core"
    echoContent white "  [06]. 重启服务 / Restart services"
    echoContent white "  [07]. 查看状态 / Status"
    echoContent white "  [08]. 卸载 Xray / Uninstall Xray"
    echoContent skyBlue "  -------- Hexo 静态建站（可选，模式A: git push 发布）--------"
    echoContent white "  [09]. 配置 Git 推送一键发布（git push 静态文件 -> 自动发布）"
    echoContent white "  [10]. 查看 Hexo Git 发布信息"
    echoContent skyBlue "  -------- FTP / 系统工具（可选）--------"
    echoContent white "  [11]. 安装/配置 FTP（vsftpd + FTPS，生产加固）"
    echoContent white "  [12]. 安装 BBR / DD 脚本（ylx2016 tcpx.sh）"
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
        9|09) setupHexoGitDeploy ;;
        10)   showHexoGitDeployInfo ;;
        11)   installVsftpd ;;
        12)   bbrInstall ;;
        13)   aliasInstall ;;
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
        hexo-git-setup) setupHexoGitDeploy ;;
        hexo-git-info) showHexoGitDeployInfo ;;
        ftp) installVsftpd ;;
        bbr|dd) bbrInstall ;;
        alias) aliasInstall ;;
        menu|"") menu ;;
        *)
            echo "Usage: $0 [install|show|add|remove|update [--auto]|uninstall|status|hexo-git-setup|hexo-git-info|ftp|bbr|alias|menu]"
            exit 1
            ;;
    esac
}

main "$@"
