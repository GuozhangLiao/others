#!/bin/bash
# ==============================================================================
# AlmaLinux 初始化脚本（美国加州节点）
# ------------------------------------------------------------------------------
# 参考: centos_oneclick_script.sh by Aliao (https://github.com/vod-ka/centos7_init_script)
# 适用系统: AlmaLinux 8 / 9 / 10 (x86_64)
#
# 功能概览:
#   1) 将 AlmaLinux 软件源切换到美国加州（Fremont, CA）镜像，提高本地更新速度
#   2) 执行系统更新（dnf upgrade）
#   3) 内核升级模块（可选 stable/latest，保留旧内核不卸载）
#   4) 设置时区（默认 America/Los_Angeles）
#   5) 安装并启用 chrony 时间同步
#   6) 安装常用软件包
#   7) 安装中文支持（语言包/中文字库，默认执行；不切换系统 locale）
#   8) 可选：关闭 SELinux（配置 + 当前会话）
#   9) 配置并启用 firewalld
#  10) 配置并启用 SSH 远程登录（支持自定义端口）
#  11) 安装并配置 fail2ban（SSH 防暴力破解）
#  12) 安装并配置 dnf-automatic（自动更新）
#  13) 配置 journald 日志限制（防止日志占满磁盘）
#  14) 可选：安装 Cockpit、SSH 密钥（导入/新生成）、配置静态 IP
#
# 使用说明:
#   - 脚本运行时会人工输入/确认关键参数（主机名、SSH 端口、是否配置静态 IP 等）
#   - 静态 IP 相关信息（网卡/IP/掩码/网关/DNS）在选择配置静态 IP 后再手动输入
#   - 也可通过环境变量预填，减少交互
#   - 建议以 root 身份运行
# ==============================================================================

# 严格模式：
# -e: 任一命令失败即退出（配合显式错误处理使用）
# -u: 使用未定义变量时报错
# -o pipefail: 管道中任一命令失败则整个管道失败
set -euo pipefail

# 统一 PATH，避免 cron/最小化环境下找不到命令
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# =========================
# 日志（输出到脚本所在目录）
# =========================
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${LOG_FILE:-${SCRIPT_DIR}/almalinux_init_$(date +%Y%m%d_%H%M%S).log}"
mkdir -p "$SCRIPT_DIR"
touch "$LOG_FILE"
# 同时输出到终端和日志文件（保留交互输入）
exec > >(tee -a "$LOG_FILE") 2>&1
echo "[INFO] Log file: $LOG_FILE"

# =========================
# 配置区（可按需修改）
# =========================

# 新主机名（留空则跳过设置）
# 可通过环境变量预填：NEW_HOSTNAME=ca-node-01 ./almalinux_init_script.sh
NEW_HOSTNAME="${NEW_HOSTNAME:-}"

# 更新源地址（默认使用 MIT 镜像源；如不可用可改为阿里云/其他镜像）
# 说明：可通过环境变量 CA_MIRROR 预设，或直接修改此处
CA_MIRROR="${CA_MIRROR:-https://mirrors.mit.edu/almalinux}"
# 备选镜像（阿里云）：https://mirrors.aliyun.com/almalinux
# 备选镜像（UC Berkeley OCF, CA）：https://mirrors.ocf.berkeley.edu/almalinux
# 备选镜像（FCIX, CA）：https://almalinux.mirror.fcix.net/almalinux

# 系统时区（美国加州）
TIMEZONE="${TIMEZONE:-America/Los_Angeles}"

# 中文支持（默认执行：安装中文语言包/中文字库，不切换系统默认 locale）
CONFIGURE_CHINESE_SUPPORT="${CONFIGURE_CHINESE_SUPPORT:-yes}"  # yes/no

# -------------------------
# SSH（远程登录）配置
# -------------------------
# 是否启用 SSH 服务（安装 openssh-server 并 enable --now sshd）
ENABLE_SSHD="${ENABLE_SSHD:-yes}"        # yes/no

# SSH 端口（可改为 2222 等自定义端口；脚本运行时也会提示确认/修改）
SSH_PORT="${SSH_PORT:-22}"               # 1-65535

# 是否允许 root 登录：yes / no / prohibit-password
SSH_PERMIT_ROOT_LOGIN="${SSH_PERMIT_ROOT_LOGIN:-yes}"

# 是否允许密码登录：yes / no
# 安全建议：先配置并验证密钥登录成功后，再改为 no
SSH_PASSWORD_AUTH="${SSH_PASSWORD_AUTH:-yes}"

# -------------------------
# 可选功能
# -------------------------
# 是否安装 Cockpit Web 管理面板
ENABLE_COCKPIT="${ENABLE_COCKPIT:-no}"   # yes/no

# SSH 密钥处理（可选）
# 模式：
# - skip     : 不处理
# - import   : 从文件/压缩包/公钥字符串导入公钥到 authorized_keys
# - generate : 在服务器上新生成密钥对，并将公钥写入 authorized_keys
SSH_KEY_MODE="${SSH_KEY_MODE:-skip}"    # skip/import/generate

# import 模式参数（按优先级使用：SSH_PUBKEY > SSH_PUBKEY_FILE > KEY_ZIP）
SSH_PUBKEY="${SSH_PUBKEY:-}"             # 例如: "ssh-ed25519 AAAA... user@host"
SSH_PUBKEY_FILE="${SSH_PUBKEY_FILE:-}"  # 公钥文件路径，如 /root/mykey.pub
KEY_ZIP="${KEY_ZIP:-$HOME/key.zip}"      # 兼容旧方式：zip 内包含 *.pub 公钥文件

# generate 模式参数
SSH_KEY_TYPE="${SSH_KEY_TYPE:-ed25519}" # ed25519/rsa
SSH_KEY_FILE="${SSH_KEY_FILE:-/root/.ssh/id_ed25519}" # 私钥路径（公钥会自动生成同名 .pub）
SSH_KEY_COMMENT="${SSH_KEY_COMMENT:-}"  # 留空则在生成时自动使用 root@<hostname>

# 是否关闭 SELinux（yes 会写入配置并尝试立即 setenforce 0）
DISABLE_SELINUX="${DISABLE_SELINUX:-yes}" # yes/no

# 是否在脚本结束后重启：ask=询问 / yes=直接重启 / no=不重启
REBOOT_AFTER="${REBOOT_AFTER:-ask}"      # ask/yes/no

# -------------------------
# 安全与运维组件
# -------------------------
# fail2ban：用于防止 SSH 暴力破解（建议开启）
INSTALL_FAIL2BAN="${INSTALL_FAIL2BAN:-yes}"     # yes/no

# dnf-automatic：自动检查/安装更新（建议开启；默认仅应用安全更新）
INSTALL_DNF_AUTOMATIC="${INSTALL_DNF_AUTOMATIC:-yes}"   # yes/no
DNF_AUTOMATIC_UPGRADE_TYPE="${DNF_AUTOMATIC_UPGRADE_TYPE:-security}"  # default/security
DNF_AUTOMATIC_APPLY_UPDATES="${DNF_AUTOMATIC_APPLY_UPDATES:-yes}"     # yes/no

