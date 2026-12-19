#!/bin/bash
# ==============================================================================
# AlmaLinux Cockpit 一键安装配置脚本
# ------------------------------------------------------------------------------
# 功能:
#   1) 安装 Cockpit 及常用插件
#   2) 启用并启动 cockpit.socket
#   3) 配置 firewalld 放行 Cockpit 服务（如已启用 firewalld）
#   4) 安装完成后可直接通过浏览器访问
#
# 适用系统: AlmaLinux 8 / 9 / 10 (x86_64)
# 建议以 root 身份运行
# ==============================================================================

set -euo pipefail

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# =========================
# 日志（输出到脚本所在目录）
# =========================
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${LOG_FILE:-${SCRIPT_DIR}/install_cockpit_$(date +%Y%m%d_%H%M%S).log}"
mkdir -p "$SCRIPT_DIR"
touch "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1
echo "[INFO] Log file / 日志文件: $LOG_FILE"

# =========================
# 配置
# =========================
# 是否安装常用插件（storaged/packagekit）
INSTALL_COCKPIT_PLUGINS="${INSTALL_COCKPIT_PLUGINS:-yes}"  # yes/no
# Cockpit 端口（默认 9090；一般无需修改）
COCKPIT_PORT="${COCKPIT_PORT:-9090}"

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
run()  { log "Running / 执行: $*"; "$@"; }

# =========================
# 基础检查
# =========================
require_root() {
    [[ "${EUID:-$(id -u)}" -eq 0 ]] || die "Please run as root. / 请使用 root 用户运行此脚本。"
}

check_os() {
    [[ -f /etc/os-release ]] || die "/etc/os-release not found. This script supports AlmaLinux only. / 未找到 /etc/os-release，仅支持 AlmaLinux。"
    # shellcheck disable=SC1091
    . /etc/os-release
    local id="${ID:-}"
    local ver="${VERSION_ID:-}"
    local major="${ver%%.*}"

    [[ "$id" == "almalinux" ]] || die "Unsupported OS: ${PRETTY_NAME:-$id}. This script is for AlmaLinux 8/9/10. / 不支持的系统，仅支持 AlmaLinux 8/9/10。"

    if [[ "$major" != "8" && "$major" != "9" && "$major" != "10" ]]; then
        warn "Detected AlmaLinux ${ver}. Script is tested for 8/9/10; continuing cautiously. / 检测到 AlmaLinux ${ver}，脚本按 8/9/10 测试，将继续尝试。"
    fi

    OS_MAJOR="$major"
    OS_VERSION="$ver"
    ok "Detected system / 检测到系统: ${PRETTY_NAME:-AlmaLinux $ver} (major=${OS_MAJOR})"
}

# =========================
# 端口检测
# =========================
check_port_available() {
    local port="$1"

    # 校验端口
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        die "Invalid port: $port / 端口无效: $port"
    fi

    log "Checking port ${port}... / 正在检测端口 ${port} 占用情况..."

    local port_in_use="no"
    local details=""

    if command -v ss >/dev/null 2>&1; then
        details="$(ss -ltnpH "sport = :${port}" 2>/dev/null || true)"
        [[ -n "$details" ]] && port_in_use="yes"
    elif command -v lsof >/dev/null 2>&1; then
        details="$(lsof -nP -iTCP:${port} -sTCP:LISTEN 2>/dev/null || true)"
        [[ -n "$details" ]] && port_in_use="yes"
    elif command -v netstat >/dev/null 2>&1; then
        details="$(netstat -ltnp 2>/dev/null | awk -v p=":${port}" '$4 ~ p"$" {print}')"
        [[ -n "$details" ]] && port_in_use="yes"
    else
        warn "No ss/lsof/netstat found, skipping port occupancy check. / 未找到 ss/lsof/netstat，跳过端口占用检测。"
        return 0
    fi

    if [[ "$port_in_use" == "yes" ]]; then
        # 如果是 cockpit 自身占用，则允许继续（可能是重复执行脚本）
        if echo "$details" | grep -qiE 'cockpit|systemd'; then
            warn "Port ${port} is already used by cockpit/systemd (possibly already configured). / 端口 ${port} 已被 cockpit/systemd 占用（可能已配置），将继续。"
            echo "$details" | sed 's/^/[INFO] Port usage \/ 端口占用: /'
            return 0
        fi

        err "Port ${port} is already in use. / 端口 ${port} 已被占用，无法继续安装配置 Cockpit。"
        echo "$details" | sed 's/^/[ERROR] Port usage \/ 端口占用: /' >&2
        die "Please free port ${port} or set another port via COCKPIT_PORT=<port>. / 请释放该端口，或通过 COCKPIT_PORT=<port> 指定其他端口后重试。"
    fi

    ok "Port ${port} is available. / 端口 ${port} 未被占用。"
}

