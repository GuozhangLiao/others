#!/bin/bash
# ==============================================================================
# RHEL 系（AlmaLinux 优先）阿里云/中文支持配置脚本
# ------------------------------------------------------------------------------
# 功能:
#   1) 将 AlmaLinux 官方软件源切换为阿里云镜像
#   2) 安装中文语言包与常用中文字体/字库
#   3) 设置系统 locale 为 zh_CN.UTF-8，使命令行支持中文显示
#
# 适用系统: Rocky Linux / AlmaLinux / CentOS Stream / RHEL 8 / 9 / 10 (x86_64)
# 说明: “切换 AlmaLinux 阿里云镜像源”步骤仅在 AlmaLinux 上执行，其他发行版自动跳过
# 建议以 root 身份运行
# ==============================================================================

set -euo pipefail

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# =========================
# 日志（输出到脚本所在目录）
# =========================
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${LOG_FILE:-${SCRIPT_DIR}/almalinux_aliyun_chinese_$(date +%Y%m%d_%H%M%S).log}"
mkdir -p "$SCRIPT_DIR"
touch "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1
echo "[INFO] Log file: $LOG_FILE"

# =========================
# 配置
# =========================
# 阿里云 AlmaLinux 镜像地址（可通过环境变量覆盖）
ALIYUN_MIRROR="${ALIYUN_MIRROR:-https://mirrors.aliyun.com/almalinux}"

# 是否执行 dnf makecache/upgrade（默认仅刷新缓存）
DO_UPGRADE="${DO_UPGRADE:-no}"   # yes/no

# 是否将系统 locale 设置为中文（命令行中文支持）
SET_ZH_LOCALE="${SET_ZH_LOCALE:-yes}"  # yes/no
ZH_LOCALE="${ZH_LOCALE:-zh_CN.UTF-8}"

# =========================
# 颜色与日志
# =========================
GREEN='\033[32;01m'
RED='\033[31;01m'
BLUE='\033[34;01m'
YELLOW='\033[33;01m'
NC='\033[0m'

log()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[OK]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()  { err "$*"; exit 1; }
run()  { log "Running: $*"; "$@"; }