# journald：限制系统日志占用空间（建议开启）
CONFIGURE_JOURNALD="${CONFIGURE_JOURNALD:-yes}" # yes/no
JOURNALD_SYSTEM_MAX_USE="${JOURNALD_SYSTEM_MAX_USE:-200M}"      # 系统持久日志最大占用
JOURNALD_RUNTIME_MAX_USE="${JOURNALD_RUNTIME_MAX_USE:-100M}"    # 运行时日志最大占用
JOURNALD_SYSTEM_MAX_FILE_SIZE="${JOURNALD_SYSTEM_MAX_FILE_SIZE:-50M}" # 单个日志文件最大大小

# -------------------------
# 内核升级
# -------------------------
# 是否执行内核升级模块
ENABLE_KERNEL_UPGRADE="${ENABLE_KERNEL_UPGRADE:-yes}"   # yes/no
# 内核渠道：
# - stable: 使用 AlmaLinux 官方仓库内核（稳定，推荐生产环境）
# - latest: 使用 ELRepo kernel-ml 主线内核（较新，硬件兼容性更强但变化更快）
KERNEL_CHANNEL="${KERNEL_CHANNEL:-stable}"             # stable/latest
# 保留已安装内核数量（避免旧内核被自动清理；建议 >= 5）
KERNEL_KEEP_LIMIT="${KERNEL_KEEP_LIMIT:-10}"

# -------------------------
# 静态 IP 配置（人工输入）
# -------------------------
# 是否配置静态 IP（默认关闭，避免误改网络导致断连）
# 运行时如未预设为 yes，脚本会先询问是否要配置静态 IP
SET_STATIC_IP="${SET_STATIC_IP:-no}"     # yes/no
# 以下变量可预填；未预填且需要配置静态 IP 时，脚本会交互询问
NET_INTERFACE="${NET_INTERFACE:-}"       # 网卡名，如 eth0 / ens192
NET_IP="${NET_IP:-}"                     # IP 地址，如 192.168.1.100
NET_MASK="${NET_MASK:-}"                 # 子网掩码或 CIDR 前缀，如 255.255.255.0 或 24
NET_GATEWAY="${NET_GATEWAY:-}"           # 网关，如 192.168.1.1
NET_DNS="${NET_DNS:-}"                   # DNS，如 1.1.1.1

# 清理阶段是否保留 key.zip（导入公钥后）
KEEP_KEY_ZIP="${KEEP_KEY_ZIP:-no}"       # yes/no

# 记录生成的 SSH 密钥路径（脚本结束后用于提示）
GENERATED_SSH_KEY_PRIVATE=""
GENERATED_SSH_KEY_PUBLIC=""

# =========================
# 颜色与日志函数
# =========================
GREEN='\033[32;01m'
RED='\033[31;01m'
BLUE='\033[34;01m'
YELLOW='\033[33;01m'
NC='\033[0m' # 恢复默认颜色

# 普通信息日志
log()   { echo -e "${BLUE}[INFO]${NC} $*"; }
# 成功日志
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
# 警告日志（不终止脚本）
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
# 错误日志（输出到 stderr）
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# 打印错误并退出
die() {
    err "$*"
    exit 1
}

# 打印并执行命令（便于排查执行过程）
run() {
    log "Running: $*"
    "$@"
}

# =========================
# 通用辅助函数
# =========================