configure_cockpit_port() {
    local port="$1"

    # 默认 9090 时无需额外修改（使用系统默认 socket 配置）
    if [[ "$port" == "9090" ]]; then
        return 0
    fi

    log "Configuring Cockpit listen port to ${port}... / 正在配置 Cockpit 监听端口为 ${port}..."

    # systemd socket drop-in（AlmaLinux 8/9/10 通用）
    run mkdir -p /etc/systemd/system/cockpit.socket.d
    cat > /etc/systemd/system/cockpit.socket.d/listen.conf <<EOF
[Socket]
# Reset default listen stream then set custom port
ListenStream=
ListenStream=${port}
EOF

    run systemctl daemon-reload

    # SELinux：非默认端口时需要放行端口标签（如系统启用了 SELinux）
    if command -v getenforce >/dev/null 2>&1; then
        local se_state
        se_state="$(getenforce || true)"
        if [[ "$se_state" == "Enforcing" || "$se_state" == "Permissive" ]]; then
            if ! command -v semanage >/dev/null 2>&1; then
                run dnf -y install policycoreutils-python-utils
            fi
            if command -v semanage >/dev/null 2>&1; then
                if semanage port -l | awk '{print $1,$3}' | grep -qw "websm_port_t ${port}/tcp"; then
                    ok "SELinux already allows websm_port_t on tcp/${port} / SELinux 已放行该端口。"
                else
                    run semanage port -a -t websm_port_t -p tcp "$port" || run semanage port -m -t websm_port_t -p tcp "$port"
                    ok "SELinux websm_port_t updated for tcp/${port} / 已更新 SELinux 端口标签。"
                fi
            else
                warn "semanage not available; skip SELinux port labeling. / 未找到 semanage，跳过 SELinux 端口标签设置。"
            fi
        fi
    fi

    ok "Cockpit socket port configured / Cockpit 监听端口已配置: ${port}"
}