# =========================
# 基础检查
# =========================
require_root() {
    [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "请使用 root 用户运行此脚本。"
}

check_os() {
    [[ -f /etc/os-release ]] || die "未找到 /etc/os-release，仅支持 RHEL 系系统。"
    # shellcheck disable=SC1091
    . /etc/os-release
    local id="${ID:-}"
    local id_like="${ID_LIKE:-}"
    local ver="${VERSION_ID:-}"
    local major="${ver%%.*}"

    if ! echo " ${id} ${id_like} " | grep -qiE 'rhel|fedora|centos|rocky|almalinux'; then
        die "不支持的系统: ${PRETTY_NAME:-$id}。本脚本支持 Rocky/Alma/CentOS Stream/RHEL 8/9/10。"
    fi

    if [[ "$major" != "8" && "$major" != "9" && "$major" != "10" ]]; then
        warn "检测到 ${PRETTY_NAME:-$id $ver}，脚本按 8/9/10 测试，将继续尝试。"
    fi

    OS_ID="$id"
    OS_MAJOR="$major"
    OS_VERSION="$ver"
    ok "检测到系统: ${PRETTY_NAME:-$id $ver} (major=${OS_MAJOR})"
}

backup_file() {
    local f="$1"
    if [[ -f "$f" ]]; then
        cp -a "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)"
        ok "已备份: $f"
    fi
}

# =========================
# 切换为阿里云镜像源
# =========================
switch_to_aliyun_mirror() {
    # 仅 AlmaLinux 执行 AlmaLinux 镜像源替换（其他 RHEL 系发行版跳过此步，避免误改仓库）
    if [[ "${OS_ID:-}" != "almalinux" ]]; then
        warn "镜像源切换仅适配 AlmaLinux，当前系统 ${PRETTY_NAME:-${OS_ID:-unknown}} 跳过此步骤。"
        return 0
    fi
    log "开始切换 AlmaLinux 软件源为阿里云镜像: ${ALIYUN_MIRROR}"

    shopt -s nullglob
    local repos=(/etc/yum.repos.d/almalinux*.repo)
    shopt -u nullglob

    if [[ ${#repos[@]} -eq 0 ]]; then
        die "未找到 /etc/yum.repos.d/almalinux*.repo，无法切换源。"
    fi

    local repo changed=0
    for repo in "${repos[@]}"; do
        [[ -f "$repo" ]] || continue
        [[ "$repo" == *.rpmnew ]] && continue

        backup_file "$repo"

        # 注释 mirrorlist，替换/启用 baseurl 为阿里云镜像
        sed -i \
            -e 's|^mirrorlist=|#mirrorlist=|g' \
            -e "s|^# *baseurl=https://repo.almalinux.org/almalinux|baseurl=${ALIYUN_MIRROR}|g" \
            -e "s|^baseurl=https://repo.almalinux.org/almalinux|baseurl=${ALIYUN_MIRROR}|g" \
            -e "s|^baseurl=https://repo.almalinux.org/vault/almalinux|baseurl=${ALIYUN_MIRROR}|g" \
            -e "s|^# *baseurl=https://repo.almalinux.org/vault/almalinux|baseurl=${ALIYUN_MIRROR}|g" \
            "$repo"

        # 兜底：替换其他已存在的 almalinux 镜像地址
        if grep -q '^#mirrorlist=' "$repo" && ! grep -q "^baseurl=${ALIYUN_MIRROR}" "$repo"; then
            sed -i "s|^# *baseurl=https\?://[^/]*/almalinux|baseurl=${ALIYUN_MIRROR}|g" "$repo"
            sed -i "s|^baseurl=https\?://[^/]*/almalinux|baseurl=${ALIYUN_MIRROR}|g" "$repo"
        fi

        changed=1
        ok "已更新 repo 文件: $repo"
    done

    [[ "$changed" -eq 1 ]] || warn "未修改任何 repo 文件。"

    log "刷新 DNF 缓存..."
    run dnf -y clean all
    run dnf -y makecache

    if [[ "$DO_UPGRADE" == "yes" ]]; then
        log "执行系统更新..."
        run dnf -y upgrade --refresh
    else
        log "DO_UPGRADE!=yes，跳过系统升级（仅完成换源与缓存刷新）。"
    fi

    ok "阿里云软件源切换完成。"
}

# =========================
# 安装中文支持并设置中文 locale
# =========================
install_chinese_support() {
    log "安装中文语言包与中文字库..."

    # 语言包（不同版本包名可能不同，按可用性安装）
    local lang_pkgs=(
        glibc-langpack-zh
        langpacks-zh_CN
        langpacks-core-zh_CN
        glibc-common
    )
    local p
    for p in "${lang_pkgs[@]}"; do
        if dnf -q list --available "$p" >/dev/null 2>&1 || dnf -q list --installed "$p" >/dev/null 2>&1; then
            run dnf -y install "$p" || warn "安装失败（已跳过）: $p"
        else
            warn "软件包不可用，跳过: $p"
        fi
    done

    # 中文字体/字库（命令行/终端/后续图形程序都可受益）
    local font_pkgs=(
        google-noto-sans-cjk-ttf-fonts
        google-noto-serif-cjk-ttf-fonts
        google-noto-cjk-fonts-common
        wqy-microhei-fonts
        wqy-zenhei-fonts
        dejavu-sans-fonts
    )
    for p in "${font_pkgs[@]}"; do
        if dnf -q list --available "$p" >/dev/null 2>&1 || dnf -q list --installed "$p" >/dev/null 2>&1; then
            run dnf -y install "$p" || warn "安装失败（已跳过）: $p"
        fi
    done

    ok "中文语言包/字体安装步骤完成。"
}

set_chinese_locale() {
    if [[ "$SET_ZH_LOCALE" != "yes" ]]; then
        log "SET_ZH_LOCALE!=yes，跳过系统 locale 切换。"
        return 0
    fi

    log "设置系统 locale 为 ${ZH_LOCALE}（使命令行支持中文显示）..."

    if command -v localectl >/dev/null 2>&1; then
        # 确保 locale 已生成/可用（安装 langpack 后通常可用）
        if locale -a 2>/dev/null | grep -qiE '^zh_CN\.utf8$|^zh_CN\.UTF-8$'; then
            run localectl set-locale "LANG=${ZH_LOCALE}" || warn "localectl 设置 locale 失败，将尝试写入 /etc/locale.conf。"
        else
            warn "未在 locale -a 中看到 ${ZH_LOCALE}，仍尝试设置（可能重登后生效）。"
            run localectl set-locale "LANG=${ZH_LOCALE}" || true
        fi
    fi

    # 兜底写入 /etc/locale.conf，确保重启/重新登录后生效
    echo "LANG=${ZH_LOCALE}" > /etc/locale.conf
    ok "已写入 /etc/locale.conf: LANG=${ZH_LOCALE}"

    # 当前会话导出（立即生效，便于后续命令显示中文）
    export LANG="${ZH_LOCALE}"
    export LC_ALL="${ZH_LOCALE}" 2>/dev/null || true

    ok "系统 locale 已设置为 ${ZH_LOCALE}（当前会话已生效，重新登录后全局生效）。"
}

# =========================
# 主流程
# =========================
main() {
    echo
    echo "============================================================"
    echo " AlmaLinux 阿里云源 + 中文支持配置脚本 (8/9/10)"
    echo "============================================================"
    echo

    require_root
    check_os

    log "配置："
    log "  ALIYUN_MIRROR=${ALIYUN_MIRROR}"
    log "  DO_UPGRADE=${DO_UPGRADE}"
    log "  SET_ZH_LOCALE=${SET_ZH_LOCALE}"
    log "  ZH_LOCALE=${ZH_LOCALE}"
    log "  LOG_FILE=${LOG_FILE}"

    switch_to_aliyun_mirror
    install_chinese_support
    set_chinese_locale

    echo
    ok "全部完成。"
    echo -e "${YELLOW}说明：${NC}"
    echo -e "  - 软件源已切换为：${ALIYUN_MIRROR}"
    echo -e "  - 已安装中文语言包/中文字库（按系统可用包安装）"
    if [[ "$SET_ZH_LOCALE" == "yes" ]]; then
        echo -e "  - 系统 locale 已设置为：${ZH_LOCALE}（命令行支持中文）"
        echo -e "  - 如当前终端仍显示异常，请重新登录 SSH 会话"
    fi
    echo -e "  - 日志文件：${LOG_FILE}"
}

main "$@"