# 必须 root 运行（系统配置/安装软件/改 sshd 都需要 root 权限）
require_root() {
    [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Please run as root."
}

# 检查操作系统是否为 AlmaLinux 8/9/10
check_os() {
    if [[ ! -f /etc/os-release ]]; then
        die "/etc/os-release not found. This script supports AlmaLinux only."
    fi

    # 读取系统信息（ID/VERSION_ID/PRETTY_NAME 等）
    # shellcheck disable=SC1091
    . /etc/os-release
    local id="${ID:-}"
    local ver="${VERSION_ID:-}"
    local major="${ver%%.*}"   # 取主版本号：9.4 -> 9

    # 仅支持 AlmaLinux
    if [[ "$id" != "almalinux" ]]; then
        die "Unsupported OS: ${PRETTY_NAME:-$id}. This script is for AlmaLinux 8/9/10."
    fi

    # 非 8/9/10 给出警告但允许继续（方便未来版本调试）
    if [[ "$major" != "8" && "$major" != "9" && "$major" != "10" ]]; then
        warn "Detected AlmaLinux ${ver}. Script is tested for 8/9/10; continuing cautiously."
    fi

    # 导出给后续逻辑使用（如需要）
    OS_ID="$id"
    OS_VERSION="$ver"
    OS_MAJOR="$major"
    ok "Detected ${PRETTY_NAME:-AlmaLinux $ver} (major=$OS_MAJOR)."
}

# 备份文件（带时间戳），避免误改后无法回滚
backup_file() {
    local f="$1"
    if [[ -f "$f" ]]; then
        cp -a "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)"
    fi
}

# 交互确认（默认否）
confirm() {
    local prompt="$1"
    local ans
    read -r -p "$prompt [y/N]: " ans || true
    [[ "$ans" == "y" || "$ans" == "Y" ]]
}

# 交互输入（可带默认值）
# 用法: prompt_input "提示" "默认值"  -> 结果通过 echo 返回
prompt_input() {
    local prompt="$1"
    local default="${2:-}"
    local ans
    if [[ -n "$default" ]]; then
        read -r -p "$prompt [$default]: " ans || true
        echo "${ans:-$default}"
    else
        read -r -p "$prompt: " ans || true
        echo "$ans"
    fi
}

# 收集运行时需要人工输入的配置
# 说明：
# - 主机名：可留空跳过
# - SSH 端口：启用 SSH 时提示输入（可直接回车使用默认值）
# - 静态 IP：默认先询问是否配置；仅在确认后才继续输入网络参数
collect_user_input() {
    echo
    log "请输入必要的配置信息（直接按 Enter 可使用默认值/跳过可选项）。"

    # 主机名（可跳过）
    if [[ -z "$NEW_HOSTNAME" ]]; then
        NEW_HOSTNAME="$(prompt_input "请输入新主机名（留空则跳过）" "")"
    else
        log "NEW_HOSTNAME prefilled: $NEW_HOSTNAME"
    fi

    # SSH 端口（启用 SSH 时询问，支持自定义端口）
    if [[ "$ENABLE_SSHD" == "yes" ]]; then
        local port_input
        port_input="$(prompt_input "请输入 SSH 端口" "$SSH_PORT")"
        SSH_PORT="$port_input"
    fi

    # 是否配置静态 IP（人工确认）
    if [[ "$SET_STATIC_IP" != "yes" ]]; then
        if confirm "是否现在配置静态 IP？（通过 SSH 远程执行时不建议，除非有控制台）"; then
            SET_STATIC_IP="yes"
        fi
    fi

    # 仅在需要配置静态 IP 时才收集网络参数
    if [[ "$SET_STATIC_IP" == "yes" ]]; then
        warn "静态 IP 配置错误可能导致 SSH 断开，请确认参数正确。"
        NET_INTERFACE="$(prompt_input "请输入网卡接口名（如 eth0/ens192）" "$NET_INTERFACE")"
        NET_IP="$(prompt_input "请输入静态 IP 地址（如 192.168.1.100）" "$NET_IP")"
        NET_MASK="$(prompt_input "请输入子网掩码或 CIDR 前缀（如 255.255.255.0 或 24）" "$NET_MASK")"
        NET_GATEWAY="$(prompt_input "请输入网关（如 192.168.1.1）" "$NET_GATEWAY")"
        NET_DNS="$(prompt_input "请输入 DNS 服务器（如 1.1.1.1）" "${NET_DNS:-1.1.1.1}")"
    fi

    # SSH 密钥处理（导入已有公钥 / 新生成密钥对）
    local kmode
    kmode="$(prompt_input "请选择 SSH 密钥处理方式（skip=跳过 / import=导入公钥 / generate=生成新密钥）" "$SSH_KEY_MODE")"
    case "$kmode" in
        skip|import|generate) SSH_KEY_MODE="$kmode" ;;
        *) warn "未知的 SSH 密钥模式 '$kmode'，已回退为 'skip'。"; SSH_KEY_MODE="skip" ;;
    esac

    if [[ "$SSH_KEY_MODE" == "import" ]]; then
        # 若未预填公钥内容，则询问公钥文件路径
        if [[ -z "$SSH_PUBKEY" && -z "$SSH_PUBKEY_FILE" ]]; then
            SSH_PUBKEY_FILE="$(prompt_input "请输入要导入的公钥文件路径（留空则使用 KEY_ZIP/默认值）" "")"
        fi
        if [[ -z "$SSH_PUBKEY" && -z "$SSH_PUBKEY_FILE" && -z "$KEY_ZIP" ]]; then
            warn "已选择导入公钥模式，但未提供公钥来源。"
        fi
    elif [[ "$SSH_KEY_MODE" == "generate" ]]; then
        SSH_KEY_TYPE="$(prompt_input "请选择要生成的 SSH 密钥类型（ed25519/rsa）" "$SSH_KEY_TYPE")"
        SSH_KEY_FILE="$(prompt_input "请输入私钥保存路径" "$SSH_KEY_FILE")"
        SSH_KEY_COMMENT="$(prompt_input "请输入 SSH 密钥注释（comment）" "$SSH_KEY_COMMENT")"
    fi

    # 内核升级选项（支持稳定版/最新版）
    if [[ "$ENABLE_KERNEL_UPGRADE" == "yes" ]]; then
        local kchan
        kchan="$(prompt_input "请选择内核通道（stable=稳定版 / latest=最新版）" "$KERNEL_CHANNEL")"
        case "$kchan" in
            stable|latest) KERNEL_CHANNEL="$kchan" ;;
            *) warn "未知的内核通道 '$kchan'，已回退为 'stable'。"; KERNEL_CHANNEL="stable" ;;
        esac
    fi

    echo
    ok "配置输入完成。"
}

# =========================
# 标题输出
# =========================
title() {
    clear || true
    echo -e "${RED}#===============================================================================#${NC}"
    echo -e "${RED}#          AlmaLinux Init Script (US California)                                #${NC}"
    echo -e "${RED}#          - Update repos to selected mirror                                    #${NC}"
    echo -e "${RED}#          - System update & basic hardening/setup                              #${NC}"
    echo -e "${RED}#===============================================================================#${NC}"
    echo
}

# =========================
# 软件源与系统更新
# =========================

