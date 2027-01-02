#!/bin/bash
# ==============================================================================
# RHEL 系初始化脚本（Rocky/Alma/CentOS Stream/RHEL 8/9/10）
# ------------------------------------------------------------------------------
# 参考: centos_oneclick_script.sh by Aliao (https://github.com/vod-ka/centos7_init_script)
# 适用系统: Rocky Linux / AlmaLinux / CentOS Stream / RHEL 8 / 9 / 10 (x86_64)
# 说明: “切换 AlmaLinux CA 镜像源”步骤仅在 AlmaLinux 上执行，其他发行版自动跳过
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
#  10) 创建 VPS 管理普通用户（用户名人工输入，密码可手动输入或留空随机生成并在结束时打印，加入 wheel 可 sudo 提权）
#  11) 配置 SSH 密钥登录（import=导入预上传公私钥 / generate=直接生成密钥对；必须有结果否则报错暂停）
#  12) SSH 安全加固（允许 root SSH 登录、禁用密码认证、仅密钥登录、AllowUsers 白名单）
#  13) 配置并启用 SSH 远程登录（支持自定义端口）
#  14) 安装并配置 fail2ban（SSH 防暴力破解）
#  15) 安装并配置 dnf-automatic（自动更新）
#  16) 配置 journald 日志限制（防止日志占满磁盘）
#  17) 可选：配置静态 IP
#
# 使用说明:
#   - 脚本运行时会人工输入/确认关键参数（主机名、管理员用户名/密码、SSH 端口、SSH 密钥来源等）
#   - 静态 IP 相关信息（网卡/IP/掩码/网关/DNS）在选择配置静态 IP 后再手动输入
#   - 也可通过环境变量预填，减少交互
#   - 建议以 root 身份运行
#   - 重要：脚本会禁用 SSH 密码登录（仅密钥登录），请先确保密钥可用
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
echo "[INFO] Log file / 日志文件: $LOG_FILE"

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
# 管理员用户（VPS 日常管理）
# -------------------------
# 是否创建用于后续 VPS 管理的普通用户（建议开启）
CREATE_ADMIN_USER="${CREATE_ADMIN_USER:-yes}"   # yes/no

# 管理员用户名（运行时人工输入；也可通过环境变量预填）
ADMIN_USERNAME="${ADMIN_USERNAME:-}"

# 管理员密码（留空则脚本自动生成强随机密码，并在脚本结束时打印；运行时也可手动输入）
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
ADMIN_PASSWORD_GENERATED="no"

# -------------------------
# SSH（远程登录）配置
# -------------------------
# 是否启用 SSH 服务（安装 openssh-server 并 enable --now sshd）
ENABLE_SSHD="${ENABLE_SSHD:-yes}"        # yes/no

# SSH 端口（可改为 2222 等自定义端口；脚本运行时也会提示确认/修改）
SSH_PORT="${SSH_PORT:-22}"               # 1-65535

# SSH 安全策略（本脚本默认：允许 root SSH 登录、禁用密码认证、仅密钥登录）
SSH_PERMIT_ROOT_LOGIN="${SSH_PERMIT_ROOT_LOGIN:-yes}"  # no/yes/prohibit-password
SSH_PASSWORD_AUTH="${SSH_PASSWORD_AUTH:-no}"           # no/yes
SSH_ALLOW_USERS="${SSH_ALLOW_USERS:-}"                 # 空则运行时自动设为 ADMIN_USERNAME（允许 root 登录时会自动追加 root）

# -------------------------
# 可选功能
# -------------------------
# SSH 密钥处理
# 模式：
# - import   : 从指定路径导入已有公钥/私钥到管理员用户 ~/.ssh（并写入 authorized_keys）
# - generate : 在管理员用户 ~/.ssh 下新生成密钥对，并将公钥写入 authorized_keys
# 注意：加固模式下不允许 skip（否则禁用密码后可能无法登录）
SSH_KEY_MODE="${SSH_KEY_MODE:-import}"    # import/generate

# import 模式参数
# - 推荐：分别指定 SSH_PUBKEY_FILE 与 SSH_PRIVATE_KEY_FILE（脚本会移动到管理员用户 ~/.ssh 并设置权限/属主）
# - 兼容：SSH_PUBKEY（公钥字符串）/ KEY_ZIP（仅导入公钥，不包含私钥）
SSH_PUBKEY="${SSH_PUBKEY:-}"             # 例如: "ssh-ed25519 AAAA... user@host"
SSH_PUBKEY_FILE="${SSH_PUBKEY_FILE:-}"  # 公钥文件路径，如 /root/mykey.pub
SSH_PRIVATE_KEY_FILE="${SSH_PRIVATE_KEY_FILE:-}" # 私钥文件路径，如 /root/mykey
KEY_ZIP="${KEY_ZIP:-$HOME/key.zip}"      # 兼容旧方式：zip 内包含 *.pub 公钥文件

# generate 模式参数
SSH_KEY_TYPE="${SSH_KEY_TYPE:-ed25519}" # ed25519/rsa
SSH_KEY_FILE="${SSH_KEY_FILE:-}"         # 私钥路径（留空则按管理员用户家目录自动生成）
SSH_KEY_COMMENT="${SSH_KEY_COMMENT:-}"  # 留空则在生成时自动使用 <admin>@<hostname>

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
NC='\033[0m'

log()   { echo -e "${BLUE}[INFO]${NC} $*"; }

ok()    { echo -e "${GREEN}[OK]${NC} $*"; }

warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }

err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# 输出错误并退出（带退出码）
die() {
    err "$*"
    exit 1
}

# 执行命令并打印（便于排查）
run() {
    log "RUN: $*"
    "$@"
}

# 必须 root 运行
require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "Please run as root. / 请使用 root 运行此脚本。"
    fi
}

# 检查系统是否为 AlmaLinux/Rocky/CentOS Stream/RHEL 8/9/10
check_os() {
    if [[ ! -f /etc/os-release ]]; then
        die "/etc/os-release not found. Unsupported system. / 未找到 /etc/os-release，不支持的系统。"
    fi

    # shellcheck disable=SC1091
    . /etc/os-release

    # 允许 almalinux / rocky / rhel / centos (stream)
    local ok_id="no"
    case "${ID:-}" in
        almalinux|rocky|rhel|centos) ok_id="yes" ;;
    esac

    if [[ "$ok_id" != "yes" ]]; then
        warn "Detected ID='${ID:-unknown}'. This script is tuned for AlmaLinux/RHEL family 8/9/10."
        warn "检测到系统 ID='${ID:-unknown}'，脚本主要适配 AlmaLinux/RHEL 系 8/9/10。"
        # 对于明显不匹配的系统直接退出，避免误改
        if [[ "${ID_LIKE:-}" != *"rhel"* && "${ID_LIKE:-}" != *"fedora"* ]]; then
            die "Unsupported OS. / 不支持的系统。"
        fi
    fi

    # 主版本号判断
    local major
    major="$(echo "${VERSION_ID:-0}" | cut -d. -f1)"
    if [[ "$major" != "8" && "$major" != "9" && "$major" != "10" ]]; then
        die "Unsupported version: ${VERSION_ID:-unknown}. Only 8/9/10 are supported. / 仅支持 8/9/10。"
    fi

    ok "OS check passed: ${PRETTY_NAME:-$ID $VERSION_ID} / 系统检查通过。"
}

# 备份文件（若存在）
backup_file() {
    local f="$1"
    if [[ -f "$f" ]]; then
        cp -a "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)"
        ok "Backup created / 已备份: $f"
    fi
}

# 交互确认（默认否）
confirm() {
    local prompt="$1"
    local ans
    read -r -p "${prompt} [y/N]: " ans || true
    [[ "$ans" == "y" || "$ans" == "Y" ]]
}

# 读取用户输入（支持默认值）
prompt_input() {
    local prompt="$1"
    local default="${2:-}"
    local ans

    if [[ -n "$default" ]]; then
        read -r -p "${prompt} [${default}]: " ans || true
        if [[ -z "$ans" ]]; then
            printf '%s\n' "$default"
        else
            printf '%s\n' "$ans"
        fi
    else
        read -r -p "${prompt}: " ans || true
        printf '%s\n' "$ans"
    fi
}

# 读取敏感输入（不回显；留空返回空字符串）
prompt_secret() {
    local prompt="$1"
    local ans
    read -r -s -p "${prompt}: " ans || true
    echo >&2
    printf '%s\n' "$ans"
}

