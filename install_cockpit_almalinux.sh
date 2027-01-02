#!/bin/bash
# ==============================================================================
# RHEL 系 Cockpit 一键安装配置脚本（Rocky/Alma/CentOS Stream/RHEL）
# ------------------------------------------------------------------------------
# 功能:
#   1) 安装 Cockpit 及常用插件
#   2) 启用并启动 cockpit.socket
#   3) 配置 firewalld 放行 Cockpit 服务（如已启用 firewalld）
#   4) 检测 fail2ban，若已安装则自动添加 Cockpit 防爆破保护配置
#   5) 创建 Cockpit 管理用户（可选，普通用户权限，不授予服务器管理权限）
#   6) 检测已有 SSL 证书并自动套用到 Cockpit
#   7) 安装完成后可直接通过浏览器访问
#
# 适用系统: Rocky Linux / AlmaLinux / CentOS Stream / RHEL 8 / 9 / 10 (x86_64)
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
# 创建的 Cockpit 管理用户名（脚本运行时设置）
COCKPIT_CREATED_USER=""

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
    [[ -f /etc/os-release ]] || die "/etc/os-release not found. This script supports RHEL-family systems only. / 未找到 /etc/os-release，仅支持 RHEL 系系统。"
    # shellcheck disable=SC1091
    . /etc/os-release
    local id="${ID:-}"
    local id_like="${ID_LIKE:-}"
    local ver="${VERSION_ID:-}"
    local major="${ver%%.*}"

    if ! echo " ${id} ${id_like} " | grep -qiE 'rhel|fedora|centos|rocky|almalinux'; then
        die "Unsupported OS: ${PRETTY_NAME:-$id}. This script supports Rocky/Alma/CentOS Stream/RHEL 8/9/10. / 不支持的系统，仅支持 Rocky/Alma/CentOS Stream/RHEL 8/9/10。"
    fi

    if [[ "$major" != "8" && "$major" != "9" && "$major" != "10" ]]; then
        warn "Detected ${PRETTY_NAME:-$id $ver}. Script is tested for 8/9/10; continuing cautiously. / 检测到 ${PRETTY_NAME:-$id $ver}，脚本按 8/9/10 测试，将继续尝试。"
    fi

    OS_MAJOR="$major"
    OS_VERSION="$ver"
    ok "Detected system / 检测到系统: ${PRETTY_NAME:-$id $ver} (major=${OS_MAJOR})"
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

# =========================
# Cockpit 管理用户（可选：普通用户，无 sudo/wheel，不得管理服务器）
# =========================
create_cockpit_user() {
    log "Cockpit management user setup... / 配置 Cockpit 管理用户..."

    local username=""
    local yn=""
    read -r -p "是否创建 Cockpit 管理用户? [y/N]: " yn
    if [[ "${yn}" != "y" && "${yn}" != "Y" ]]; then
        log "Skipped Cockpit user creation. / 已跳过创建 Cockpit 管理用户。"
        return 0
    fi

    read -r -p "请输入 Cockpit 用户名 [cockpitadmin]: " username
    username="${username:-cockpitadmin}"
    [[ "$username" =~ ^[A-Za-z_][A-Za-z0-9_-]{0,31}$ ]] || die "Invalid username / 用户名无效（仅允许字母/数字/下划线，且以字母或下划线开头）: ${username}"

    if id "$username" >/dev/null 2>&1; then
        ok "User already exists / 用户已存在: ${username}"
    else
        # 创建普通用户（不加入 wheel/sudo），仅用于 Cockpit 登录，不授予服务器管理权限
        run useradd -m -s /bin/bash "$username"
        ok "User created / 已创建用户: ${username}"
    fi

    # 确保不在 wheel 组（避免获得服务器管理/sudo 权限）
    if id -nG "$username" | grep -qw wheel; then
        run gpasswd -d "$username" wheel || true
        warn "Removed ${username} from wheel to prevent server admin access / 已将 ${username} 从 wheel 移除，避免服务器管理权限。"
    fi

    echo "请为 ${username} 设置密码（用于 Cockpit Web 登录） / Set password for ${username} (for Cockpit Web login):"
    passwd "$username" || die "Failed to set password / 设置密码失败"

    # 说明：不加入 wheel，不授予 sudo；Cockpit 中仅为普通用户权限，不得管理服务器
    ok "Cockpit user ready (no wheel/sudo, no server admin permission) / Cockpit 用户已就绪（无 wheel/sudo，无服务器管理权限）: ${username}"
    COCKPIT_CREATED_USER="$username"
}