# 将 AlmaLinux 官方 repo 切换到指定镜像源（默认 MIT，可改为阿里云/其他镜像）
# 原理：禁用 mirrorlist，启用/替换 baseurl 为指定镜像地址
switch_to_ca_mirror() {
    log "Switching AlmaLinux repos to mirror: $CA_MIRROR"
    local repo
    local changed=0

    # 收集 AlmaLinux repo 文件（8/9/10 命名可能略有不同）
    shopt -s nullglob
    local repos=(/etc/yum.repos.d/almalinux*.repo /etc/yum.repos.d/almalinux*.repo.rpmnew)
    shopt -u nullglob

    if [[ ${#repos[@]} -eq 0 ]]; then
        warn "No AlmaLinux repo files found under /etc/yum.repos.d/. Skipping mirror switch."
        return 0
    fi

    for repo in "${repos[@]}"; do
        [[ -f "$repo" ]] || continue
        # 不直接处理 .rpmnew，避免误覆盖
        [[ "$repo" == *.rpmnew ]] && continue

        # 先备份再修改
        backup_file "$repo"

        # 1) 注释 mirrorlist
        # 2) 将 repo.almalinux.org 的 baseurl 替换为 CA 镜像
        # 3) 若原来是注释的 baseurl，也一并替换并启用
        sed -i \
            -e 's|^mirrorlist=|#mirrorlist=|g' \
            -e "s|^# *baseurl=https://repo.almalinux.org/almalinux|baseurl=${CA_MIRROR}|g" \
            -e "s|^baseurl=https://repo.almalinux.org/almalinux|baseurl=${CA_MIRROR}|g" \
            "$repo"

        # 兜底：如果 mirrorlist 已注释但 baseurl 仍未替换成功，尝试通用主机名替换
        if grep -q '^#mirrorlist=' "$repo" && ! grep -q "^baseurl=${CA_MIRROR}" "$repo"; then
            sed -i "s|^# *baseurl=https://[^/]*/almalinux|baseurl=${CA_MIRROR}|g" "$repo"
        fi

        changed=1
        ok "Updated repo file: $repo"
    done

    if [[ "$changed" -eq 0 ]]; then
        warn "No repo files were changed."
    fi
}

# 刷新缓存并升级系统
dnf_refresh_and_upgrade() {
    log "Cleaning DNF cache and rebuilding metadata..."
    run dnf -y clean all
    run dnf -y makecache

    log "Upgrading system packages..."
    run dnf -y upgrade --refresh
    ok "System update completed."
}

# 安装 EPEL（很多常用工具如 htop/iftop 依赖 EPEL）
install_epel() {
    log "Installing EPEL repository..."
    run dnf -y install epel-release
    run dnf -y makecache
    ok "EPEL installed/enabled."
}

# =========================
# 系统基础设置
# =========================

# 设置系统时区
set_timezone() {
    log "Setting timezone to ${TIMEZONE}..."
    # 先检查时区是否存在，避免写入无效值
    if timedatectl list-timezones | grep -qx "$TIMEZONE"; then
        run timedatectl set-timezone "$TIMEZONE"
        ok "Timezone set to $(timedatectl show -p Timezone --value)."
    else
        warn "Timezone '$TIMEZONE' not found. Skipping."
    fi
}

# 安装并启用 chrony（NTP 时间同步，AlmaLinux 推荐）
setup_chrony() {
    log "Installing and enabling chrony (NTP)..."
    run dnf -y install chrony
    run systemctl enable --now chronyd

    # 尝试立即校正时间（失败不致命）
    run chronyc -a makestep || true
    run chronyc tracking || true
    ok "Chrony is enabled and running."
}

# 安装常用工具包（按可用性安装，避免个别包不存在导致整个流程失败）
install_common_packages() {
    log "Installing common packages..."
    local pkgs=(
        wget curl vim-minimal vim tar zip unzip
        net-tools bind-utils iproute iputils
        bash-completion lsof psmisc screen tmux
        htop iftop jq git ca-certificates openssl
        policycoreutils-python-utils
    )

    local p
    local to_install=()
    for p in "${pkgs[@]}"; do
        # 已安装或仓库可用的包才加入安装列表
        if dnf -q list --available "$p" >/dev/null 2>&1 || dnf -q list --installed "$p" >/dev/null 2>&1; then
            to_install+=("$p")
        else
            warn "Package not available, skipping: $p"
        fi
    done

    if [[ ${#to_install[@]} -gt 0 ]]; then
        run dnf -y install "${to_install[@]}"
    fi
    ok "Common packages installed."
}

# 配置中文支持（默认执行：安装中文语言包/中文字库，不切换系统默认 locale）
configure_chinese_support() {
    if [[ "$CONFIGURE_CHINESE_SUPPORT" != "yes" ]]; then
        log "CONFIGURE_CHINESE_SUPPORT!=yes, skipping Chinese language/fonts setup."
        return 0
    fi

    log "Installing Chinese language packs and fonts (without changing system locale)..."

    # 安装中文语言包（glibc langpack），用于系统具备中文 locale/字符处理能力
    local lang_pkgs=(
        glibc-langpack-zh
        langpacks-zh_CN
        glibc-common
    )
    local p
    for p in "${lang_pkgs[@]}"; do
        if dnf -q list --available "$p" >/dev/null 2>&1 || dnf -q list --installed "$p" >/dev/null 2>&1; then
            run dnf -y install "$p" || warn "Failed to install $p, continuing."
        else
            warn "Language package not available, skipping: $p"
        fi
    done

    # 安装常见中文字体/字库（按可用性安装）
    local font_pkgs=(
        google-noto-sans-cjk-ttf-fonts
        google-noto-serif-cjk-ttf-fonts
        google-noto-cjk-fonts-common
        wqy-microhei-fonts
        wqy-zenhei-fonts
    )
    for p in "${font_pkgs[@]}"; do
        if dnf -q list --available "$p" >/dev/null 2>&1 || dnf -q list --installed "$p" >/dev/null 2>&1; then
            run dnf -y install "$p" || warn "Failed to install $p, continuing."
        fi
    done

    ok "Chinese language packs/fonts installed (system locale unchanged)."
}

# 设置主机名（可选）
set_hostname() {
    if [[ -z "$NEW_HOSTNAME" ]]; then
        warn "NEW_HOSTNAME is empty. Skipping hostname change."
        return 0
    fi

    log "Setting hostname to: $NEW_HOSTNAME"
    run hostnamectl set-hostname "$NEW_HOSTNAME"

    # 确保 /etc/hosts 中有主机名解析（避免部分程序解析主机名告警）
    if grep -qE "[[:space:]]${NEW_HOSTNAME}([[:space:]]|$)" /etc/hosts; then
        :
    else
        echo "127.0.1.1 ${NEW_HOSTNAME}" >> /etc/hosts
    fi
    ok "Hostname set to: $(hostnamectl --static)"
}

# 配置 SELinux（可选关闭）
configure_selinux() {
    if [[ "$DISABLE_SELINUX" != "yes" ]]; then
        log "DISABLE_SELINUX!=yes, skipping SELinux changes."
        return 0
    fi

    log "Disabling SELinux (config + current session when possible)..."

    # 1) 修改配置文件（重启后生效）
    if [[ -f /etc/selinux/config ]]; then
        backup_file /etc/selinux/config
        sed -i 's/^SELINUX=.*/SELINUX=disabled/g' /etc/selinux/config
        ok "SELinux config set to disabled."
    else
        warn "/etc/selinux/config not found."
    fi

    # 2) 尝试立即切换为宽容模式（当前会话生效；已禁用时可能失败，忽略）
    if command -v getenforce >/dev/null 2>&1; then
        local state
        state="$(getenforce || true)"
        if [[ "$state" == "Enforcing" || "$state" == "Permissive" ]]; then
            setenforce 0 || warn "Could not setenforce 0 (may already be disabled)."
        fi
        ok "Current SELinux state: $(getenforce || echo unknown)"
    fi
}

# 配置防火墙（firewalld）
configure_firewalld() {
    log "Configuring firewalld..."
    run dnf -y install firewalld
    run systemctl enable --now firewalld

    # 放行常用 Web 服务端口（HTTP/HTTPS）
    run firewall-cmd --permanent --add-service=http
    run firewall-cmd --permanent --add-service=https

    # SSH 端口放行规则：
    # - 默认 22 端口：直接放行 ssh 服务
    # - 自定义端口：放行指定 TCP 端口（例如 2222/tcp）
    if [[ "$ENABLE_SSHD" == "yes" ]]; then
        if [[ "$SSH_PORT" == "22" ]]; then
            run firewall-cmd --permanent --add-service=ssh
        else
            # 这里采用“额外放行自定义端口”的方式，简单且安全
            # 如需严格策略，可手动移除 ssh 服务（默认 22）
            run firewall-cmd --permanent --add-port="${SSH_PORT}/tcp"
        fi
    else
        # 如果用户不让脚本管理 SSH，也默认保留 ssh 服务规则，避免误断联
        run firewall-cmd --permanent --add-service=ssh
    fi

    # 可选：放行 Cockpit 服务（9090）
    if [[ "$ENABLE_COCKPIT" == "yes" ]]; then
        run firewall-cmd --permanent --add-service=cockpit
    fi

    # 重新加载防火墙规则使其生效
    run firewall-cmd --reload
    ok "Firewalld configured."
    firewall-cmd --list-all || true
}

# 可选：安装 Cockpit Web 控制台
install_cockpit() {
    if [[ "$ENABLE_COCKPIT" != "yes" ]]; then
        log "ENABLE_COCKPIT!=yes, skipping Cockpit."
        return 0
    fi

    log "Installing Cockpit..."
    run dnf -y install cockpit cockpit-storaged cockpit-packagekit
    run systemctl enable --now cockpit.socket
    ok "Cockpit installed and enabled (port 9090/service cockpit)."
}

# =========================
# SSH 远程访问配置
# =========================

# 配置并启用 SSHD（支持自定义端口）
configure_sshd() {
    if [[ "$ENABLE_SSHD" != "yes" ]]; then
        log "ENABLE_SSHD!=yes, skipping SSH server setup."
        return 0
    fi

    log "Configuring OpenSSH server (remote access)..."
    run dnf -y install openssh-server openssh-clients

    # 校验端口号合法性
    if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
        die "Invalid SSH_PORT: $SSH_PORT"
    fi

    # 确保主配置文件包含 drop-in 目录（AlmaLinux 8/9/10 默认通常已包含）
    local main_cfg="/etc/ssh/sshd_config"
    if [[ -f "$main_cfg" ]] && ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$main_cfg"; then
        backup_file "$main_cfg"
        echo 'Include /etc/ssh/sshd_config.d/*.conf' >> "$main_cfg"
        warn "Added Include directive to $main_cfg"
    fi

    # 使用 drop-in 配置文件，避免直接改主配置导致升级冲突
    run mkdir -p /etc/ssh/sshd_config.d
    local dropin="/etc/ssh/sshd_config.d/99-init-script.conf"
    backup_file "$dropin" 2>/dev/null || true

    # 写入 SSH 配置（端口/登录策略等）
    cat > "$dropin" <<EOF
# Managed by almalinux_init_script.sh
# 由初始化脚本自动生成

Port ${SSH_PORT}
AddressFamily any
ListenAddress 0.0.0.0
# ListenAddress ::

PermitRootLogin ${SSH_PERMIT_ROOT_LOGIN}
PasswordAuthentication ${SSH_PASSWORD_AUTH}
PubkeyAuthentication yes
UseDNS no
Subsystem sftp /usr/libexec/openssh/sftp-server
EOF

    ok "Wrote SSH drop-in config: $dropin"

    # 如果使用非 22 端口，且 SELinux 当前是 Enforcing/Permissive，则需要放行端口标签
    # 否则 sshd 可能因 SELinux 限制无法监听新端口
    if [[ "$SSH_PORT" != "22" ]]; then
        if command -v getenforce >/dev/null 2>&1; then
            local se_state
            se_state="$(getenforce || true)"
            if [[ "$se_state" == "Enforcing" || "$se_state" == "Permissive" ]]; then
                run dnf -y install policycoreutils-python-utils
                # 已存在则跳过；不存在则添加（add 失败时尝试 modify）
                if semanage port -l | awk '{print $1,$3}' | grep -qw "ssh_port_t ${SSH_PORT}/tcp"; then
                    ok "SELinux already allows ssh_port_t on tcp/${SSH_PORT}"
                else
                    run semanage port -a -t ssh_port_t -p tcp "$SSH_PORT" || run semanage port -m -t ssh_port_t -p tcp "$SSH_PORT"
                    ok "SELinux ssh_port_t updated for tcp/${SSH_PORT}"
                fi
            fi
        fi
    fi

    # 先校验配置语法，再启动/重载服务，避免把 sshd 改坏
    run sshd -t
    run systemctl enable --now sshd
    run systemctl reload sshd || run systemctl restart sshd
    ok "SSHD is enabled and running (port ${SSH_PORT})."
}

# 可选：SSH 密钥处理（导入已有公钥 / 新生成密钥对）
setup_ssh_key() {
    if [[ "$SSH_KEY_MODE" == "skip" ]]; then
        log "SSH_KEY_MODE=skip, skipping SSH key setup."
        return 0
    fi

    local ssh_dir="/root/.ssh"
    local auth_keys="$ssh_dir/authorized_keys"

    # 创建 .ssh 目录并设置正确权限（否则 sshd 可能拒绝密钥登录）
    run install -d -m 700 "$ssh_dir"
    run touch "$auth_keys"
    run chmod 600 "$auth_keys"

    case "$SSH_KEY_MODE" in
        import)
            log "Importing SSH public key..."
            # 优先级：SSH_PUBKEY > SSH_PUBKEY_FILE > KEY_ZIP
            if [[ -n "$SSH_PUBKEY" ]]; then
                if ! grep -Fqx "$SSH_PUBKEY" "$auth_keys"; then
                    echo "$SSH_PUBKEY" >> "$auth_keys"
                    ok "Public key appended to $auth_keys"
                else
                    ok "Public key already present."
                fi
            elif [[ -n "$SSH_PUBKEY_FILE" && -f "$SSH_PUBKEY_FILE" ]]; then
                local pub_from_file
                pub_from_file="$(tr -d '\r' < "$SSH_PUBKEY_FILE" | head -n 1)"
                [[ -n "$pub_from_file" ]] || die "Public key file is empty: $SSH_PUBKEY_FILE"
                if ! grep -Fqx "$pub_from_file" "$auth_keys"; then
                    echo "$pub_from_file" >> "$auth_keys"
                    ok "Public key imported from file: $SSH_PUBKEY_FILE"
                else
                    ok "Public key already present."
                fi
            elif [[ -f "$KEY_ZIP" ]]; then
                run dnf -y install unzip
                local tmpdir
                tmpdir="$(mktemp -d)"
                unzip -o "$KEY_ZIP" -d "$tmpdir" >/dev/null

                # 查找 zip 包中的公钥文件（*.pub）
                local pub
                pub="$(find "$tmpdir" -type f -name '*.pub' | head -n 1 || true)"
                [[ -n "$pub" ]] || { rm -rf "$tmpdir"; die "No .pub file found in $KEY_ZIP"; }

                # 避免重复写入同一公钥
                if ! grep -Fqx "$(cat "$pub")" "$auth_keys"; then
                    cat "$pub" >> "$auth_keys"
                fi
                rm -rf "$tmpdir"
                ok "Public key imported from $KEY_ZIP"
            else
                die "SSH_KEY_MODE=import but no public key source found (set SSH_PUBKEY / SSH_PUBKEY_FILE / KEY_ZIP)."
            fi
            ;;
        generate)
            log "Generating new SSH key pair..."
            command -v ssh-keygen >/dev/null 2>&1 || run dnf -y install openssh-clients

            # 根据密钥类型给默认文件名兜底
            if [[ -z "$SSH_KEY_FILE" ]]; then
                if [[ "$SSH_KEY_TYPE" == "rsa" ]]; then
                    SSH_KEY_FILE="/root/.ssh/id_rsa"
                else
                    SSH_KEY_FILE="/root/.ssh/id_ed25519"
                fi
            fi

            local key_dir
            key_dir="$(dirname "$SSH_KEY_FILE")"
            run install -d -m 700 "$key_dir"

            # 避免误覆盖已有密钥
            if [[ -f "$SSH_KEY_FILE" || -f "${SSH_KEY_FILE}.pub" ]]; then
                die "Key file already exists: $SSH_KEY_FILE (or .pub). Please choose another path."
            fi

            # 生成默认注释（优先使用当前主机名）
            local key_comment="$SSH_KEY_COMMENT"
            if [[ -z "$key_comment" ]]; then
                key_comment="root@$(hostname -s 2>/dev/null || echo almalinux)"
            fi

            case "$SSH_KEY_TYPE" in
                ed25519)
                    run ssh-keygen -t ed25519 -C "$key_comment" -f "$SSH_KEY_FILE" -N ""
                    ;;
                rsa)
                    run ssh-keygen -t rsa -b 4096 -C "$key_comment" -f "$SSH_KEY_FILE" -N ""
                    ;;
                *)
                    die "Unsupported SSH_KEY_TYPE: $SSH_KEY_TYPE (use ed25519|rsa)"
                    ;;
            esac

            run chmod 600 "$SSH_KEY_FILE"
            run chmod 644 "${SSH_KEY_FILE}.pub"

            local pub_generated
            pub_generated="$(cat "${SSH_KEY_FILE}.pub")"
            if ! grep -Fqx "$pub_generated" "$auth_keys"; then
                echo "$pub_generated" >> "$auth_keys"
            fi

            GENERATED_SSH_KEY_PRIVATE="$SSH_KEY_FILE"
            GENERATED_SSH_KEY_PUBLIC="${SSH_KEY_FILE}.pub"
            ok "SSH key pair generated."
            ;;
        *)
            die "Invalid SSH_KEY_MODE: $SSH_KEY_MODE (use skip|import|generate)"
            ;;
    esac

    # 如果 SSH 服务由本脚本管理，则重新校验并重载配置
    if [[ "$ENABLE_SSHD" == "yes" ]]; then
        run sshd -t
        run systemctl reload sshd || run systemctl restart sshd
    fi

    ok "SSH key setup completed (mode=${SSH_KEY_MODE})."
    warn "If you plan to disable password login, test key login first (port: ${SSH_PORT})."
}