# 校验管理员用户名（Linux 常见规则）
validate_admin_username() {
    local u="$1"
    [[ -n "$u" ]] || die "Admin username is empty. / 管理员用户名不能为空。"
    [[ "$u" != "root" ]] || die "Refusing to use root as admin user. / 不允许将 root 作为管理员用户。"
    [[ "$u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Invalid username '$u' (use lowercase letters/digits/_/-, start with letter/_ , max 32 chars). / 用户名格式无效。"
}

# 获取用户家目录
get_user_home() {
    local u="$1"
    local home_dir
    home_dir="$(getent passwd "$u" | cut -d: -f6 || true)"
    if [[ -z "$home_dir" ]]; then
        home_dir="/home/$u"
    fi
    printf '%s\n' "$home_dir"
}

# 生成随机密码（默认 20 位）
generate_random_password() {
    local len="${1:-20}"
    local pw=""
    if command -v openssl >/dev/null 2>&1; then
        pw="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9!@#%^_+=-' | head -c "$len" || true)"
    fi
    if [[ -z "$pw" ]]; then
        pw="$(LC_ALL=C tr -dc 'A-Za-z0-9!@#%^_+=-' </dev/urandom | head -c "$len" || true)"
    fi
    if [[ -z "$pw" ]]; then
        die "Failed to generate random password. / 生成随机密码失败。"
    fi
    printf '%s\n' "$pw"
}

# 创建管理员用户（不启用 SSH 密码登录；仅作为系统账户/提权账户）
create_admin_user() {
    if [[ "$CREATE_ADMIN_USER" != "yes" ]]; then
        warn "CREATE_ADMIN_USER!=yes, skipping admin user creation. / 未启用管理员用户创建，跳过。"
        return 0
    fi

    validate_admin_username "$ADMIN_USERNAME"

    if id "$ADMIN_USERNAME" >/dev/null 2>&1; then
        ok "Admin user already exists: $ADMIN_USERNAME / 管理员用户已存在。"
    else
        log "Creating admin user '$ADMIN_USERNAME'... / 正在创建管理员用户..."
        run useradd -m -s /bin/bash "$ADMIN_USERNAME"
        ok "Admin user created / 管理员用户已创建: $ADMIN_USERNAME"
    fi

    # 设置密码（手动输入或自动生成），用于本地登录/sudo 场景；SSH 仍将禁用密码认证
    if [[ -z "$ADMIN_PASSWORD" ]]; then
        ADMIN_PASSWORD="$(generate_random_password 20)"
        ADMIN_PASSWORD_GENERATED="yes"
        ok "Generated random password for $ADMIN_USERNAME (will be shown at the end). / 已为管理员用户生成随机密码（脚本结束时显示）。"
    else
        # 若是交互手动输入，collect_user_input 已提示；这里仅兜底标记
        if [[ "$ADMIN_PASSWORD_GENERATED" != "yes" ]]; then
            ADMIN_PASSWORD_GENERATED="no"
        fi
        ok "Using provided password for $ADMIN_USERNAME. / 已为管理员用户设置指定密码。"
    fi

    printf '%s:%s\n' "$ADMIN_USERNAME" "$ADMIN_PASSWORD" | chpasswd
    ok "Password set for admin user '$ADMIN_USERNAME'. / 已设置管理员用户密码。"
}

# 配置管理员用户 sudo 权限（wheel 组）
configure_admin_sudo() {
    if [[ "$CREATE_ADMIN_USER" != "yes" ]]; then
        log "CREATE_ADMIN_USER!=yes, skipping sudo configuration. / 未启用管理员用户创建，跳过 sudo 配置。"
        return 0
    fi

    validate_admin_username "$ADMIN_USERNAME"
    id "$ADMIN_USERNAME" >/dev/null 2>&1 || die "Admin user '$ADMIN_USERNAME' does not exist. / 管理员用户不存在，无法配置 sudo。"

    run usermod -aG wheel "$ADMIN_USERNAME"

    # 确保 /etc/sudoers 启用 wheel（RHEL 默认通常已启用；若被注释则放开）
    local sudoers="/etc/sudoers"
    if [[ -f "$sudoers" ]]; then
        if grep -Eq '^[[:space:]]*#[[:space:]]*%wheel[[:space:]]+ALL=\(ALL\)[[:space:]]+ALL' "$sudoers" && ! grep -Eq '^[[:space:]]*%wheel[[:space:]]+ALL=\(ALL\)[[:space:]]+ALL' "$sudoers"; then
            backup_file "$sudoers"
            sed -i 's/^[[:space:]]*#[[:space:]]*%wheel[[:space:]]\+ALL=(ALL)[[:space:]]\+ALL/%wheel ALL=(ALL) ALL/' "$sudoers"
            ok "Enabled %wheel sudo rule in /etc/sudoers / 已启用 wheel sudo 规则。"
        fi
        # 校验 sudoers 语法（失败则报错）
        if command -v visudo >/dev/null 2>&1; then
            run visudo -cf "$sudoers"
        fi
    fi

    ok "Admin user '$ADMIN_USERNAME' granted sudo via wheel group. / 管理员用户已加入 wheel 组，可通过 sudo 提权。"
}

# 收集运行时需要人工输入的配置
# 说明：
# - 主机名：可留空跳过
# - SSH 端口：启用 SSH 时提示输入（可直接回车使用默认值）
# - 静态 IP：默认先询问是否配置；仅在确认后才继续输入网络参数
collect_user_input() {
    echo
    log "Please provide required settings (press Enter to accept default/skip where allowed). / 请输入必要的配置信息（仅允许跳过的项目可直接按 Enter）。"

    # 主机名（可跳过）
    if [[ -z "$NEW_HOSTNAME" ]]; then
        NEW_HOSTNAME="$(prompt_input "Enter new hostname (leave empty to skip) / 请输入新主机名（留空则跳过）" "")"
    else
        log "NEW_HOSTNAME prefilled / 已预设主机名: $NEW_HOSTNAME"
    fi

    # SSH 端口（启用 SSH 时询问，支持自定义端口）
    if [[ "$ENABLE_SSHD" == "yes" ]]; then
        local port_input
        port_input="$(prompt_input "Enter SSH port / 请输入 SSH 端口" "$SSH_PORT")"
        SSH_PORT="$port_input"
    fi

    # 管理员用户（必须）
    if [[ "$CREATE_ADMIN_USER" == "yes" ]]; then
        while [[ -z "$ADMIN_USERNAME" ]]; do
            ADMIN_USERNAME="$(prompt_input "Enter admin username for VPS management (required) / 请输入用于VPS管理的普通用户名（必填）" "")"
            if [[ -z "$ADMIN_USERNAME" ]]; then
                warn "Admin username cannot be empty. / 管理员用户名不能为空。"
            fi
        done
        validate_admin_username "$ADMIN_USERNAME"
        ok "Admin user to create/use / 将创建/使用的管理员用户: $ADMIN_USERNAME"

        # 管理员密码（可手动输入；留空则脚本自动生成随机密码）
        if [[ -z "$ADMIN_PASSWORD" ]]; then
            local _admin_pw
            _admin_pw="$(prompt_secret "Enter password for admin user '${ADMIN_USERNAME}' (leave empty to auto-generate random password) / 请输入管理员用户 '${ADMIN_USERNAME}' 的密码（留空则系统自动生成随机密码）")"
            if [[ -n "$_admin_pw" ]]; then
                ADMIN_PASSWORD="$_admin_pw"
                ADMIN_PASSWORD_GENERATED="no"
                ok "Admin password set from manual input. / 已使用手动输入的管理员密码。"
            else
                ADMIN_PASSWORD=""
                ADMIN_PASSWORD_GENERATED="yes"
                ok "Admin password left empty; a random password will be generated. / 管理员密码留空，将自动生成随机密码。"
            fi
        else
            ADMIN_PASSWORD_GENERATED="no"
            warn "ADMIN_PASSWORD prefilled from environment; skipping prompt. / 已通过环境变量预设管理员密码，跳过交互输入。"
        fi
    fi

    # SSH 密钥处理（仅允许 import/generate；必须有结果）
    local kmode
    kmode="$(prompt_input "Choose SSH key mode (import/generate) / 请选择 SSH 密钥方式（import=导入已有公钥 / generate=直接生成密钥对）" "$SSH_KEY_MODE")"
    case "$kmode" in
        import|generate) SSH_KEY_MODE="$kmode" ;;
        skip)
            die "SSH_KEY_MODE=skip is not allowed because SSH password login is disabled (key-only). / 已禁用密码登录（仅密钥登录），不能跳过密钥配置。"
            ;;
        *)
            die "Unknown SSH key mode '$kmode' (allowed: import|generate). / 未知 SSH 密钥模式。"
            ;;
    esac

    if [[ "$SSH_KEY_MODE" == "import" ]]; then
        # 方式1：分别指定公钥/私钥路径（提前上传），脚本会移动到管理员用户 ~/.ssh
        if [[ -z "$SSH_PUBKEY" && -z "$SSH_PUBKEY_FILE" && -z "$SSH_PRIVATE_KEY_FILE" && ! -f "$KEY_ZIP" ]]; then
            SSH_PUBKEY_FILE="$(prompt_input "Enter public key file path to import (required, pre-uploaded) / 请输入要导入的公钥文件路径（必填，需提前上传）" "")"
            SSH_PRIVATE_KEY_FILE="$(prompt_input "Enter private key file path to import (required, pre-uploaded) / 请输入要导入的私钥文件路径（必填，需提前上传）" "")"
        fi

        # 若指定了公钥/私钥文件路径，则要求成对提供（避免只导入一半）
        if [[ -n "$SSH_PUBKEY_FILE" || -n "$SSH_PRIVATE_KEY_FILE" ]]; then
            [[ -n "$SSH_PUBKEY_FILE" && -n "$SSH_PRIVATE_KEY_FILE" ]] || die "Import mode requires both public key and private key file paths. / 导入模式需要同时指定公钥和私钥文件路径。"
            [[ -f "$SSH_PUBKEY_FILE" ]] || die "Public key file not found: $SSH_PUBKEY_FILE / 指定的公钥文件不存在。"
            [[ -f "$SSH_PRIVATE_KEY_FILE" ]] || die "Private key file not found: $SSH_PRIVATE_KEY_FILE / 指定的私钥文件不存在。"
        elif [[ -n "$SSH_PUBKEY" ]]; then
            warn "SSH_PUBKEY (string) provided without private key file; only public key will be installed. / 仅提供了公钥字符串，未提供私钥文件：将只安装公钥。"
        elif [[ -f "$KEY_ZIP" ]]; then
            warn "KEY_ZIP legacy mode selected; only public key will be imported from zip. / 使用了 KEY_ZIP 兼容模式：仅会从压缩包导入公钥。"
        else
            die "Import mode selected but no public/private key source provided. / 选择了导入公钥模式，但未提供公钥/私钥来源。"
        fi
    elif [[ "$SSH_KEY_MODE" == "generate" ]]; then
        # 方式2：直接创建密钥对
        SSH_KEY_TYPE="$(prompt_input "Choose SSH key type to generate (ed25519/rsa) / 请选择要生成的 SSH 密钥类型（ed25519/rsa）" "$SSH_KEY_TYPE")"
        case "$SSH_KEY_TYPE" in
            ed25519|rsa) ;;
            *) die "Unsupported SSH_KEY_TYPE: $SSH_KEY_TYPE (use ed25519|rsa) / 不支持的密钥类型。" ;;
        esac
        local default_key_file
        if [[ -n "$ADMIN_USERNAME" ]]; then
            if [[ "$SSH_KEY_TYPE" == "rsa" ]]; then
                default_key_file="/home/${ADMIN_USERNAME}/.ssh/id_rsa"
            else
                default_key_file="/home/${ADMIN_USERNAME}/.ssh/id_ed25519"
            fi
        else
            default_key_file="/root/.ssh/id_${SSH_KEY_TYPE}"
        fi
        if [[ -z "$SSH_KEY_FILE" ]]; then
            SSH_KEY_FILE="$(prompt_input "Enter private key output path / 请输入私钥保存路径" "$default_key_file")"
        fi
        [[ -n "$SSH_KEY_FILE" ]] || die "SSH_KEY_FILE is required in generate mode. / 生成模式下私钥路径不能为空。"
        if [[ -z "$SSH_KEY_COMMENT" ]]; then
            SSH_KEY_COMMENT="$(prompt_input "Enter SSH key comment / 请输入 SSH 密钥注释（comment）" "${ADMIN_USERNAME:-admin}@$(hostname -s 2>/dev/null || echo almalinux)")"
        fi
    fi

    # 是否配置静态 IP（人工确认）
    if [[ "$SET_STATIC_IP" != "yes" ]]; then
        if confirm "Configure static IP now? (not recommended over SSH unless you have console access) / 是否现在配置静态 IP？（SSH 远程执行时不建议，除非有控制台）"; then
            SET_STATIC_IP="yes"
        fi
    fi

    # 仅在需要配置静态 IP 时才收集网络参数
    if [[ "$SET_STATIC_IP" == "yes" ]]; then
        warn "Wrong static IP settings may disconnect SSH. / 静态 IP 配置错误可能导致 SSH 断开，请确认参数正确。"
        NET_INTERFACE="$(prompt_input "Enter network interface name (e.g. eth0/ens192) / 请输入网卡接口名（如 eth0/ens192）" "$NET_INTERFACE")"
        NET_IP="$(prompt_input "Enter static IP address (e.g. 192.168.1.100) / 请输入静态 IP 地址（如 192.168.1.100）" "$NET_IP")"
        NET_MASK="$(prompt_input "Enter netmask or CIDR prefix (e.g. 255.255.255.0 or 24) / 请输入子网掩码或 CIDR 前缀（如 255.255.255.0 或 24）" "$NET_MASK")"
        NET_GATEWAY="$(prompt_input "Enter gateway (e.g. 192.168.1.1) / 请输入网关（如 192.168.1.1）" "$NET_GATEWAY")"
        NET_DNS="$(prompt_input "Enter DNS server (e.g. 1.1.1.1) / 请输入 DNS 服务器（如 1.1.1.1）" "${NET_DNS:-1.1.1.1}")"
    fi

    # 内核升级选项（支持稳定版/最新版）
    if [[ "$ENABLE_KERNEL_UPGRADE" == "yes" ]]; then
        local kchan
        kchan="$(prompt_input "Choose kernel channel (stable/latest) / 请选择内核通道（stable=稳定版 / latest=最新版）" "$KERNEL_CHANNEL")"
        case "$kchan" in
            stable|latest) KERNEL_CHANNEL="$kchan" ;;
            *) warn "Unknown kernel channel '$kchan', fallback to 'stable'. / 未知的内核通道 '$kchan'，已回退为 'stable'。"; KERNEL_CHANNEL="stable" ;;
        esac
    fi

    # SSH 白名单（默认包含管理员用户；若允许 root 登录则自动追加 root）
    if [[ -z "$SSH_ALLOW_USERS" ]]; then
        if [[ "$CREATE_ADMIN_USER" == "yes" && -n "$ADMIN_USERNAME" ]]; then
            SSH_ALLOW_USERS="$ADMIN_USERNAME"
        elif [[ "$SSH_PERMIT_ROOT_LOGIN" == "yes" ]]; then
            SSH_ALLOW_USERS="root"
        fi
    fi
    if [[ "$SSH_PERMIT_ROOT_LOGIN" == "yes" && -n "$SSH_ALLOW_USERS" ]]; then
        if ! grep -Eq '(^|[[:space:]])root($|[[:space:]])' <<<"$SSH_ALLOW_USERS"; then
            SSH_ALLOW_USERS="${SSH_ALLOW_USERS} root"
        fi
    fi

    echo
    ok "Input collection completed. / 配置输入完成。"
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
    # 仅 AlmaLinux 执行 AlmaLinux 镜像源替换（其他 RHEL 系发行版跳过此步，避免误改仓库）
    if [[ "${OS_ID:-}" != "almalinux" ]]; then
        warn "Mirror switch is AlmaLinux-specific; skipping on ${PRETTY_NAME:-${OS_ID:-unknown}}. / 镜像源切换仅适配 AlmaLinux，当前系统跳过此步骤。"
        return 0
    fi
    log "Switching AlmaLinux repos to mirror / 正在切换 AlmaLinux 软件源: $CA_MIRROR"
    local repo
    local changed=0

    # 收集 AlmaLinux repo 文件（8/9/10 命名可能略有不同）
    shopt -s nullglob
    local repos=(/etc/yum.repos.d/almalinux*.repo /etc/yum.repos.d/almalinux*.repo.rpmnew)
    shopt -u nullglob

    if [[ ${#repos[@]} -eq 0 ]]; then
        warn "No AlmaLinux repo files found under /etc/yum.repos.d/. Skipping mirror switch. / 未找到 AlmaLinux repo 文件，跳过换源。"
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
        ok "Updated repo file / 已更新 repo 文件: $repo"
    done

    if [[ "$changed" -eq 0 ]]; then
        warn "No repo files were changed. / 未修改任何 repo 文件。"
    fi
}

# 刷新缓存并升级系统
dnf_refresh_and_upgrade() {
    log "Cleaning DNF cache and rebuilding metadata... / 正在清理 DNF 缓存并重建元数据..."
    run dnf -y clean all
    run dnf -y makecache

    log "Upgrading system packages... / 正在升级系统软件包..."
    run dnf -y upgrade --refresh
    ok "System update completed. / 系统更新完成。"
}

# 安装 EPEL（很多常用工具如 htop/iftop 依赖 EPEL）
install_epel() {
    log "Installing EPEL repository... / 正在安装 EPEL 仓库..."
    run dnf -y install epel-release
    run dnf -y makecache
    ok "EPEL installed/enabled. / EPEL 已安装并启用。"
}

# =========================
# 系统基础设置
# =========================

# 设置系统时区
set_timezone() {
    log "Setting timezone to ${TIMEZONE}... / 正在设置时区为 ${TIMEZONE}..."
    # 先检查时区是否存在，避免写入无效值
    if timedatectl list-timezones | grep -qx "$TIMEZONE"; then
        run timedatectl set-timezone "$TIMEZONE"
        ok "Timezone set to $(timedatectl show -p Timezone --value). / 时区设置完成。"
    else
        warn "Timezone '$TIMEZONE' not found. Skipping. / 未找到时区 '$TIMEZONE'，跳过。"
    fi
}

# 安装并启用 chrony（NTP 时间同步，AlmaLinux 推荐）
setup_chrony() {
    log "Installing and enabling chrony (NTP)... / 正在安装并启用 chrony 时间同步..."
    run dnf -y install chrony
    run systemctl enable --now chronyd

    # 尝试立即校正时间（失败不致命）
    run chronyc -a makestep || true
    run chronyc tracking || true
    ok "Chrony is enabled and running. / chrony 已启用并运行。"
}

# 安装常用工具包（按可用性安装，避免个别包不存在导致整个流程失败）
install_common_packages() {
    log "Installing common packages... / 正在安装常用软件包..."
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
            warn "Package not available, skipping / 软件包不可用，跳过: $p"
        fi
    done

    if [[ ${#to_install[@]} -gt 0 ]]; then
        run dnf -y install "${to_install[@]}"
    fi
    ok "Common packages installed. / 常用软件包安装完成。"
}

# 配置中文支持（默认执行：安装中文语言包/中文字库，不切换系统默认 locale）
configure_chinese_support() {
    if [[ "$CONFIGURE_CHINESE_SUPPORT" != "yes" ]]; then
        log "CONFIGURE_CHINESE_SUPPORT!=yes, skipping Chinese language/fonts setup. / 未启用中文支持安装，跳过。"
        return 0
    fi

    log "Installing Chinese language packs and fonts (without changing system locale)... / 正在安装中文语言包和字体（不切换系统 locale）..."

    # 安装中文语言包（glibc langpack），用于系统具备中文 locale/字符处理能力
    local lang_pkgs=(
        glibc-langpack-zh
        langpacks-zh_CN
        glibc-common
    )
    local p
    for p in "${lang_pkgs[@]}"; do
        if dnf -q list --available "$p" >/dev/null 2>&1 || dnf -q list --installed "$p" >/dev/null 2>&1; then
            run dnf -y install "$p" || warn "Failed to install $p, continuing. / 安装 $p 失败，继续。"
        else
            warn "Language package not available, skipping / 语言包不可用，跳过: $p"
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

    ok "Chinese language packs/fonts installed (system locale unchanged). / 中文语言包/字体已安装（系统 locale 未更改）。"
}

# 设置主机名（可选）
set_hostname() {
    if [[ -z "$NEW_HOSTNAME" ]]; then
        warn "NEW_HOSTNAME is empty. Skipping hostname change. / 主机名为空，跳过设置。"
        return 0
    fi

    log "Setting hostname to: $NEW_HOSTNAME / 正在设置主机名..."
    run hostnamectl set-hostname "$NEW_HOSTNAME"

    # 确保 /etc/hosts 中有主机名解析（避免部分程序解析主机名告警）
    if grep -qE "[[:space:]]${NEW_HOSTNAME}([[:space:]]|$)" /etc/hosts; then
        :
    else
        echo "127.0.1.1 ${NEW_HOSTNAME}" >> /etc/hosts
    fi
    ok "Hostname set to: $(hostnamectl --static) / 主机名设置完成。"
}

# 配置 SELinux（可选关闭）
configure_selinux() {
    if [[ "$DISABLE_SELINUX" != "yes" ]]; then
        log "DISABLE_SELINUX!=yes, skipping SELinux changes. / 未配置禁用 SELinux，跳过。"
        return 0
    fi

    log "Disabling SELinux (config + current session when possible)... / 正在禁用 SELinux（配置文件 + 当前会话）..."

    # 1) 修改配置文件（重启后生效）
    if [[ -f /etc/selinux/config ]]; then
        backup_file /etc/selinux/config
        sed -i 's/^SELINUX=.*/SELINUX=disabled/g' /etc/selinux/config
        ok "SELinux config set to disabled. / SELinux 配置已设为 disabled。"
    else
        warn "/etc/selinux/config not found. / 未找到 /etc/selinux/config。"
    fi

    # 2) 尝试立即切换为宽容模式（当前会话生效；已禁用时可能失败，忽略）
    if command -v getenforce >/dev/null 2>&1; then
        local state
        state="$(getenforce || true)"
        if [[ "$state" == "Enforcing" || "$state" == "Permissive" ]]; then
            setenforce 0 || warn "Could not setenforce 0 (may already be disabled). / 无法执行 setenforce 0（可能已禁用）。"
        fi
        ok "Current SELinux state: $(getenforce || echo unknown) / 当前 SELinux 状态已输出。"
    fi
}

# 配置防火墙（firewalld）
configure_firewalld() {
    log "Configuring firewalld... / 正在配置 firewalld 防火墙..."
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

    # 重新加载防火墙规则使其生效
    run firewall-cmd --reload
    ok "Firewalld configured. / firewalld 配置完成。"
    firewall-cmd --list-all || true
}

# =========================
# SSH 远程访问配置
# =========================

# 配置并启用 SSHD（支持自定义端口 + 安全加固）
configure_sshd() {
    if [[ "$ENABLE_SSHD" != "yes" ]]; then
        log "ENABLE_SSHD!=yes, skipping SSH server setup. / 未启用 SSH 配置，跳过。"
        return 0
    fi

    log "Configuring OpenSSH server (remote access + hardening)... / 正在配置 OpenSSH 服务（远程访问 + 安全加固）..."
    run dnf -y install openssh-server openssh-clients

    # 校验端口号合法性
    if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
        die "Invalid SSH_PORT: $SSH_PORT / SSH 端口无效。"
    fi

    # 强制安全策略（防止误配置导致暴露）
    if [[ "$CREATE_ADMIN_USER" == "yes" ]]; then
        validate_admin_username "$ADMIN_USERNAME"
        if [[ -z "$SSH_ALLOW_USERS" ]]; then
            SSH_ALLOW_USERS="$ADMIN_USERNAME"
        fi
    fi
    if [[ "$SSH_PERMIT_ROOT_LOGIN" == "yes" && -n "$SSH_ALLOW_USERS" ]]; then
        if ! grep -Eq '(^|[[:space:]])root($|[[:space:]])' <<<"$SSH_ALLOW_USERS"; then
            SSH_ALLOW_USERS="${SSH_ALLOW_USERS} root"
        fi
    fi
    [[ -n "$SSH_ALLOW_USERS" ]] || die "SSH_ALLOW_USERS is empty. Refusing to apply hardened SSH config. / SSH 白名单为空，拒绝应用加固配置。"

    # 确保管理用户公钥已存在（否则禁用密码后会锁死）
    if [[ "$CREATE_ADMIN_USER" == "yes" ]]; then
        local admin_home admin_auth_keys
        admin_home="$(get_user_home "$ADMIN_USERNAME")"
        admin_auth_keys="${admin_home}/.ssh/authorized_keys"
        [[ -s "$admin_auth_keys" ]] || die "Authorized key not found for $ADMIN_USERNAME ($admin_auth_keys). Refusing to apply key-only SSH hardening. / 未找到管理员用户公钥，拒绝应用仅密钥登录加固。"
    fi

    if [[ "$SSH_PERMIT_ROOT_LOGIN" == "yes" ]]; then
        warn "Root SSH login is enabled. Ensure root has a valid authorized key if you plan to login as root (password auth is disabled). / 已允许 root SSH 登录；由于禁用密码认证，请确保 root 已配置可用密钥。"
    fi

    # 确保主配置文件包含 drop-in 目录（AlmaLinux 8/9/10 默认通常已包含）
    local main_cfg="/etc/ssh/sshd_config"
    if [[ -f "$main_cfg" ]] && ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$main_cfg"; then
        backup_file "$main_cfg"
        echo 'Include /etc/ssh/sshd_config.d/*.conf' >> "$main_cfg"
        warn "Added Include directive to $main_cfg / 已向 sshd_config 添加 Include 配置。"
    fi

    # 使用 drop-in 配置文件，避免直接改主配置导致升级冲突
    run mkdir -p /etc/ssh/sshd_config.d
    local dropin="/etc/ssh/sshd_config.d/99-init-script.conf"
    backup_file "$dropin" 2>/dev/null || true

    # 写入 SSH 加固配置（仅密钥登录、密码禁用、AllowUsers 白名单；root 登录按配置项控制）
    cat > "$dropin" <<EOF
# Managed by almalinux_init_script.sh
# 由初始化脚本自动生成（SSH 加固）

Port ${SSH_PORT}
AddressFamily any
ListenAddress 0.0.0.0
# ListenAddress ::

Protocol 2
PermitRootLogin ${SSH_PERMIT_ROOT_LOGIN}
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
PermitEmptyPasswords no
UsePAM yes
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
AllowUsers ${SSH_ALLOW_USERS}
UseDNS no
Subsystem sftp /usr/libexec/openssh/sftp-server
EOF

    ok "Wrote hardened SSH drop-in config / 已写入 SSH 加固配置: $dropin"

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
                    ok "SELinux already allows ssh_port_t on tcp/${SSH_PORT} / SELinux 已放行该 SSH 端口。"
                else
                    run semanage port -a -t ssh_port_t -p tcp "$SSH_PORT" || run semanage port -m -t ssh_port_t -p tcp "$SSH_PORT"
                    ok "SELinux ssh_port_t updated for tcp/${SSH_PORT} / 已更新 SELinux SSH 端口标签。"
                fi
            fi
        fi
    fi

    # 先校验配置语法，再启动/重载服务，避免把 sshd 改坏
    run sshd -t
    run systemctl enable --now sshd
    run systemctl reload sshd || run systemctl restart sshd
    ok "SSHD is enabled and running (port ${SSH_PORT}, key-only, root_login=${SSH_PERMIT_ROOT_LOGIN}, allowusers=${SSH_ALLOW_USERS}). / SSH 服务已启用并运行（仅密钥登录、root_login=${SSH_PERMIT_ROOT_LOGIN}、白名单）。"
}

# SSH 密钥处理（导入已有公钥 / 新生成密钥对）- 目标为管理员用户
setup_ssh_key() {
    if [[ "$SSH_KEY_MODE" != "import" && "$SSH_KEY_MODE" != "generate" ]]; then
        die "SSH_KEY_MODE must be import or generate (skip is not allowed). / SSH_KEY_MODE 只能是 import 或 generate。"
    fi
    if [[ "$CREATE_ADMIN_USER" != "yes" ]]; then
        die "CREATE_ADMIN_USER must be yes for hardened SSH setup. / 加固模式下必须创建管理员用户。"
    fi
    validate_admin_username "$ADMIN_USERNAME"
    id "$ADMIN_USERNAME" >/dev/null 2>&1 || die "Admin user '$ADMIN_USERNAME' does not exist. Create user before SSH key setup. / 管理员用户不存在，请先创建用户。"

    local admin_home ssh_dir auth_keys
    admin_home="$(get_user_home "$ADMIN_USERNAME")"
    [[ -n "$admin_home" && -d "$admin_home" ]] || die "Cannot resolve home directory for $ADMIN_USERNAME / 无法解析管理员用户家目录。"
    ssh_dir="${admin_home}/.ssh"
    auth_keys="${ssh_dir}/authorized_keys"

    # 创建 .ssh 目录并设置正确权限（否则 sshd 可能拒绝密钥登录）
    run install -d -m 700 -o "$ADMIN_USERNAME" -g "$ADMIN_USERNAME" "$ssh_dir"
    run touch "$auth_keys"
    run chown "$ADMIN_USERNAME:$ADMIN_USERNAME" "$auth_keys"
    run chmod 600 "$auth_keys"

    case "$SSH_KEY_MODE" in
        import)
            log "Importing SSH key pair/public key for admin user... / 正在为管理员用户导入 SSH 密钥..."
            # 优先级：SSH_PUBKEY_FILE+SSH_PRIVATE_KEY_FILE（成对移动）> SSH_PUBKEY（字符串，仅公钥）> KEY_ZIP（兼容，仅公钥）
            if [[ -n "$SSH_PUBKEY_FILE" || -n "$SSH_PRIVATE_KEY_FILE" ]]; then
                [[ -n "$SSH_PUBKEY_FILE" && -n "$SSH_PRIVATE_KEY_FILE" ]] || die "Both SSH_PUBKEY_FILE and SSH_PRIVATE_KEY_FILE are required. / 必须同时指定公钥和私钥文件路径。"
                [[ -f "$SSH_PUBKEY_FILE" ]] || die "Public key file not found: $SSH_PUBKEY_FILE / 公钥文件不存在。"
                [[ -f "$SSH_PRIVATE_KEY_FILE" ]] || die "Private key file not found: $SSH_PRIVATE_KEY_FILE / 私钥文件不存在。"

                local pub_src priv_src pub_name priv_name pub_dest priv_dest
                pub_src="$SSH_PUBKEY_FILE"
                priv_src="$SSH_PRIVATE_KEY_FILE"
                pub_name="$(basename "$pub_src")"
                priv_name="$(basename "$priv_src")"
                pub_dest="${ssh_dir}/${pub_name}"
                priv_dest="${ssh_dir}/${priv_name}"

                # 避免同名冲突覆盖
                if [[ "$pub_src" != "$pub_dest" && -e "$pub_dest" ]]; then
                    die "Target public key already exists: $pub_dest / 目标公钥文件已存在，请先处理同名文件。"
                fi
                if [[ "$priv_src" != "$priv_dest" && -e "$priv_dest" ]]; then
                    die "Target private key already exists: $priv_dest / 目标私钥文件已存在，请先处理同名文件。"
                fi

                if [[ "$pub_src" != "$pub_dest" ]]; then
                    run mv -f -- "$pub_src" "$pub_dest"
                    ok "Moved public key to / 已移动公钥到: $pub_dest"
                else
                    ok "Public key already in target location / 公钥已在目标位置: $pub_dest"
                fi
                if [[ "$priv_src" != "$priv_dest" ]]; then
                    run mv -f -- "$priv_src" "$priv_dest"
                    ok "Moved private key to / 已移动私钥到: $priv_dest"
                else
                    ok "Private key already in target location / 私钥已在目标位置: $priv_dest"
                fi

                run chown "$ADMIN_USERNAME:$ADMIN_USERNAME" "$pub_dest" "$priv_dest"
                run chmod 644 "$pub_dest"
                run chmod 600 "$priv_dest"

                local pub_from_file
                pub_from_file="$(tr -d '\r' < "$pub_dest" | sed -n '1p')"
                [[ -n "$pub_from_file" ]] || die "Public key file is empty: $pub_dest / 公钥文件为空。"
                if ! grep -Fqx "$pub_from_file" "$auth_keys"; then
                    echo "$pub_from_file" >> "$auth_keys"
                    ok "Public key appended to authorized_keys / 公钥已追加到: $auth_keys"
                else
                    ok "Public key already present in authorized_keys. / 公钥已存在于 authorized_keys。"
                fi

                GENERATED_SSH_KEY_PRIVATE="$priv_dest"
                GENERATED_SSH_KEY_PUBLIC="$pub_dest"
            elif [[ -n "$SSH_PUBKEY" ]]; then
                if ! grep -Fqx "$SSH_PUBKEY" "$auth_keys"; then
                    echo "$SSH_PUBKEY" >> "$auth_keys"
                    ok "Public key appended / 公钥已追加到: $auth_keys"
                else
                    ok "Public key already present. / 公钥已存在。"
                fi
            elif [[ -f "$KEY_ZIP" ]]; then
                run dnf -y install unzip
                local tmpdir
                tmpdir="$(mktemp -d)"
                unzip -o "$KEY_ZIP" -d "$tmpdir" >/dev/null

                # 查找 zip 包中的公钥文件（*.pub）
                local pub
                pub="$(find "$tmpdir" -type f -name '*.pub' | head -n 1 || true)"
                [[ -n "$pub" ]] || { rm -rf "$tmpdir"; die "No .pub file found in $KEY_ZIP / 压缩包中未找到 .pub 公钥文件。"; }

                local pub_line
                pub_line="$(tr -d '\r' < "$pub" | sed -n '1p')"
                [[ -n "$pub_line" ]] || { rm -rf "$tmpdir"; die "Public key in zip is empty / 压缩包中的公钥为空。"; }
                if ! grep -Fqx "$pub_line" "$auth_keys"; then
                    echo "$pub_line" >> "$auth_keys"
                fi
                rm -rf "$tmpdir"
                ok "Public key imported from / 已从压缩包导入公钥: $KEY_ZIP"
            else
                die "SSH_KEY_MODE=import but no public/private key source found. / 导入模式但未找到公钥/私钥来源（请设置 SSH_PUBKEY_FILE+SSH_PRIVATE_KEY_FILE / SSH_PUBKEY / KEY_ZIP）。"
            fi
            ;;
        generate)
            log "Generating new SSH key pair for admin user... / 正在为管理员用户生成新的 SSH 密钥对..."
            command -v ssh-keygen >/dev/null 2>&1 || run dnf -y install openssh-clients

            # 根据密钥类型给默认文件名兜底（默认放在管理员用户家目录 .ssh 下）
            if [[ -z "$SSH_KEY_FILE" ]]; then
                if [[ "$SSH_KEY_TYPE" == "rsa" ]]; then
                    SSH_KEY_FILE="${admin_home}/.ssh/id_rsa"
                else
                    SSH_KEY_FILE="${admin_home}/.ssh/id_ed25519"
                fi
            fi

            # 强制生成位置在管理员用户 ~/.ssh 下，确保属主/权限管理一致
            case "$SSH_KEY_FILE" in
                "${admin_home}/.ssh/"*) ;;
                *)
                    warn "SSH_KEY_FILE is outside ${admin_home}/.ssh; overriding to admin user's ~/.ssh for correct ownership/permissions. / 检测到私钥路径不在管理员用户 ~/.ssh 下，将改为管理员 ~/.ssh。"
                    SSH_KEY_FILE="${admin_home}/.ssh/$(basename "$SSH_KEY_FILE")"
                    ;;
            esac

            local key_dir
            key_dir="$(dirname "$SSH_KEY_FILE")"
            run install -d -m 700 -o "$ADMIN_USERNAME" -g "$ADMIN_USERNAME" "$key_dir"

            # 避免误覆盖已有密钥
            if [[ -f "$SSH_KEY_FILE" || -f "${SSH_KEY_FILE}.pub" ]]; then
                die "Key file already exists: $SSH_KEY_FILE (or .pub). Please choose another path. / 密钥文件已存在，请更换路径。"
            fi

            # 生成默认注释（优先使用管理员用户名 + 主机名）
            local key_comment="$SSH_KEY_COMMENT"
            if [[ -z "$key_comment" ]]; then
                key_comment="${ADMIN_USERNAME}@$(hostname -s 2>/dev/null || echo almalinux)"
            fi

            case "$SSH_KEY_TYPE" in
                ed25519)
                    run ssh-keygen -t ed25519 -C "$key_comment" -f "$SSH_KEY_FILE" -N ""
                    ;;
                rsa)
                    run ssh-keygen -t rsa -b 4096 -C "$key_comment" -f "$SSH_KEY_FILE" -N ""
                    ;;
                *)
                    die "Unsupported SSH_KEY_TYPE: $SSH_KEY_TYPE (use ed25519|rsa) / 不支持的密钥类型。"
                    ;;
            esac

            run chown "$ADMIN_USERNAME:$ADMIN_USERNAME" "$SSH_KEY_FILE" "${SSH_KEY_FILE}.pub"
            run chmod 600 "$SSH_KEY_FILE"
            run chmod 644 "${SSH_KEY_FILE}.pub"

            local pub_generated
            pub_generated="$(tr -d '\r' < "${SSH_KEY_FILE}.pub" | sed -n '1p')"
            [[ -n "$pub_generated" ]] || die "Generated public key is empty. / 生成的公钥为空。"
            if ! grep -Fqx "$pub_generated" "$auth_keys"; then
                echo "$pub_generated" >> "$auth_keys"
            fi

            GENERATED_SSH_KEY_PRIVATE="$SSH_KEY_FILE"
            GENERATED_SSH_KEY_PUBLIC="${SSH_KEY_FILE}.pub"
            ok "SSH key pair generated. / SSH 密钥对已生成。"
            ;;
    esac

    run chown -R "$ADMIN_USERNAME:$ADMIN_USERNAME" "$ssh_dir"
    run chmod 700 "$ssh_dir"
    run chmod 600 "$auth_keys"

    # 必须有结果：authorized_keys 非空
    [[ -s "$auth_keys" ]] || die "authorized_keys is empty after SSH key setup. / SSH 密钥配置后 authorized_keys 仍为空。"

    ok "SSH key setup completed for $ADMIN_USERNAME (mode=${SSH_KEY_MODE}). / 管理员用户 SSH 密钥配置完成。"
    warn "Password SSH login will be disabled (key-only). Test key login before disconnecting. / 将禁用密码登录（仅密钥登录），请先测试密钥登录。"
}