# =========================
# SSL 证书（可选：检测已有证书并套用到 Cockpit）
# =========================
configure_cockpit_tls() {
    log "Checking existing SSL certificates for Cockpit... / 正在检测可用于 Cockpit 的现有 SSL 证书..."
    run mkdir -p /etc/cockpit/ws-certs.d

    local cert_src="" key_src="" domain_hint=""

    # 1) 项目脚本常见路径：/etc/xray/tls/<domain>.crt/.key
    if [[ -d /etc/xray/tls ]]; then
        local c k
        for c in /etc/xray/tls/*.crt; do
            [[ -f "$c" ]] || continue
            k="${c%.crt}.key"
            if [[ -s "$c" && -s "$k" ]]; then
                cert_src="$c"
                key_src="$k"
                domain_hint="$(basename "$c" .crt)"
                break
            fi
        done
    fi

    # 2) acme.sh ecc 证书（~/.acme.sh/<domain>_ecc）
    if [[ -z "$cert_src" && -d "$HOME/.acme.sh" ]]; then
        local d dom
        for d in "$HOME"/.acme.sh/*_ecc; do
            [[ -d "$d" ]] || continue
            dom="$(basename "$d" _ecc)"
            if [[ -s "$d/fullchain.cer" && -s "$d/${dom}.key" ]]; then
                cert_src="$d/fullchain.cer"
                key_src="$d/${dom}.key"
                domain_hint="$dom"
                break
            fi
        done
    fi

    # 3) Let's Encrypt 证书（/etc/letsencrypt/live/<domain>）
    if [[ -z "$cert_src" && -d /etc/letsencrypt/live ]]; then
        local d
        for d in /etc/letsencrypt/live/*; do
            [[ -d "$d" ]] || continue
            if [[ -s "$d/fullchain.pem" && -s "$d/privkey.pem" ]]; then
                cert_src="$d/fullchain.pem"
                key_src="$d/privkey.pem"
                domain_hint="$(basename "$d")"
                break
            fi
        done
    fi

    if [[ -z "$cert_src" ]]; then
        log "No existing SSL certificate found, keeping Cockpit self-signed certificate. / 未检测到现有 SSL 证书，保持 Cockpit 默认自签名证书。"
        return 0
    fi

    log "Found existing SSL certificate / 检测到现有 SSL 证书: ${cert_src}"
    log "Matched key / 匹配私钥: ${key_src}"

    # 读取/复制前校验（避免“检测到但漏复制/复制不完整”导致 cockpit 启动失败）
    if [[ ! -r "$cert_src" || ! -r "$key_src" ]]; then
        warn "Certificate or key is not readable; skip applying to Cockpit. / 证书或私钥不可读，跳过套用到 Cockpit。"
        return 0
    fi
    if [[ ! -s "$cert_src" || ! -s "$key_src" ]]; then
        warn "Certificate or key is empty; skip applying to Cockpit. / 证书或私钥为空，跳过套用到 Cockpit。"
        return 0
    fi
    if command -v openssl >/dev/null 2>&1; then
        local cert_pub key_pub
        cert_pub="$(openssl x509 -in "$cert_src" -noout -pubkey 2>/dev/null | openssl sha256 2>/dev/null || true)"
        key_pub="$(openssl pkey -in "$key_src" -pubout 2>/dev/null | openssl sha256 2>/dev/null || true)"
        if [[ -z "$cert_pub" || -z "$key_pub" || "$cert_pub" != "$key_pub" ]]; then
            warn "Certificate/key mismatch or unreadable by openssl; skip applying to Cockpit. / 证书与私钥不匹配或 openssl 无法读取，跳过套用到 Cockpit。"
            warn "  cert: ${cert_src}"
            warn "  key : ${key_src}"
            return 0
        fi
    else
        warn "openssl not found; skip cert/key pair validation. / 未找到 openssl，跳过证书/私钥配对校验。"
    fi

    local cert_group="cockpit-ws"
    if ! getent group cockpit-ws >/dev/null 2>&1; then
        # 兼容少见环境：无 cockpit-ws 组时回退 root，并使用 600 避免私钥泄露
        cert_group="root"
        warn "Group cockpit-ws not found; will use root:root 600 for Cockpit cert. / 未找到 cockpit-ws 组，将使用 root:root 600（兼容模式）。"
    fi

    local ts target tmp_target backup_dir
    ts="$(date +%Y%m%d_%H%M%S)"
    target="/etc/cockpit/ws-certs.d/${domain_hint:-cockpit}.cert"
    tmp_target="$(mktemp /tmp/cockpit-cert.XXXXXX)"
    backup_dir="/etc/cockpit/ws-certs.d/backup_${ts}"
    mkdir -p "$backup_dir"

    # 备份现有证书文件，避免 Cockpit 按文件名选中旧/坏证书
    local f
    for f in /etc/cockpit/ws-certs.d/*.cert /etc/cockpit/ws-certs.d/*.crt; do
        [[ -e "$f" ]] || continue
        cp -a "$f" "$backup_dir/" 2>/dev/null || true
        rm -f "$f" 2>/dev/null || true
    done

    # Cockpit 要求：私钥 + 证书链放在同一个文件（.cert/.crt），并放在 /etc/cockpit/ws-certs.d/
    umask 077
    if ! cat "$key_src" "$cert_src" > "$tmp_target"; then
        rm -f "$tmp_target"
        # 恢复旧证书
        for f in "$backup_dir"/*.cert "$backup_dir"/*.crt; do
            [[ -e "$f" ]] || continue
            cp -a "$f" /etc/cockpit/ws-certs.d/ 2>/dev/null || true
        done
        warn "Failed to build Cockpit certificate file; restored previous certs. / 组合 Cockpit 证书文件失败，已恢复旧证书。"
        return 0
    fi

    # 校验合并后的文件确实包含私钥与证书（防止漏复制）
    if ! grep -q "BEGIN .*PRIVATE KEY" "$tmp_target" || ! grep -q "BEGIN CERTIFICATE" "$tmp_target"; then
        rm -f "$tmp_target"
        for f in "$backup_dir"/*.cert "$backup_dir"/*.crt; do
            [[ -e "$f" ]] || continue
            cp -a "$f" /etc/cockpit/ws-certs.d/ 2>/dev/null || true
        done
        warn "Combined cert file is incomplete (missing key/cert); restored previous certs. / 合并后的证书文件不完整（缺少私钥或证书），已恢复旧证书。"
        return 0
    fi

    install -m 0640 -o root -g "$cert_group" "$tmp_target" "$target" 2>/dev/null || {
        cp -a "$tmp_target" "$target"
        chown root:"$cert_group" "$target" 2>/dev/null || chown root:root "$target" 2>/dev/null || true
        if [[ "$cert_group" == "cockpit-ws" ]]; then
            chmod 640 "$target"
        else
            chmod 600 "$target"
        fi
    }
    rm -f "$tmp_target"

    # 确认目标文件落盘且非空
    if [[ ! -s "$target" ]]; then
        for f in "$backup_dir"/*.cert "$backup_dir"/*.crt; do
            [[ -e "$f" ]] || continue
            cp -a "$f" /etc/cockpit/ws-certs.d/ 2>/dev/null || true
        done
        warn "Cockpit certificate copy failed (target missing/empty); restored previous certs. / Cockpit 证书复制失败（目标文件缺失/为空），已恢复旧证书。"
        return 0
    fi

    ok "Installed certificate for Cockpit / 已为 Cockpit 配置证书: $target"

    # 重启 cockpit 使证书生效，并验证服务状态；失败则回滚，避免“证书检测到了但服务起不来”
    systemctl restart cockpit.socket 2>/dev/null || true
    if ! systemctl restart cockpit 2>/dev/null; then
        warn "Cockpit failed to start with the detected certificate; rolling back. / 使用检测到的证书后 Cockpit 启动失败，正在回滚。"
        rm -f "$target"
        for f in "$backup_dir"/*.cert "$backup_dir"/*.crt; do
            [[ -e "$f" ]] || continue
            cp -a "$f" /etc/cockpit/ws-certs.d/ 2>/dev/null || true
        done
        systemctl restart cockpit.socket 2>/dev/null || true
        systemctl restart cockpit 2>/dev/null || true
        warn "Rolled back to previous Cockpit certificates. Please check cert format/permissions. / 已回滚到原 Cockpit 证书，请检查证书格式/权限。"
        warn "  cert: ${cert_src}"
        warn "  key : ${key_src}"
        return 0
    fi

    ok "Cockpit restarted to apply certificate / 已重启 Cockpit 以应用证书。"
}

# =========================
# fail2ban 防护（可选：仅在已安装 fail2ban 时配置）
# =========================
configure_fail2ban_for_cockpit() {
    # 仅当系统已安装 fail2ban 时配置（按需求：已安装才加保护）
    if ! command -v fail2ban-client >/dev/null 2>&1; then
        log "fail2ban not detected, skipping Cockpit fail2ban protection. / 未检测到 fail2ban，跳过 Cockpit 防护配置。"
        return 0
    fi

    log "fail2ban detected. Configuring Cockpit protection... / 检测到 fail2ban，正在配置 Cockpit 防爆破保护..."

    # 自定义 filter（匹配 /var/log/secure 中 cockpit PAM 认证失败）
    # 说明：AlmaLinux/RHEL 下 Cockpit 登录失败通常会记录为 pam_unix(cockpit:auth) authentication failure
    local filter_file="/etc/fail2ban/filter.d/cockpit.conf"
    if [[ ! -f "$filter_file" ]]; then
        cat > "$filter_file" <<'EOF'
# Fail2Ban filter for Cockpit Web Console (AlmaLinux/RHEL)
# Matches PAM authentication failures from cockpit-session in /var/log/secure
[Definition]
failregex = ^.*pam_unix\(cockpit:auth\):\s+authentication failure;.*\brhost=<HOST>\b
            ^.*pam_unix\(cockpit:auth\):\s+check pass; user unknown.*\brhost=<HOST>\b
ignoreregex =
EOF
        ok "Created fail2ban filter / 已创建 fail2ban 过滤器: $filter_file"
    else
        ok "fail2ban filter already exists, keeping current file / 过滤器已存在，保留现有文件: $filter_file"
    fi

    # jail 配置（使用 jail.d，避免修改主配置）
    local jail_file="/etc/fail2ban/jail.d/cockpit.local"
    cat > "$jail_file" <<EOF
[cockpit]
enabled = true
port = ${COCKPIT_PORT}
filter = cockpit
logpath = /var/log/secure
backend = auto
maxretry = 3
findtime = 10m
bantime = 1h
# 逐步增加重复攻击者的封禁时间
bantime.increment = true
bantime.factor = 1
bantime.maxtime = 1w
EOF
    ok "Wrote fail2ban jail config / 已写入 fail2ban jail 配置: $jail_file (port=${COCKPIT_PORT})"

    # recidive：重复攻击 IP 长期封禁（24h 内被封禁 3 次 -> 封禁 7 天，封禁所有端口）
    local recidive_file="/etc/fail2ban/jail.d/recidive.local"
    cat > "$recidive_file" <<'EOF'
[recidive]
enabled = true
logpath = /var/log/fail2ban.log
banaction = %(banaction_allports)s
bantime = 7d
findtime = 1d
maxretry = 3
EOF
    ok "Wrote fail2ban recidive jail / 已写入 fail2ban recidive 长期封禁规则: $recidive_file"

    # 确保 fail2ban 可读取/重载配置
    if systemctl is-active --quiet fail2ban; then
        if fail2ban-client reload >/dev/null 2>&1; then
            ok "fail2ban reloaded / fail2ban 已重载配置。"
        else
            run systemctl restart fail2ban
            ok "fail2ban restarted / fail2ban 已重启。"
        fi
    else
        warn "fail2ban is installed but not running. Starting and enabling... / fail2ban 已安装但未运行，正在启动并启用..."
        run systemctl enable --now fail2ban
    fi

    # 显示 cockpit jail 状态（非致命）
    if command -v fail2ban-client >/dev/null 2>&1; then
        fail2ban-client status cockpit 2>/dev/null | sed 's/^/[INFO] fail2ban: /' || warn "Could not query cockpit jail status now; please check manually: fail2ban-client status cockpit"
    fi

    ok "Cockpit fail2ban protection configured / Cockpit fail2ban 防护已配置。"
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
    if [[ -n "${COCKPIT_CREATED_USER}" ]]; then
        echo -e "  - Login / 登录: ${COCKPIT_CREATED_USER}（普通用户，无 sudo/wheel，无服务器管理权限）"
    else
        echo -e "  - Login / 登录: use a system user (e.g. root or sudo user) / 使用系统用户登录（如 root 或 sudo 用户）"
    fi
    echo
    echo -e "${YELLOW}Notes / 说明:${NC}"
    echo -e "  - Service / 服务: cockpit.socket (enabled and started / 已启用并启动)"
    echo -e "  - Firewall / 防火墙: cockpit service/port allowed (if firewalld active) / 已放行（若 firewalld 在运行）"
    if command -v fail2ban-client >/dev/null 2>&1; then
        echo -e "  - fail2ban: Cockpit + recidive jails configured / 已检测到 fail2ban 并配置 Cockpit + recidive 长期封禁"
    else
        echo -e "  - fail2ban: not detected, skipped / 未检测到 fail2ban，已跳过"
    fi
    if ls /etc/cockpit/ws-certs.d/*.cert >/dev/null 2>&1 || ls /etc/cockpit/ws-certs.d/*.crt >/dev/null 2>&1; then
        echo -e "  - TLS: existing certificate applied (if detected) / 已检测并套用现有证书（如存在）"
    else
        echo -e "  - TLS: using Cockpit default self-signed certificate / 使用 Cockpit 默认自签名证书"
    fi
    echo -e "  - Log file / 日志文件: ${LOG_FILE}"
    if [[ "${OS_MAJOR:-}" == "8" ]]; then
        echo -e "  - EL8 note / 提示: if browser shows cert warning, you can proceed or configure a trusted certificate. / 浏览器证书告警可先继续访问或后续配置可信证书。"
    fi
}

# =========================
# 主流程
# =========================
main() {
    echo
    echo "============================================================"
    echo " RHEL-family Cockpit One-Click Install Script (8/9/10)"
    echo " Rocky/Alma/CentOS Stream/RHEL Cockpit 一键安装配置脚本 (8/9/10)"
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
    configure_fail2ban_for_cockpit
    create_cockpit_user
    configure_cockpit_tls
    print_result
}

main "$@"