# =========================
# 可选：静态 IP 配置（nmcli）
# =========================

# 通过 nmcli 设置静态 IP（推荐用于 AlmaLinux 8/9/10）
# 参数: <连接名> <IP/CIDR> <网关> <DNS>
configure_static_ip_nmcli() {
    local con="$1" ipcidr="$2" gw="$3" dns="$4"
    log "Configuring static IP via nmcli on connection '$con'..."
    run nmcli con mod "$con" ipv4.addresses "$ipcidr"
    run nmcli con mod "$con" ipv4.gateway "$gw"
    run nmcli con mod "$con" ipv4.dns "$dns"
    run nmcli con mod "$con" ipv4.method manual
    run nmcli con mod "$con" connection.autoconnect yes
    run nmcli con up "$con"
    ok "Static IP configured for $con."
}

# 根据人工输入配置静态 IP（默认不执行）
maybe_configure_static_ip() {
    [[ "${SET_STATIC_IP:-no}" == "yes" ]] || return 0

    # 基本校验（避免空值导致 nmcli 报错或错误配置）
    [[ -n "$NET_INTERFACE" && -n "$NET_IP" && -n "$NET_MASK" && -n "$NET_GATEWAY" ]] || \
        die "Incomplete static IP input (need interface/IP/mask/gateway)."

    # 支持两种掩码格式：
    # - CIDR 前缀（如 24）
    # - 点分十进制掩码（如 255.255.255.0），会尝试用 python3 转换
    local prefix="$NET_MASK"
    if [[ "$NET_MASK" == *.* ]]; then
        if command -v python3 >/dev/null 2>&1; then
            prefix="$(python3 - <<PY
import ipaddress
print(ipaddress.IPv4Network('0.0.0.0/$NET_MASK').prefixlen)
PY
)"
        else
            die "Netmask format detected but python3 not available to convert. Use CIDR prefix (e.g. 24)."
        fi
    fi

    configure_static_ip_nmcli "$NET_INTERFACE" "${NET_IP}/${prefix}" "$NET_GATEWAY" "${NET_DNS:-1.1.1.1}"
}