# =========================
# 可选：静态 IP 配置（nmcli）
# =========================

# 通过 nmcli 设置静态 IP（推荐用于 AlmaLinux 8/9/10）
# 参数: <连接名> <IP/CIDR> <网关> <DNS>
configure_static_ip_nmcli() {
    local con="$1" ipcidr="$2" gw="$3" dns="$4"
    log "Configuring static IP via nmcli on connection '$con'... / 正在通过 nmcli 配置静态 IP..."
    run nmcli con mod "$con" ipv4.addresses "$ipcidr"
    run nmcli con mod "$con" ipv4.gateway "$gw"
    run nmcli con mod "$con" ipv4.dns "$dns"
    run nmcli con mod "$con" ipv4.method manual
    run nmcli con mod "$con" connection.autoconnect yes
    run nmcli con up "$con"
    ok "Static IP configured for $con. / 静态 IP 配置完成。"
}

# 根据人工输入配置静态 IP（默认不执行）
maybe_configure_static_ip() {
    [[ "${SET_STATIC_IP:-no}" == "yes" ]] || return 0

    # 基本校验（避免空值导致 nmcli 报错或错误配置）
    [[ -n "$NET_INTERFACE" && -n "$NET_IP" && -n "$NET_MASK" && -n "$NET_GATEWAY" ]] || \
        die "Incomplete static IP input (need interface/IP/mask/gateway). / 静态 IP 输入不完整（需要网卡/IP/掩码/网关）。"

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
            die "Netmask format detected but python3 not available to convert. Use CIDR prefix (e.g. 24). / 检测到点分掩码但无 python3 转换，请使用 CIDR 前缀（如 24）。"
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
    [[ -f "$dnf_conf" ]] || { warn "$dnf_conf not found, skipping kernel retention config. / 未找到 dnf.conf，跳过内核保留配置。"; return 0; }

    backup_file "$dnf_conf"

    # 设置 installonly_limit，保留多个旧内核（便于回滚）
    if grep -q '^installonly_limit=' "$dnf_conf"; then
        sed -i "s/^installonly_limit=.*/installonly_limit=${KERNEL_KEEP_LIMIT}/" "$dnf_conf"
    else
        echo "installonly_limit=${KERNEL_KEEP_LIMIT}" >> "$dnf_conf"
    fi

    ok "Kernel retention configured (installonly_limit=${KERNEL_KEEP_LIMIT}). / 内核保留策略已配置。"
}