# =========================
# 安装与配置 Cockpit
# =========================
install_cockpit() {
    log "Installing Cockpit packages... / 正在安装 Cockpit 软件包..."

    # 基础包
    local pkgs=(cockpit)

    # 常用插件（按需/按可用性安装）
    if [[ "$INSTALL_COCKPIT_PLUGINS" == "yes" ]]; then
        pkgs+=(cockpit-storaged cockpit-packagekit cockpit-networkmanager cockpit-selinux)
        # sosreport 插件在不同版本名称可能不同，单独尝试
    fi

    local to_install=()
    local p
    for p in "${pkgs[@]}"; do
        if dnf -q list --available "$p" >/dev/null 2>&1 || dnf -q list --installed "$p" >/dev/null 2>&1; then
            to_install+=("$p")
        else
            warn "Package not available, skipping / 软件包不可用，跳过: $p"
        fi
    done

    # 确保至少安装 cockpit 本体
    if [[ ${#to_install[@]} -eq 0 ]]; then
        to_install+=(cockpit)
    fi

    run dnf -y install "${to_install[@]}"

    # 可选插件：不存在也不影响主功能
    if [[ "$INSTALL_COCKPIT_PLUGINS" == "yes" ]]; then
        dnf -y install cockpit-sosreport >/dev/null 2>&1 || true
        dnf -y install cockpit-pcp >/dev/null 2>&1 || true
    fi

    ok "Cockpit packages installed. / Cockpit 软件包安装完成。"
}

enable_cockpit_service() {
    log "Enabling and starting cockpit.socket... / 正在启用并启动 cockpit.socket..."

    run systemctl enable --now cockpit.socket
    # 重新启动以确保端口变更（drop-in）生效
    run systemctl restart cockpit.socket

    # 确认服务状态（失败则报错）
    if systemctl is-active --quiet cockpit.socket; then
        ok "cockpit.socket is active. / cockpit.socket 已启动。"
    else
        die "cockpit.socket failed to start. Please check: systemctl status cockpit.socket / cockpit.socket 启动失败，请检查服务状态。"
    fi
}

configure_firewall_for_cockpit() {
    # firewalld 未安装则安装（AlmaLinux 默认通常有）
    if ! command -v firewall-cmd >/dev/null 2>&1; then
        log "firewalld not found, installing... / 未检测到 firewalld，正在安装..."
        run dnf -y install firewalld
    fi

    # 如果 firewalld 未运行，尝试启动
    if ! systemctl is-active --quiet firewalld; then
        warn "firewalld is not running. Starting and enabling firewalld... / firewalld 未运行，正在启动并启用..."
        run systemctl enable --now firewalld || {
            warn "Failed to start firewalld. Please open port ${COCKPIT_PORT}/tcp manually if needed. / firewalld 启动失败，如有需要请手动放行端口 ${COCKPIT_PORT}/tcp。"
            return 0
        }
    fi

    log "Configuring firewalld for Cockpit... / 正在配置防火墙放行 Cockpit..."

    # 默认端口优先使用 cockpit 服务名；自定义端口放行指定 TCP 端口
    if [[ "${COCKPIT_PORT}" == "9090" ]]; then
        if firewall-cmd --permanent --add-service=cockpit >/dev/null 2>&1; then
            run firewall-cmd --permanent --add-service=cockpit || true
            ok "Firewall service 'cockpit' allowed. / 已放行 firewalld 服务: cockpit"
        else
            run firewall-cmd --permanent --add-port="${COCKPIT_PORT}/tcp"
            ok "Firewall port ${COCKPIT_PORT}/tcp allowed. / 已放行防火墙端口: ${COCKPIT_PORT}/tcp"
        fi
    else
        run firewall-cmd --permanent --add-port="${COCKPIT_PORT}/tcp"
        ok "Firewall port ${COCKPIT_PORT}/tcp allowed. / 已放行防火墙端口: ${COCKPIT_PORT}/tcp"
    fi

    run firewall-cmd --reload
    ok "Firewalld reloaded. / 防火墙规则已重载。"
}

print_result() {
    local ip
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    [[ -n "$ip" ]] || ip="<server-ip>"

    echo
    ok "Cockpit installation completed. / Cockpit 安装配置完成。"
    echo -e "${YELLOW}Access / 访问方式:${NC}"
    echo -e "  - URL: https://${ip}:${COCKPIT_PORT}"
    echo -e "  - Local / 本机: https://localhost:${COCKPIT_PORT}"
    echo -e "  - Login / 登录: use a system user (e.g. root or sudo user) / 使用系统用户登录（如 root 或 sudo 用户）"
    echo
    echo -e "${YELLOW}Notes / 说明:${NC}"
    echo -e "  - Service / 服务: cockpit.socket (enabled and started / 已启用并启动)"
    echo -e "  - Firewall / 防火墙: cockpit service/port allowed (if firewalld active) / 已放行（若 firewalld 在运行）"
    echo -e "  - Log file / 日志文件: ${LOG_FILE}"
    if [[ "${OS_MAJOR:-}" == "8" ]]; then
        echo -e "  - AlmaLinux 8 note / 提示: if browser shows cert warning, you can proceed or configure a trusted certificate. / 浏览器证书告警可先继续访问或后续配置可信证书。"
    fi
}

# =========================
# 主流程
# =========================
main() {
    echo
    echo "============================================================"
    echo " AlmaLinux Cockpit One-Click Install Script (8/9/10)"
    echo " AlmaLinux Cockpit 一键安装配置脚本 (8/9/10)"
    echo "============================================================"
    echo

    require_root
    check_os

    log "Configuration / 配置:"
    log "  INSTALL_COCKPIT_PLUGINS=${INSTALL_COCKPIT_PLUGINS}"
    log "  COCKPIT_PORT=${COCKPIT_PORT}"
    log "  LOG_FILE=${LOG_FILE}"

    check_port_available "$COCKPIT_PORT"
    install_cockpit
    configure_cockpit_port "$COCKPIT_PORT"
    enable_cockpit_service
    configure_firewall_for_cockpit
    print_result
}

main "$@"