# =========================
# 内核升级
# =========================

# 配置内核保留策略（避免旧内核被自动清理）
configure_kernel_retention() {
    local dnf_conf="/etc/dnf/dnf.conf"
    [[ -f "$dnf_conf" ]] || { warn "$dnf_conf not found, skipping kernel retention config."; return 0; }

    backup_file "$dnf_conf"

    # 设置 installonly_limit，保留多个旧内核（便于回滚）
    if grep -q '^installonly_limit=' "$dnf_conf"; then
        sed -i "s/^installonly_limit=.*/installonly_limit=${KERNEL_KEEP_LIMIT}/" "$dnf_conf"
    else
        echo "installonly_limit=${KERNEL_KEEP_LIMIT}" >> "$dnf_conf"
    fi

    ok "Kernel retention configured (installonly_limit=${KERNEL_KEEP_LIMIT})."
}

# 内核升级模块（支持 stable/latest）
upgrade_kernel() {
    if [[ "$ENABLE_KERNEL_UPGRADE" != "yes" ]]; then
        log "ENABLE_KERNEL_UPGRADE!=yes, skipping kernel upgrade."
        return 0
    fi

    log "Kernel upgrade module (channel=${KERNEL_CHANNEL})..."
    configure_kernel_retention

    local before after
    before="$(uname -r)"

    case "$KERNEL_CHANNEL" in
        stable)
            # 使用 AlmaLinux 官方仓库内核（稳定）
            log "Upgrading kernel from official AlmaLinux repositories (stable channel)..."
            run dnf -y upgrade kernel kernel-core kernel-modules kernel-tools kernel-tools-libs --refresh || \
                run dnf -y upgrade kernel --refresh
            ;;
        latest)
            # 使用 ELRepo kernel-ml（主线最新）
            log "Upgrading kernel from ELRepo kernel-ml (latest/mainline channel)..."
            run rpm --import https://www.elrepo.org/RPM-GPG-KEY-elrepo.org

            # 安装 ELRepo 源（按系统主版本）
            if ! rpm -q elrepo-release >/dev/null 2>&1; then
                run dnf -y install "https://www.elrepo.org/elrepo-release-${OS_MAJOR}.el${OS_MAJOR}.elrepo.noarch.rpm"
            else
                ok "elrepo-release already installed."
            fi

            # 安装最新主线内核（保留旧内核，不卸载）
            run dnf -y --enablerepo=elrepo-kernel install kernel-ml kernel-ml-core kernel-ml-modules kernel-ml-tools kernel-ml-tools-libs || \
                run dnf -y --enablerepo=elrepo-kernel install kernel-ml

            # 尝试将新内核设为默认启动项（系统下次重启生效）
            if command -v grubby >/dev/null 2>&1; then
                local new_kernel
                new_kernel="$(ls -1 /boot/vmlinuz-*elrepo* 2>/dev/null | sort -V | tail -n 1 || true)"
                if [[ -n "$new_kernel" ]]; then
                    run grubby --set-default="$new_kernel" || warn "Failed to set default kernel via grubby."
                    ok "Default boot kernel set to: $new_kernel"
                else
                    warn "No ELRepo kernel image found under /boot; skipping grub default update."
                fi
            else
                warn "grubby not found; skipping default boot kernel update."
            fi
            ;;
        *)
            die "Invalid KERNEL_CHANNEL: $KERNEL_CHANNEL (use stable|latest)"
            ;;
    esac

    after="$(rpm -q kernel kernel-ml 2>/dev/null | tail -n 5 || true)"
    ok "Kernel upgrade step finished. Current running kernel: ${before}"
    log "Installed kernel packages (recent):"
    echo "${after:-<none>}" | sed 's/^/  - /'
    warn "Kernel changes take effect after reboot. Old kernels are kept (installonly_limit=${KERNEL_KEEP_LIMIT})."
}