# 内核升级模块（支持 stable/latest）
upgrade_kernel() {
    if [[ "$ENABLE_KERNEL_UPGRADE" != "yes" ]]; then
        log "ENABLE_KERNEL_UPGRADE!=yes, skipping kernel upgrade. / 未启用内核升级，跳过。"
        return 0
    fi

    log "Kernel upgrade module (channel=${KERNEL_CHANNEL})... / 内核升级模块（通道=${KERNEL_CHANNEL}）..."
    configure_kernel_retention

    local before after
    before="$(uname -r)"

    case "$KERNEL_CHANNEL" in
        stable)
            # 使用 AlmaLinux 官方仓库内核（稳定）
            log "Upgrading kernel from official AlmaLinux repositories (stable channel)... / 正在从 AlmaLinux 官方仓库升级稳定版内核..."
            run dnf -y upgrade kernel kernel-core kernel-modules kernel-tools kernel-tools-libs --refresh || \
                run dnf -y upgrade kernel --refresh
            ;;
        latest)
            # 使用 ELRepo kernel-ml（主线最新）
            log "Upgrading kernel from ELRepo kernel-ml (latest/mainline channel)... / 正在从 ELRepo 安装最新版 mainline 内核..."
            run rpm --import https://www.elrepo.org/RPM-GPG-KEY-elrepo.org

            # 安装 ELRepo 源（按系统主版本）
            if ! rpm -q elrepo-release >/dev/null 2>&1; then
                run dnf -y install "https://www.elrepo.org/elrepo-release-${OS_MAJOR}.el${OS_MAJOR}.elrepo.noarch.rpm"
            else
                ok "elrepo-release already installed. / elrepo-release 已安装。"
            fi

            # 安装最新主线内核（保留旧内核，不卸载）
            run dnf -y --enablerepo=elrepo-kernel install kernel-ml kernel-ml-core kernel-ml-modules kernel-ml-tools kernel-ml-tools-libs || \
                run dnf -y --enablerepo=elrepo-kernel install kernel-ml

            # 尝试将新内核设为默认启动项（系统下次重启生效）
            if command -v grubby >/dev/null 2>&1; then
                local new_kernel
                new_kernel="$(ls -1 /boot/vmlinuz-*elrepo* 2>/dev/null | sort -V | tail -n 1 || true)"
                if [[ -n "$new_kernel" ]]; then
                    run grubby --set-default="$new_kernel" || warn "Failed to set default kernel via grubby. / 通过 grubby 设置默认内核失败。"
                    ok "Default boot kernel set to / 默认启动内核已设置为: $new_kernel"
                else
                    warn "No ELRepo kernel image found under /boot; skipping grub default update. / 未找到 ELRepo 内核镜像，跳过默认启动项设置。"
                fi
            else
                warn "grubby not found; skipping default boot kernel update. / 未找到 grubby，跳过默认启动项设置。"
            fi
            ;;
        *)
            die "Invalid KERNEL_CHANNEL: $KERNEL_CHANNEL (use stable|latest) / 无效的内核通道。"
            ;;
    esac

    after="$(rpm -q kernel kernel-ml 2>/dev/null | tail -n 5 || true)"
    ok "Kernel upgrade step finished. Current running kernel / 内核升级步骤完成。当前运行内核: ${before}"
    log "Installed kernel packages (recent) / 最近安装的内核包:"
    echo "${after:-<none>}" | sed 's/^/  - /'
    warn "Kernel changes take effect after reboot. Old kernels are kept (installonly_limit=${KERNEL_KEEP_LIMIT}). / 内核变更需重启后生效，旧内核已保留。"
}

# =========================
# 安全与运维组件
# =========================

# 安装并配置 fail2ban（保护 SSH）
configure_fail2ban() {
    if [[ "$INSTALL_FAIL2BAN" != "yes" ]]; then
        log "INSTALL_FAIL2BAN!=yes, skipping fail2ban. / 未启用 fail2ban，跳过。"
        return 0
    fi

    log "Installing and configuring fail2ban... / 正在安装并配置 fail2ban..."
    run dnf -y install fail2ban
    # firewalld 集成包（不同发行版命名可能不同，缺失时不阻断）
    dnf -y install fail2ban-firewalld >/dev/null 2>&1 || warn "fail2ban-firewalld not installed separately (may already be included). / fail2ban-firewalld 未单独安装（可能已包含）。"

    # 使用 jail.local/jail.d/*.local 覆盖默认配置，避免直接修改 jail.conf / jail 包自带文件
    local jail_local="/etc/fail2ban/jail.local"
    local jail_d_dir="/etc/fail2ban/jail.d"
    local sshd_jail="${jail_d_dir}/sshd.local"
    local recidive_jail="${jail_d_dir}/recidive.local"
    run mkdir -p "$jail_d_dir"
    backup_file "$jail_local" 2>/dev/null || true
    backup_file "$sshd_jail" 2>/dev/null || true
    backup_file "$recidive_jail" 2>/dev/null || true

    cat > "$jail_local" <<EOF
# Managed by almalinux_init_script.sh
# 由初始化脚本自动生成（仅保留全局 DEFAULT，具体 jail 拆分到 jail.d/*.local）

[DEFAULT]
# 默认封禁时长（秒）
bantime = 1h
# 逐步增加重复攻击者的封禁时间
bantime.increment = true
bantime.factor = 1
bantime.maxtime = 1w
# 检测窗口（秒）
findtime = 10m
# 最大失败次数
maxretry = 3
backend = systemd
# 与 firewalld 集成
banaction = firewallcmd-rich-rules[actiontype=<multiport>]
banaction_allports = firewallcmd-rich-rules[actiontype=<allports>]
EOF

    cat > "$sshd_jail" <<EOF
# Managed by almalinux_init_script.sh
# SSH 防暴力破解 jail（独立配置文件）

[sshd]
enabled = true
port = ${SSH_PORT}
logpath = %(sshd_log)s
EOF

    cat > "$recidive_jail" <<'EOF'
# Managed by almalinux_init_script.sh
# 重复攻击 IP 长期封禁：24 小时内被封禁 3 次，则封禁 7 天（全端口）

[recidive]
enabled = true
logpath = /var/log/fail2ban.log
banaction = %(banaction_allports)s
bantime = 7d
findtime = 1d
maxretry = 3
EOF

    ok "Wrote fail2ban config / 已写入 fail2ban 配置: $jail_local, $sshd_jail, $recidive_jail"

    run systemctl enable --now fail2ban
    run fail2ban-client reload || run systemctl restart fail2ban
    ok "fail2ban is enabled and running (sshd jail on port ${SSH_PORT}). / fail2ban 已启用并运行。"
}