# =========================
# 安全与运维组件
# =========================

# 安装并配置 fail2ban（保护 SSH）
configure_fail2ban() {
    if [[ "$INSTALL_FAIL2BAN" != "yes" ]]; then
        log "INSTALL_FAIL2BAN!=yes, skipping fail2ban."
        return 0
    fi

    log "Installing and configuring fail2ban..."
    run dnf -y install fail2ban
    # firewalld 集成包（不同发行版命名可能不同，缺失时不阻断）
    dnf -y install fail2ban-firewalld >/dev/null 2>&1 || warn "fail2ban-firewalld not installed separately (may already be included)."

    # 使用 jail.local 覆盖默认配置，避免直接修改 jail.conf
    local jail_local="/etc/fail2ban/jail.local"
    backup_file "$jail_local" 2>/dev/null || true

    cat > "$jail_local" <<EOF
# Managed by almalinux_init_script.sh
# 由初始化脚本自动生成

[DEFAULT]
# 默认封禁时长（秒）
bantime = 1h
# 检测窗口（秒）
findtime = 10m
# 最大失败次数
maxretry = 5
backend = systemd
# 与 firewalld 集成
banaction = firewallcmd-rich-rules[actiontype=<multiport>]
banaction_allports = firewallcmd-rich-rules[actiontype=<allports>]

[sshd]
enabled = true
port = ${SSH_PORT}
logpath = %(sshd_log)s
EOF

    ok "Wrote fail2ban config: $jail_local"

    run systemctl enable --now fail2ban
    run fail2ban-client reload || run systemctl restart fail2ban
    ok "fail2ban is enabled and running (sshd jail on port ${SSH_PORT})."
}

# 安装并配置 dnf-automatic（自动更新）
configure_dnf_automatic() {
    if [[ "$INSTALL_DNF_AUTOMATIC" != "yes" ]]; then
        log "INSTALL_DNF_AUTOMATIC!=yes, skipping dnf-automatic."
        return 0
    fi

    log "Installing and configuring dnf-automatic..."
    run dnf -y install dnf-automatic

    local conf="/etc/dnf/automatic.conf"
    if [[ -f "$conf" ]]; then
        backup_file "$conf"
        # 设置更新类型（security/default）和是否自动应用更新
        sed -i "s/^upgrade_type =.*/upgrade_type = ${DNF_AUTOMATIC_UPGRADE_TYPE}/" "$conf" || true
        sed -i "s/^apply_updates =.*/apply_updates = ${DNF_AUTOMATIC_APPLY_UPDATES}/" "$conf" || true
        sed -i "s/^download_updates =.*/download_updates = yes/" "$conf" || true

        # 如果配置项不存在则追加（兼容不同默认文件格式）
        grep -q '^upgrade_type =' "$conf" || echo "upgrade_type = ${DNF_AUTOMATIC_UPGRADE_TYPE}" >> "$conf"
        grep -q '^apply_updates =' "$conf" || echo "apply_updates = ${DNF_AUTOMATIC_APPLY_UPDATES}" >> "$conf"
        grep -q '^download_updates =' "$conf" || echo "download_updates = yes" >> "$conf"
    else
        warn "$conf not found; skipping config edits."
    fi

    # AlmaLinux 8/9/10 使用 systemd timer（不同版本 timer 名称可能不同）
    # apply_updates=yes 时优先使用 install timer；否则使用 download/notifyonly timer
    local timer=""
    if [[ "${DNF_AUTOMATIC_APPLY_UPDATES}" == "yes" ]]; then
        if systemctl list-unit-files | grep -q '^dnf-automatic-install.timer'; then
            timer="dnf-automatic-install.timer"
        elif systemctl list-unit-files | grep -q '^dnf-automatic.timer'; then
            timer="dnf-automatic.timer"
        fi
    else
        if systemctl list-unit-files | grep -q '^dnf-automatic-download.timer'; then
            timer="dnf-automatic-download.timer"
        elif systemctl list-unit-files | grep -q '^dnf-automatic.timer'; then
            timer="dnf-automatic.timer"
        fi
    fi

    if [[ -n "$timer" ]]; then
        run systemctl enable --now "$timer"
        ok "Enabled timer: $timer"
    else
        warn "dnf-automatic timer unit not found. Please check manually."
    fi

    ok "dnf-automatic configured (upgrade_type=${DNF_AUTOMATIC_UPGRADE_TYPE}, apply_updates=${DNF_AUTOMATIC_APPLY_UPDATES})."
}

# 配置 journald 日志大小限制
configure_journald() {
    if [[ "$CONFIGURE_JOURNALD" != "yes" ]]; then
        log "CONFIGURE_JOURNALD!=yes, skipping journald config."
        return 0
    fi

    log "Configuring journald limits..."
    run mkdir -p /etc/systemd/journald.conf.d

    local dropin="/etc/systemd/journald.conf.d/99-init-script.conf"
    backup_file "$dropin" 2>/dev/null || true

    cat > "$dropin" <<EOF
# Managed by almalinux_init_script.sh
# 由初始化脚本自动生成

[Journal]
# 持久日志最大占用磁盘空间
SystemMaxUse=${JOURNALD_SYSTEM_MAX_USE}
# 单个日志文件最大大小
SystemMaxFileSize=${JOURNALD_SYSTEM_MAX_FILE_SIZE}
# 内存/运行时日志最大占用
RuntimeMaxUse=${JOURNALD_RUNTIME_MAX_USE}
# 启用持久化存储（目录存在时生效）
Storage=persistent
EOF

    ok "Wrote journald drop-in: $dropin"

    # 重启 journald 使配置生效
    run systemctl restart systemd-journald
    ok "journald configured (SystemMaxUse=${JOURNALD_SYSTEM_MAX_USE}, RuntimeMaxUse=${JOURNALD_RUNTIME_MAX_USE})."
}

# =========================
# 清理与重启
# =========================