# 安装并配置 dnf-automatic（自动更新）
configure_dnf_automatic() {
    if [[ "$INSTALL_DNF_AUTOMATIC" != "yes" ]]; then
        log "INSTALL_DNF_AUTOMATIC!=yes, skipping dnf-automatic. / 未启用 dnf-automatic，跳过。"
        return 0
    fi

    log "Installing and configuring dnf-automatic... / 正在安装并配置 dnf-automatic..."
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
        warn "$conf not found; skipping config edits. / 未找到配置文件，跳过修改。"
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
        ok "Enabled timer / 已启用定时器: $timer"
    else
        warn "dnf-automatic timer unit not found. Please check manually. / 未找到 dnf-automatic 定时器，请手动检查。"
    fi

    ok "dnf-automatic configured (upgrade_type=${DNF_AUTOMATIC_UPGRADE_TYPE}, apply_updates=${DNF_AUTOMATIC_APPLY_UPDATES}). / dnf-automatic 配置完成。"
}

# 配置 journald 日志大小限制
configure_journald() {
    if [[ "$CONFIGURE_JOURNALD" != "yes" ]]; then
        log "CONFIGURE_JOURNALD!=yes, skipping journald config. / 未启用 journald 配置，跳过。"
        return 0
    fi

    log "Configuring journald limits... / 正在配置 journald 日志限制..."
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

    ok "Wrote journald drop-in / 已写入 journald 配置: $dropin"

    # 重启 journald 使配置生效
    run systemctl restart systemd-journald
    ok "journald configured (SystemMaxUse=${JOURNALD_SYSTEM_MAX_USE}, RuntimeMaxUse=${JOURNALD_RUNTIME_MAX_USE}). / journald 配置完成。"
}

# =========================
# 清理与重启
# =========================

# 清理临时/敏感文件（仅删除脚本明确使用的文件，不做全盘扫描）
cleanup() {
    log "Cleaning up temporary files... / 正在清理临时文件..."

    # 如果导入模式使用了 key.zip，默认删除（可通过 KEEP_KEY_ZIP=yes 保留）
    if [[ "${SSH_KEY_MODE}" == "import" && -f "$KEY_ZIP" && "${KEEP_KEY_ZIP:-no}" != "yes" ]]; then
        rm -f -- "$KEY_ZIP"
        ok "Removed / 已删除: $KEY_ZIP"
    fi

    # 清理 DNF 缓存与无用依赖
    run dnf -y autoremove || true
    run dnf -y clean all || true
    ok "Cleanup done. / 清理完成。"
}

# 根据配置决定是否重启
maybe_reboot() {
    case "$REBOOT_AFTER" in
        yes)
            warn "Rebooting system now... / 系统即将重启..."
            reboot
            ;;
        no)
            ok "Reboot skipped. / 已跳过重启。"
            ;;
        ask)
            if confirm "Reboot now? (recommended after kernel/SELinux changes) / 是否现在重启？（内核/SELinux 变更后建议重启）"; then
                warn "Rebooting... / 正在重启..."
                reboot
            else
                ok "Reboot skipped."
            fi
            ;;
        *)
            warn "Unknown REBOOT_AFTER='$REBOOT_AFTER' (use ask|yes|no). Skipping reboot. / REBOOT_AFTER 值无效，跳过重启。"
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
    log "Configuration / 配置信息:"
    log "  LOG_FILE=$LOG_FILE"
    log "  TIMEZONE=$TIMEZONE"
    log "  CONFIGURE_CHINESE_SUPPORT=${CONFIGURE_CHINESE_SUPPORT} (install Chinese langpacks/fonts only, no locale switch)"
    log "  CA_MIRROR=$CA_MIRROR"
    log "  NEW_HOSTNAME=${NEW_HOSTNAME:-<skip>}"
    log "  DISABLE_SELINUX=$DISABLE_SELINUX"
    log "  CREATE_ADMIN_USER=$CREATE_ADMIN_USER (username=${ADMIN_USERNAME:-<required>}, sudo=wheel)"
    log "  ENABLE_SSHD=$ENABLE_SSHD (port=${SSH_PORT}, root_login=${SSH_PERMIT_ROOT_LOGIN}, password_auth=${SSH_PASSWORD_AUTH}, allow_users=${SSH_ALLOW_USERS:-<auto>})"
    log "  SET_STATIC_IP=$SET_STATIC_IP"
    log "  SSH_KEY_MODE=$SSH_KEY_MODE (import=pre-uploaded path / generate=create new keypair)"
    log "  INSTALL_FAIL2BAN=$INSTALL_FAIL2BAN"
    log "  INSTALL_DNF_AUTOMATIC=$INSTALL_DNF_AUTOMATIC (type=${DNF_AUTOMATIC_UPGRADE_TYPE}, apply=${DNF_AUTOMATIC_APPLY_UPDATES})"
    log "  CONFIGURE_JOURNALD=$CONFIGURE_JOURNALD"
    log "  ENABLE_KERNEL_UPGRADE=$ENABLE_KERNEL_UPGRADE (channel=${KERNEL_CHANNEL}, keep_limit=${KERNEL_KEEP_LIMIT})"

    # 4) 执行前确认
    if ! confirm "Proceed with initialization on this AlmaLinux server? / 确认开始执行初始化？"; then
        die "Cancelled by user. / 用户已取消。"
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

    # 7) 远程访问与网络相关配置（先创建用户并部署密钥，再应用 SSH 加固，避免锁死）
    create_admin_user
    configure_admin_sudo
    setup_ssh_key
    configure_sshd
    configure_firewalld
    set_hostname
    maybe_configure_static_ip

    # 8) 安全与自动更新
    configure_fail2ban
    configure_dnf_automatic

    # 9) 清理与结束提示
    cleanup

    echo
    ok "All done. / 全部完成。"
    echo -e "${YELLOW}Notes / 说明:${NC}"
    echo -e "  - Log file / 日志文件: ${LOG_FILE}"
    echo -e "  - Mirror switched to / 软件源已切换为: ${CA_MIRROR}"
    echo -e "  - Timezone / 时区: ${TIMEZONE}"
    if [[ "$CONFIGURE_CHINESE_SUPPORT" == "yes" ]]; then
        echo -e "  - Chinese support / 中文支持: language packs/fonts installed (system locale unchanged) / 已安装语言包和字体（未切换系统 locale）"
    fi
    echo -e "  - SELinux: $( [[ "$DISABLE_SELINUX" == "yes" ]] && echo 'disabled (reboot required) / 已禁用（需重启生效）' || echo 'unchanged / 未更改' )"
    if [[ "$CREATE_ADMIN_USER" == "yes" ]]; then
        echo -e "  - Admin user / 管理员用户: ${ADMIN_USERNAME}"
        if [[ "$ADMIN_PASSWORD_GENERATED" == "yes" ]]; then
            echo -e "  - Admin password (auto) / 管理员密码（自动生成，请妥善保存）: ${ADMIN_PASSWORD}"
        else
            echo -e "  - Admin password / 管理员密码: (manually set / 已手动设置，脚本不再重复显示)"
        fi
        echo -e "  - Sudo: allowed via wheel group (use: sudo <cmd>) / 可通过 wheel 组使用 sudo 提权"
    fi
    if [[ "$ENABLE_SSHD" == "yes" ]]; then
        echo -e "  - SSH: enabled on port ${SSH_PORT} (key-only, password auth disabled, root_login=${SSH_PERMIT_ROOT_LOGIN}, allowusers=${SSH_ALLOW_USERS}). / SSH 已启用（仅密钥登录，密码禁用，root_login=${SSH_PERMIT_ROOT_LOGIN}，白名单限制）。"
        echo -e "  - Test SSH login now / 请立即测试 SSH 登录: ssh -p ${SSH_PORT} -i <your-private-key> ${ADMIN_USERNAME}@<server-ip>"
        echo -e "  - IMPORTANT: keep current session open until key login is verified. / 重要：在密钥登录验证成功前不要断开当前会话。"
    fi
    if [[ "$INSTALL_FAIL2BAN" == "yes" ]]; then
        echo -e "  - fail2ban: enabled (sshd jail, port ${SSH_PORT}; recidive 1d/3->7d allports) / fail2ban 已启用（SSH 防护 + recidive 长期封禁）。"
    fi
    if [[ "$INSTALL_DNF_AUTOMATIC" == "yes" ]]; then
        echo -e "  - dnf-automatic: enabled (upgrade_type=${DNF_AUTOMATIC_UPGRADE_TYPE}, apply_updates=${DNF_AUTOMATIC_APPLY_UPDATES}) / 自动更新已启用。"
    fi
    if [[ "$CONFIGURE_JOURNALD" == "yes" ]]; then
        echo -e "  - journald: limited (SystemMaxUse=${JOURNALD_SYSTEM_MAX_USE}, RuntimeMaxUse=${JOURNALD_RUNTIME_MAX_USE}) / journald 日志限制已配置。"
    fi
    if [[ "$ENABLE_KERNEL_UPGRADE" == "yes" ]]; then
        echo -e "  - kernel: upgrade module executed (channel=${KERNEL_CHANNEL}, keep_limit=${KERNEL_KEEP_LIMIT}, reboot required) / 内核升级模块已执行（需重启生效）。"
    fi
    if [[ "$SSH_KEY_MODE" == "import" ]]; then
        local _admin_home _auth_keys
        _admin_home="$(getent passwd "$ADMIN_USERNAME" 2>/dev/null | cut -d: -f6 || true)"
        _auth_keys="${_admin_home:-/home/${ADMIN_USERNAME}}/.ssh/authorized_keys"
        echo -e "  - SSH key: imported for ${ADMIN_USERNAME} / 已为管理员用户导入 SSH 密钥"
        if [[ -n "$GENERATED_SSH_KEY_PUBLIC" ]]; then
            echo -e "  - Public key / 公钥: ${GENERATED_SSH_KEY_PUBLIC}"
        fi
        if [[ -n "$GENERATED_SSH_KEY_PRIVATE" ]]; then
            echo -e "  - Private key / 私钥: ${GENERATED_SSH_KEY_PRIVATE}"
        fi
        echo -e "  - Authorized keys: ${_auth_keys}"
        echo -e "  - Ownership/permissions / 属主与权限: ${_admin_home:-/home/${ADMIN_USERNAME}}/.ssh -> ${ADMIN_USERNAME}:${ADMIN_USERNAME} (700), private 600, public 644, authorized_keys 600"
    elif [[ "$SSH_KEY_MODE" == "generate" ]]; then
        local _admin_home _auth_keys
        _admin_home="$(getent passwd "$ADMIN_USERNAME" 2>/dev/null | cut -d: -f6 || true)"
        _auth_keys="${_admin_home:-/home/${ADMIN_USERNAME}}/.ssh/authorized_keys"
        echo -e "  - SSH key: generated / SSH 密钥已生成"
        echo -e "  - Private key / 私钥: ${GENERATED_SSH_KEY_PRIVATE}"
        echo -e "  - Public key / 公钥: ${GENERATED_SSH_KEY_PUBLIC}"
        echo -e "  - Authorized keys: ${_auth_keys}"
        echo -e "  - IMPORTANT: copy the private key to your local machine and keep it safe. / 重要：请将私钥复制到本地妥善保存。"
    fi

    # 10) 按需重启
    maybe_reboot
}

# 脚本入口（支持传参扩展，当前主要通过环境变量配置）
main "$@"