# 清理临时/敏感文件（仅删除脚本明确使用的文件，不做全盘扫描）
cleanup() {
    log "Cleaning up temporary files..."

    # 如果导入模式使用了 key.zip，默认删除（可通过 KEEP_KEY_ZIP=yes 保留）
    if [[ "${SSH_KEY_MODE}" == "import" && -f "$KEY_ZIP" && "${KEEP_KEY_ZIP:-no}" != "yes" ]]; then
        rm -f -- "$KEY_ZIP"
        ok "Removed $KEY_ZIP"
    fi

    # 清理 DNF 缓存与无用依赖
    run dnf -y autoremove || true
    run dnf -y clean all || true
    ok "Cleanup done."
}

# 根据配置决定是否重启
maybe_reboot() {
    case "$REBOOT_AFTER" in
        yes)
            warn "Rebooting system now..."
            reboot
            ;;
        no)
            ok "Reboot skipped."
            ;;
        ask)
            if confirm "Reboot now? (recommended after kernel/SELinux changes)"; then
                warn "Rebooting..."
                reboot
            else
                ok "Reboot skipped."
            fi
            ;;
        *)
            warn "Unknown REBOOT_AFTER='$REBOOT_AFTER' (use ask|yes|no). Skipping reboot."
            ;;
    esac
}

# =========================
# 主流程
# =========================
main() {
    # 1) 显示标题并做基础检查
    title
    require_root
    check_os

    # 2) 收集人工输入（主机名 / SSH端口 / 可选静态IP）
    collect_user_input

    # 3) 打印关键配置，防止误操作
    log "Configuration:"
    log "  LOG_FILE=$LOG_FILE"
    log "  TIMEZONE=$TIMEZONE"
    log "  CONFIGURE_CHINESE_SUPPORT=${CONFIGURE_CHINESE_SUPPORT} (install Chinese langpacks/fonts only, no locale switch)"
    log "  CA_MIRROR=$CA_MIRROR"
    log "  NEW_HOSTNAME=${NEW_HOSTNAME:-<skip>}"
    log "  DISABLE_SELINUX=$DISABLE_SELINUX"
    log "  ENABLE_SSHD=$ENABLE_SSHD (port=${SSH_PORT}, root_login=${SSH_PERMIT_ROOT_LOGIN}, password_auth=${SSH_PASSWORD_AUTH})"
    log "  ENABLE_COCKPIT=$ENABLE_COCKPIT"
    log "  SET_STATIC_IP=$SET_STATIC_IP"
    log "  SSH_KEY_MODE=$SSH_KEY_MODE"
    log "  INSTALL_FAIL2BAN=$INSTALL_FAIL2BAN"
    log "  INSTALL_DNF_AUTOMATIC=$INSTALL_DNF_AUTOMATIC (type=${DNF_AUTOMATIC_UPGRADE_TYPE}, apply=${DNF_AUTOMATIC_APPLY_UPDATES})"
    log "  CONFIGURE_JOURNALD=$CONFIGURE_JOURNALD"
    log "  ENABLE_KERNEL_UPGRADE=$ENABLE_KERNEL_UPGRADE (channel=${KERNEL_CHANNEL}, keep_limit=${KERNEL_KEEP_LIMIT})"

    # 4) 执行前确认
    if ! confirm "Proceed with initialization on this AlmaLinux server?"; then
        die "Cancelled by user."
    fi

    # 5) 软件源切换 + 系统更新
    switch_to_ca_mirror
    dnf_refresh_and_upgrade
    install_epel
    upgrade_kernel

    # 6) 基础系统配置
    set_timezone
    setup_chrony
    install_common_packages
    configure_chinese_support
    configure_selinux
    configure_journald

    # 7) 远程访问与网络相关配置
    configure_sshd
    configure_firewalld
    #install_cockpit
    set_hostname
    setup_ssh_key
    maybe_configure_static_ip

    # 8) 安全与自动更新
    configure_fail2ban
    configure_dnf_automatic

    # 9) 清理与结束提示
    cleanup

    echo
    ok "All done."
    echo -e "${YELLOW}Notes:${NC}"
    echo -e "  - Log file: ${LOG_FILE}"
    echo -e "  - Mirror switched to: ${CA_MIRROR}"
    echo -e "  - Timezone: ${TIMEZONE}"
    if [[ "$CONFIGURE_CHINESE_SUPPORT" == "yes" ]]; then
        echo -e "  - Chinese support: language packs/fonts installed (system locale unchanged)"
    fi
    echo -e "  - SELinux: $( [[ "$DISABLE_SELINUX" == "yes" ]] && echo 'disabled (reboot required)' || echo 'unchanged' )"
    if [[ "$ENABLE_SSHD" == "yes" ]]; then
        echo -e "  - SSH: enabled on port ${SSH_PORT} (remote access ready)."
        echo -e "  - Test SSH login now: ssh -p ${SSH_PORT} root@<server-ip>"
        if [[ "$SSH_PASSWORD_AUTH" == "yes" ]]; then
            echo -e "  - Password auth is enabled. For better security, switch to key auth then set SSH_PASSWORD_AUTH=no."
        fi
    fi
    if [[ "$INSTALL_FAIL2BAN" == "yes" ]]; then
        echo -e "  - fail2ban: enabled (sshd jail, port ${SSH_PORT})"
    fi
    if [[ "$INSTALL_DNF_AUTOMATIC" == "yes" ]]; then
        echo -e "  - dnf-automatic: enabled (upgrade_type=${DNF_AUTOMATIC_UPGRADE_TYPE}, apply_updates=${DNF_AUTOMATIC_APPLY_UPDATES})"
    fi
    if [[ "$CONFIGURE_JOURNALD" == "yes" ]]; then
        echo -e "  - journald: limited (SystemMaxUse=${JOURNALD_SYSTEM_MAX_USE}, RuntimeMaxUse=${JOURNALD_RUNTIME_MAX_USE})"
    fi
    if [[ "$ENABLE_KERNEL_UPGRADE" == "yes" ]]; then
        echo -e "  - kernel: upgrade module executed (channel=${KERNEL_CHANNEL}, keep_limit=${KERNEL_KEEP_LIMIT}, reboot required to apply new kernel)"
    fi
    if [[ "$SSH_KEY_MODE" == "import" ]]; then
        echo -e "  - SSH key: imported to /root/.ssh/authorized_keys"
    elif [[ "$SSH_KEY_MODE" == "generate" ]]; then
        echo -e "  - SSH key: generated"
        echo -e "  - Private key: ${GENERATED_SSH_KEY_PRIVATE}"
        echo -e "  - Public key : ${GENERATED_SSH_KEY_PUBLIC}"
        echo -e "  - Authorized keys: /root/.ssh/authorized_keys"
        echo -e "  - IMPORTANT: copy the private key to your local machine and keep it safe."
    fi

    # 10) 按需重启
    maybe_reboot
}

# 脚本入口（支持传参扩展，当前主要通过环境变量配置）
main "$@"
