#!/bin/sh
# shellcheck shell=bash
# Alpine 可使用 sh ss-rust.sh 启动；仅以下引导段使用 POSIX sh 语法。
if [ -z "${BASH_VERSION:-}" ]; then
    if [ ! -f "$0" ]; then
        printf '%s\n' '请先下载脚本，再运行 sh ss-rust.sh；不要通过管道传给 sh。' >&2
        exit 1
    fi
    if ! command -v bash >/dev/null 2>&1; then
        if command -v apk >/dev/null 2>&1 && [ "$(id -u)" -eq 0 ]; then
            apk add --no-cache bash || exit 1
        else
            printf '%s\n' '请先安装 Bash，再运行此脚本。' >&2
            exit 1
        fi
    fi
    exec bash "$0" "$@"
fi

# SS-Rust 一键安装脚本
# 系统: systemd Linux / Alpine Linux (OpenRC + musl)
# 支持: ss2022 (2022-blake3-aes-128-gcm) / ss128 (aes-128-gcm) / 双节点
# 自动生成 SS订阅 + Surge + Clash 配置
# GitHub: https://github.com/mango082888-bit/ss-rust

# ============ 颜色 ============
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# ============ 全局变量 ============
SERVER_IP=""
PORT_2022=""
KEY_2022=""
METHOD_2022=""
PORT_RAW=""
KEY_RAW=""
METHOD_RAW=""

# ============ 基础检测 ============
check_root() {
    [[ $EUID -ne 0 ]] && error "请使用 root 用户运行"
}

get_pkg_manager() {
    if command -v apt &>/dev/null; then
        PKG="apt"
    elif command -v dnf &>/dev/null; then
        PKG="dnf"
    elif command -v yum &>/dev/null; then
        PKG="yum"
    elif command -v apk &>/dev/null; then
        PKG="apk"
    else
        error "不支持的包管理器"
    fi
}

install_deps() {
    info "安装依赖..."
    case $PKG in
        apt) apt update -qq && apt install -y -qq ca-certificates curl openssl xz-utils tar chrony python3 ;;
        dnf) dnf install -y -q ca-certificates curl openssl xz tar chrony python3 ;;
        yum) yum install -y -q ca-certificates curl openssl xz tar chrony python3 ;;
        apk) apk add --no-cache --quiet bash ca-certificates curl openssl xz tar chrony chrony-openrc python3 openrc ;;
        *) error "请先检测包管理器" ;;
    esac || error "依赖安装失败，请检查软件源和网络后重试"
}

get_arch() {
    local libc="gnu"
    [[ -f /etc/alpine-release ]] && libc="musl"
    case $(uname -m) in
        x86_64)  echo "x86_64-unknown-linux-${libc}" ;;
        aarch64) echo "aarch64-unknown-linux-${libc}" ;;
        armv7l)  echo "armv7-unknown-linux-${libc}eabihf" ;;
        *)       error "不支持的架构: $(uname -m)" ;;
    esac
}

# ============ 服务管理 (systemd / OpenRC) ============
get_service_manager() {
    if command -v rc-service &>/dev/null && command -v rc-update &>/dev/null; then
        INIT="openrc"
    elif command -v systemctl &>/dev/null; then
        INIT="systemd"
    else
        error "未找到 systemd 或 OpenRC；Alpine 请先运行 apk add openrc"
    fi
}

service_action() {
    get_service_manager
    case $INIT in
        openrc) rc-service ss-rust "$1" ;;
        systemd) systemctl "$1" ss-rust ;;
    esac
}

service_is_active() {
    get_service_manager
    case $INIT in
        openrc) rc-service ss-rust status &>/dev/null ;;
        systemd) systemctl is-active --quiet ss-rust ;;
    esac
}

service_status() {
    if service_is_active; then echo "active"; else echo "inactive"; fi
}

service_logs() {
    get_service_manager
    case $INIT in
        openrc)
            if [[ -f /var/log/ss-rust.log ]]; then
                tail -n "${1:-30}" /var/log/ss-rust.log
            else
                warn "暂无日志: /var/log/ss-rust.log"
            fi
            ;;
        systemd) journalctl -u ss-rust --no-pager -n "${1:-30}" ;;
    esac
}

is_valid_ipv4() {
    local ip="$1"
    printf '%s\n' "$ip" | awk -F. '
        NF != 4 { exit 1 }
        {
            for (i = 1; i <= 4; i++) {
                if ($i !~ /^[0-9]+$/ || $i + 0 < 0 || $i + 0 > 255) exit 1
            }
        }
    '
}

get_ip() {
    local ip="" endpoint=""
    for endpoint in \
        "https://api-ipv4.ip.sb/ip" \
        "https://api.ipify.org" \
        "https://ipinfo.io/ip" \
        "https://ifconfig.me/ip"; do
        ip=$(curl -4fsS --proto '=https' --tlsv1.2 --connect-timeout 5 --max-time 8 "$endpoint" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ -n "$ip" ]] && is_valid_ipv4 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    error "无法通过 HTTPS 获取有效的公网 IPv4"
}

# ============ 时间同步 ============
sync_time() {
    info "同步系统时间..."
    get_service_manager
    if [[ "$INIT" == "systemd" ]] && command -v timedatectl &>/dev/null; then
        timedatectl set-ntp true 2>/dev/null || true
    fi
    if command -v chronyd &>/dev/null; then
        if [[ "$INIT" == "openrc" ]]; then
            rc-update add chronyd default 2>/dev/null || warn "chronyd 开机启动设置失败"
            rc-service chronyd start 2>/dev/null || warn "chronyd 启动失败，请检查时间同步"
        else
            systemctl enable --now chronyd 2>/dev/null || systemctl enable --now chrony 2>/dev/null || true
        fi
        chronyc makestep 2>/dev/null || true
    fi
    info "当前时间: $(date '+%Y-%m-%d %H:%M:%S %Z')"
}

compute_sha256() {
    local file="$1"
    if command -v sha256sum &>/dev/null; then
        sha256sum "$file" | awk '{print tolower($1)}'
    elif command -v openssl &>/dev/null; then
        openssl dgst -sha256 "$file" | awk '{print tolower($NF)}'
    else
        return 1
    fi
}

check_tar_safe() {
    local archive="$1"
    local list_flag="$2"
    local entries
    entries=$(tar "$list_flag" "$archive" 2>/dev/null) || return 1
    if printf '%s\n' "$entries" | awk '/^\// || /(^|\/)\.\.(\/|$)/ { found = 1 } END { exit !found }'; then
        return 1
    fi
    return 0
}

# ============ 安装 ss-rust ============
install_ssrust() (
    info "安装 shadowsocks-rust..."
    local arch_name
    arch_name=$(get_arch) || error "无法选择当前系统的二进制文件"

    local latest tag_re
    tag_re='^v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$'
    latest=$(curl --proto '=https' --tlsv1.2 -fsSL --connect-timeout 10 --max-time 15 \
        https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/latest 2>/dev/null \
        | grep tag_name | head -1 | sed 's/.*"v/v/;s/".*//' || true)
    if [[ ! "$latest" =~ ${tag_re} ]]; then
        latest="v1.24.0"
        warn "无法获取有效最新版本号，回退至固定版本: $latest"
    fi
    info "版本: $latest"

    local url="https://github.com/shadowsocks/shadowsocks-rust/releases/download/${latest}/shadowsocks-${latest}.${arch_name}.tar.xz"
    local sha_url="${url}.sha256"

    local download_dir
    download_dir=$(mktemp -d) || error "无法创建下载目录"
    trap 'rm -rf -- "$download_dir"' EXIT
    cd "$download_dir" || error "无法进入下载目录"
    curl --proto '=https' --tlsv1.2 -fSL --connect-timeout 15 --max-time 120 "$url" -o ss-rust-dl.tar.xz || error "下载失败: $url"
    curl --proto '=https' --tlsv1.2 -fSL --connect-timeout 15 --max-time 30 "$sha_url" -o ss-rust-dl.tar.xz.sha256 || error "校验和文件下载失败: $sha_url"

    local expected_sha actual_sha hex_re
    hex_re='^[0-9a-f]{64}$'
    expected_sha=$(awk 'NR==1 {print tolower($1)}' ss-rust-dl.tar.xz.sha256)
    [[ "$expected_sha" =~ ${hex_re} ]] || error "官方 SHA-256 校验和格式无效"
    actual_sha=$(compute_sha256 ss-rust-dl.tar.xz) || error "缺少 sha256sum 或 openssl，无法校验压缩包完整性"
    if [[ "$actual_sha" != "$expected_sha" ]]; then
        error "SHA-256 校验失败！期望: ${expected_sha}，实际: ${actual_sha}"
    fi
    info "SHA-256 完整性校验通过"

    local fsize
    fsize=$(stat -c%s ss-rust-dl.tar.xz 2>/dev/null || stat -f%z ss-rust-dl.tar.xz 2>/dev/null)
    [[ "$fsize" -lt 100000 ]] && error "下载失败 (${fsize} bytes)"

    if command -v file &>/dev/null; then
        file ss-rust-dl.tar.xz | grep -q "XZ" || error "下载的文件不是有效的 XZ 压缩包"
    fi

    check_tar_safe ss-rust-dl.tar.xz -tJf || error "压缩包包含非法路径或损坏，拒绝解压"
    tar xf ss-rust-dl.tar.xz || error "解压失败"
    [[ ! -f ssserver ]] && error "找不到 ssserver"

    mkdir -p /usr/local/bin || error "无法创建安装目录"
    cp -f ssserver /usr/local/bin/ || error "无法安装 ssserver"
    cp -f sslocal /usr/local/bin/ 2>/dev/null || true
    chmod +x /usr/local/bin/ssserver || error "无法设置 ssserver 执行权限"
    [[ ! -f /usr/local/bin/sslocal ]] || chmod +x /usr/local/bin/sslocal

    rm -f ss-rust-dl.tar.xz ss-rust-dl.tar.xz.sha256 ssserver sslocal ssurl ssmanager ssservice

    /usr/local/bin/ssserver --version && info "shadowsocks-rust 安装完成" || error "安装验证失败"
)

# ============ 节点选择 + 端口密码 + 写配置 ============
validate_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

select_and_configure() {
    SERVER_IP=$(get_ip)
    mkdir -p /etc/shadowsocks-rust
    chmod 700 /etc/shadowsocks-rust

    # 清空
    PORT_2022="" ; KEY_2022="" ; METHOD_2022=""
    PORT_RAW="" ; KEY_RAW="" ; METHOD_RAW=""

    echo ""
    echo -e "${CYAN}════════════════════════════════════════${NC}"
    echo -e "${CYAN}  🔐 选择节点类型${NC}"
    echo -e "${CYAN}════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${GREEN}1.${NC} SS2022-128  (2022-blake3-aes-128-gcm) — 新协议，推荐"
    echo -e "  ${GREEN}2.${NC} SS-AES-128  (aes-128-gcm) — 传统协议，兼容性好"
    echo -e "  ${GREEN}3.${NC} 双节点全装  (SS2022 + SS128)"
    echo ""
    read -rp "请选择 [1-3] (默认3): " node_choice
    node_choice=${node_choice:-3}

    case "$node_choice" in
        1|2|3) ;;
        *) error "无效的节点类型选择: ${node_choice}（仅支持 1、2 或 3）" ;;
    esac

    if [[ "$node_choice" == "1" || "$node_choice" == "3" ]]; then
        local dp dk
        dp=$((RANDOM % 10000 + 20000))
        dk=$(openssl rand -base64 16) || error "生成 SS2022 密钥失败"
        echo ""
        echo -e "  ${GREEN}SS2022-128 配置:${NC}"
        read -rp "    端口 [回车=${dp}]: " PORT_2022
        PORT_2022=${PORT_2022:-$dp}
        validate_port "$PORT_2022" || error "SS2022 端口无效（必须为 1-65535）: ${PORT_2022}"
        read -rp "    密码 [回车=${dk}]: " KEY_2022
        KEY_2022=${KEY_2022:-$dk}
        [[ -n "$KEY_2022" ]] || error "SS2022 密码不能为空"
        METHOD_2022="2022-blake3-aes-128-gcm"
    fi

    if [[ "$node_choice" == "2" || "$node_choice" == "3" ]]; then
        local dp2 dk2
        dp2=$((RANDOM % 10000 + 30000))
        dk2=$(openssl rand -base64 16) || error "生成 SS128 密钥失败"
        echo ""
        echo -e "  ${GREEN}SS-AES-128 配置:${NC}"
        read -rp "    端口 [回车=${dp2}]: " PORT_RAW
        PORT_RAW=${PORT_RAW:-$dp2}
        validate_port "$PORT_RAW" || error "SS-AES-128 端口无效（必须为 1-65535）: ${PORT_RAW}"
        read -rp "    密码 [回车=${dk2}]: " KEY_RAW
        KEY_RAW=${KEY_RAW:-$dk2}
        [[ -n "$KEY_RAW" ]] || error "SS-AES-128 密码不能为空"
        METHOD_RAW="aes-128-gcm"
    fi

    if [[ -n "$PORT_2022" && -n "$PORT_RAW" && "$PORT_2022" == "$PORT_RAW" ]]; then
        error "双节点端口不能相同: ${PORT_2022}"
    fi

    # 通过 sys.argv 安全传参写入 JSON 配置（避免代码注入）并强制 0600 权限
    python3 - "$PORT_2022" "$METHOD_2022" "$KEY_2022" "$PORT_RAW" "$METHOD_RAW" "$KEY_RAW" <<'PY' || error "生成配置失败"
import json, os, sys

port_2022, method_2022, key_2022, port_raw, method_raw, key_raw = sys.argv[1:7]
servers = []
if port_2022:
    servers.append({
        'server': '0.0.0.0',
        'server_port': int(port_2022),
        'method': method_2022,
        'password': key_2022,
        'timeout': 300,
        'fast_open': True,
    })
if port_raw:
    servers.append({
        'server': '0.0.0.0',
        'server_port': int(port_raw),
        'method': method_raw,
        'password': key_raw,
        'timeout': 300,
        'fast_open': True,
    })

if not servers:
    raise SystemExit('未配置任何节点')

cfg_path = '/etc/shadowsocks-rust/config.json'
tmp_path = cfg_path + '.tmp'
fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        json.dump({'servers': servers}, f, indent=4)
    os.chmod(tmp_path, 0o600)
    os.replace(tmp_path, cfg_path)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
print('OK')
PY

    info "配置文件: /etc/shadowsocks-rust/config.json"
}

# ============ 安装服务 ============
setup_service() {
    get_service_manager
    if [[ "$INIT" == "openrc" ]]; then
        mkdir -p /etc/init.d
        cat > /etc/init.d/ss-rust << 'EOF'
#!/sbin/openrc-run
name="ss-rust"
description="Shadowsocks-Rust Server"
supervisor="supervise-daemon"
command="/usr/local/bin/ssserver"
command_args="-c /etc/shadowsocks-rust/config.json"
pidfile="/run/${RC_SVCNAME}.pid"
respawn_delay=5
respawn_max=0
output_log="/var/log/ss-rust.log"
error_log="/var/log/ss-rust.log"
rc_ulimit="-n 65535"

depend() {
    need net
    after firewall
}

start_pre() {
    checkpath --file --mode 0600 --owner root:root "$output_log"
}
EOF
        chmod +x /etc/init.d/ss-rust || error "无法设置 OpenRC 服务权限"
        rc-update add ss-rust default || error "无法设置 ss-rust 开机启动"
    else
        mkdir -p /etc/systemd/system
        cat > /etc/systemd/system/ss-rust.service << 'EOF'
[Unit]
Description=Shadowsocks-Rust Server
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/ssserver -c /etc/shadowsocks-rust/config.json
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

        systemctl daemon-reload || error "systemd 重载失败"
        systemctl enable ss-rust || error "无法设置 ss-rust 开机启动"
    fi
    if service_is_active; then
        service_action restart || error "ss-rust 服务重启失败"
    else
        service_action start || error "ss-rust 服务启动失败"
    fi
    sleep 2

    if service_is_active; then
        info "ss-rust 服务启动成功"
    else
        service_logs 5
        error "ss-rust 服务启动失败"
    fi
}

# ============ 读取现有配置 ============
load_config() {
    [[ ! -f /etc/shadowsocks-rust/config.json ]] && return 1
    SERVER_IP=$(get_ip)
    PORT_2022="" ; KEY_2022="" ; METHOD_2022=""
    PORT_RAW="" ; KEY_RAW="" ; METHOD_RAW=""

    local tmp_fields k v
    tmp_fields=$(mktemp) || return 1
    chmod 600 "$tmp_fields"
    if ! python3 - <<'PY' > "$tmp_fields" 2>/dev/null
import json, sys

with open('/etc/shadowsocks-rust/config.json', encoding='utf-8') as f:
    c = json.load(f)

out = sys.stdout.buffer
for s in c.get('servers', []):
    m = str(s.get('method', ''))
    port = str(s.get('server_port', ''))
    pwd = str(s.get('password', ''))
    if '2022' in m:
        pairs = [('PORT_2022', port), ('KEY_2022', pwd), ('METHOD_2022', m)]
    else:
        pairs = [('PORT_RAW', port), ('KEY_RAW', pwd), ('METHOD_RAW', m)]
    for key, val in pairs:
        out.write(key.encode('utf-8') + b'\x00' + val.encode('utf-8') + b'\x00')
PY
    then
        rm -f -- "$tmp_fields"
        return 1
    fi

    while IFS= read -r -d '' k && IFS= read -r -d '' v; do
        case "$k" in
            PORT_2022)   PORT_2022="$v" ;;
            KEY_2022)    KEY_2022="$v" ;;
            METHOD_2022) METHOD_2022="$v" ;;
            PORT_RAW)    PORT_RAW="$v" ;;
            KEY_RAW)     KEY_RAW="$v" ;;
            METHOD_RAW)  METHOD_RAW="$v" ;;
        esac
    done < "$tmp_fields"
    rm -f -- "$tmp_fields"
    return 0
}

# ============ 生成订阅 ============
gen_subscribe() {
    load_config || return
    local sub_dir="/etc/shadowsocks-rust/subscribe"
    mkdir -p "$sub_dir"
    chmod 700 /etc/shadowsocks-rust "$sub_dir"

    local nl=$'\n'
    local uris="" surge="" clash="" info_txt="" uri="" now="" esc_key=""
    URI_2022=""
    URI_RAW=""
    now=$(date '+%Y-%m-%d %H:%M:%S')

    if [[ -n "$PORT_2022" ]]; then
        uri="ss://$(printf '%s' "${METHOD_2022}:${KEY_2022}" | base64 | tr -d '\n')@${SERVER_IP}:${PORT_2022}#SS2022-128"
        URI_2022="$uri"
        esc_key="${KEY_2022//\\/\\\\}"
        esc_key="${esc_key//\"/\\\"}"
        uris="${uris}${uri}${nl}"
        surge="${surge}SS2022-128 = ss, ${SERVER_IP}, ${PORT_2022}, encrypt-method=${METHOD_2022}, password=${KEY_2022}${nl}"
        clash="${clash}  - name: SS2022-128${nl}    type: ss${nl}    server: ${SERVER_IP}${nl}    port: ${PORT_2022}${nl}    cipher: ${METHOD_2022}${nl}    password: \"${esc_key}\"${nl}${nl}"
        info_txt="${info_txt}【SS2022-AES-128】新协议${nl}  地址: ${SERVER_IP}${nl}  端口: ${PORT_2022}${nl}  加密: ${METHOD_2022}${nl}  密码: ${KEY_2022}${nl}${nl}"
    fi

    if [[ -n "$PORT_RAW" ]]; then
        uri="ss://$(printf '%s' "${METHOD_RAW}:${KEY_RAW}" | base64 | tr -d '\n')@${SERVER_IP}:${PORT_RAW}#SS-AES-128"
        URI_RAW="$uri"
        esc_key="${KEY_RAW//\\/\\\\}"
        esc_key="${esc_key//\"/\\\"}"
        uris="${uris}${uri}${nl}"
        surge="${surge}SS-AES-128 = ss, ${SERVER_IP}, ${PORT_RAW}, encrypt-method=${METHOD_RAW}, password=${KEY_RAW}${nl}"
        clash="${clash}  - name: SS-AES-128${nl}    type: ss${nl}    server: ${SERVER_IP}${nl}    port: ${PORT_RAW}${nl}    cipher: ${METHOD_RAW}${nl}    password: \"${esc_key}\"${nl}${nl}"
        info_txt="${info_txt}【SS-AES-128】传统协议${nl}  地址: ${SERVER_IP}${nl}  端口: ${PORT_RAW}${nl}  加密: ${METHOD_RAW}${nl}  密码: ${KEY_RAW}${nl}${nl}"
    fi

    (
        umask 077
        printf '%s' "$uris" | base64 | tr -d '\n' > "$sub_dir/subscribe.txt"
        printf '# Surge SS | %s | %s\n[Proxy]\n%s' "$now" "${SERVER_IP}" "${surge}" > "$sub_dir/surge.conf"
        printf '# Clash SS | %s\nproxies:\n%s' "$now" "${clash}" > "$sub_dir/clash.yaml"
        printf '═══ SS-Rust 节点 | %s | %s ═══\n\n%s\n【SS 链接】\n%s' "$now" "${SERVER_IP}" "${info_txt}" "${uris}" > "$sub_dir/info.txt"
    )
    chmod 600 "$sub_dir/subscribe.txt" "$sub_dir/surge.conf" "$sub_dir/clash.yaml" "$sub_dir/info.txt"
}

# ============ 显示结果 ============
show_result() {
    load_config || return
    echo ""
    echo -e "${CYAN}════════════════════════════════════════${NC}"
    echo -e "${CYAN}  🚀 Shadowsocks-Rust 安装完成${NC}"
    echo -e "${CYAN}════════════════════════════════════════${NC}"
    echo ""

    if [[ -n "$PORT_2022" ]]; then
        echo -e "${GREEN}【SS2022-AES-128】新协议${NC}"
        echo -e "  地址: ${SERVER_IP}"
        echo -e "  端口: ${YELLOW}${PORT_2022}${NC}"
        echo -e "  加密: ${METHOD_2022}"
        echo -e "  密码: ${YELLOW}${KEY_2022}${NC}"
        echo ""
    fi

    if [[ -n "$PORT_RAW" ]]; then
        echo -e "${GREEN}【SS-AES-128】传统协议${NC}"
        echo -e "  地址: ${SERVER_IP}"
        echo -e "  端口: ${YELLOW}${PORT_RAW}${NC}"
        echo -e "  加密: ${METHOD_RAW}"
        echo -e "  密码: ${YELLOW}${KEY_RAW}${NC}"
        echo ""
    fi

    echo -e "${CYAN}────────────────────────────────────────${NC}"
    echo -e "${GREEN}【Surge 格式】${NC}"
    [[ -n "$PORT_2022" ]] && echo "  SS2022-128 = ss, ${SERVER_IP}, ${PORT_2022}, encrypt-method=${METHOD_2022}, password=${KEY_2022}"
    [[ -n "$PORT_RAW" ]] && echo "  SS-AES-128 = ss, ${SERVER_IP}, ${PORT_RAW}, encrypt-method=${METHOD_RAW}, password=${KEY_RAW}"
    echo ""

    echo -e "${CYAN}────────────────────────────────────────${NC}"
    echo -e "${GREEN}【SS 链接】${NC}"
    [[ -n "${URI_2022:-}" ]] && echo "  ${URI_2022}"
    [[ -n "${URI_RAW:-}" ]] && echo "  ${URI_RAW}"
    echo ""

    echo -e "${CYAN}────────────────────────────────────────${NC}"
    echo -e "${GREEN}【文件】${NC}"
    echo "  配置: /etc/shadowsocks-rust/config.json"
    echo "  订阅: /etc/shadowsocks-rust/subscribe/"
    echo ""
    echo -e "${CYAN}【管理】${NC} 再次运行脚本进入管理菜单"
    echo -e "${CYAN}════════════════════════════════════════${NC}"
}

# ============ 查看配置 ============
show_config() {
    load_config || error "未安装"
    echo ""
    echo -e "${CYAN}  📋 当前配置 | 状态: $(service_status)${NC}"
    echo ""
    cat /etc/shadowsocks-rust/config.json
    echo ""
    [[ -f /etc/shadowsocks-rust/subscribe/info.txt ]] && cat /etc/shadowsocks-rust/subscribe/info.txt
}

# ============ 修改端口 ============
change_port() {
    load_config || error "未安装"
    echo ""
    [[ -n "$PORT_2022" ]] && echo -e "  1) SS2022-128 | 端口 ${PORT_2022}"
    [[ -n "$PORT_RAW" ]] && echo -e "  2) SS-AES-128 | 端口 ${PORT_RAW}"
    echo ""
    read -rp "节点编号: " pn
    read -rp "新端口: " new_port

    python3 - "$pn" "$new_port" <<'PY' || error "修改端口失败"
import json, os, sys
try:
    method = {'1': '2022-blake3-aes-128-gcm', '2': 'aes-128-gcm'}[sys.argv[1]]
    port = int(sys.argv[2])
except (KeyError, ValueError):
    raise SystemExit('节点编号或端口无效')
if not 1 <= port <= 65535:
    raise SystemExit('端口必须在 1-65535 之间')
cfg_path = '/etc/shadowsocks-rust/config.json'
with open(cfg_path, encoding='utf-8') as f:
    c = json.load(f)
server = next((s for s in c['servers'] if s['method'] == method), None)
if server is None:
    raise SystemExit('所选节点未安装')
if any(s is not server and s['server_port'] == port for s in c['servers']):
    raise SystemExit('端口已被另一个节点使用')
server['server_port'] = port
tmp_path = cfg_path + '.tmp'
fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, 'w', encoding='utf-8') as f:
    json.dump(c, f, indent=4)
os.chmod(tmp_path, 0o600)
os.replace(tmp_path, cfg_path)
PY
    service_action restart || error "ss-rust 服务重启失败"
    gen_subscribe
    info "端口已改为 ${new_port}"
}

# ============ 重置密钥 ============
reset_keys() {
    load_config || error "未安装"
    python3 - <<'PY' || error "重置密钥失败"
import base64, json, os
cfg_path = '/etc/shadowsocks-rust/config.json'
with open(cfg_path, encoding='utf-8') as f:
    c = json.load(f)
for s in c['servers']:
    s['password'] = base64.b64encode(os.urandom(16)).decode()
tmp_path = cfg_path + '.tmp'
fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, 'w', encoding='utf-8') as f:
    json.dump(c, f, indent=4)
os.chmod(tmp_path, 0o600)
os.replace(tmp_path, cfg_path)
PY
    service_action restart || error "ss-rust 服务重启失败"
    gen_subscribe
    info "密钥已重置"
    show_result
}

# ============ BBR 优化 (对齐 bbr-smart.sh) ============
bbr_available() {
    local avail
    avail=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null) || return 1
    case " $avail " in
        *" bbr "*) return 0 ;;
        *) return 1 ;;
    esac
}

qdisc_usable() {
    local probe_qdisc="$1" saved_qdisc
    case "$probe_qdisc" in
        fq) modprobe sch_fq >/dev/null 2>&1 || true ;;
        fq_codel) modprobe sch_fq_codel >/dev/null 2>&1 || true ;;
    esac
    saved_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null) || return 1
    if sysctl -w "net.core.default_qdisc=${probe_qdisc}" >/dev/null 2>&1; then
        if [[ "$saved_qdisc" != "$probe_qdisc" ]]; then
            sysctl -w "net.core.default_qdisc=${saved_qdisc}" >/dev/null 2>&1 || true
        fi
        return 0
    fi
    return 1
}

select_qdisc() {
    local orig_qdisc
    orig_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null) || return 1
    if qdisc_usable fq; then
        printf '%s\n' fq
        return 0
    fi
    if qdisc_usable fq_codel; then
        printf '%s\n' fq_codel
        return 0
    fi
    if [[ "$orig_qdisc" != "fq" && "$orig_qdisc" != "fq_codel" ]] && qdisc_usable "$orig_qdisc"; then
        printf '%s\n' "$orig_qdisc"
        return 0
    fi
    return 1
}

sysctl_key_present() {
    local sysctl_path
    sysctl_path=$(printf '%s' "$1" | tr '.' '/') || return 1
    [[ -e "/proc/sys/${sysctl_path}" ]]
}

setup_bbr() {
    echo ""
    echo -e "${CYAN}════════════════════════════════════════${NC}"
    echo -e "${CYAN}  ⚡ BBR Blast Smooth 智能调优${NC}"
    echo -e "${CYAN}════════════════════════════════════════${NC}"
    echo ""

    # 检测系统
    local os_id="unknown" os_name="Linux"
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        os_id=$(printf '%s' "${ID:-unknown}" | tr '[:upper:]' '[:lower:]')
        os_name="${ID:-Linux} ${VERSION_ID:-}"
    fi
    info "系统: $os_name"

    # 1. 探测内核 BBR 与排队规则（先确认可写，避免受限容器落盘半成品）
    modprobe tcp_bbr >/dev/null 2>&1 || true
    if ! bbr_available; then
        warn "当前内核不提供 BBR（tcp_bbr 不可用），跳过 BBR 配置"
        return 1
    fi

    local cur_cc chosen_qdisc
    cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || { warn "无法读取 tcp_congestion_control"; return 1; }
    if ! sysctl -w "net.ipv4.tcp_congestion_control=${cur_cc}" >/dev/null 2>&1; then
        warn "无法修改 net.ipv4.tcp_congestion_control（容器或宿主机权限受限），跳过 BBR"
        return 1
    fi

    chosen_qdisc=$(select_qdisc) || { warn "无法选择可写入的排队规则，跳过 BBR"; return 1; }
    if [[ "$chosen_qdisc" != "fq" ]]; then
        warn "当前内核不支持 fq（sch_fq 不可用），自动回退至: ${chosen_qdisc}"
    fi

    # 2. 基于 /proc/meminfo 计算内存分级（无需依赖 free 命令）
    local mem
    mem=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
    if [[ -z "$mem" || "$mem" -le 0 ]]; then
        warn "无法读取系统内存信息，跳过 BBR"
        return 1
    fi

    local buf_mb buf_bytes profile
    buf_mb=$(( mem / 8 ))
    [[ "$buf_mb" -lt 8 ]] && buf_mb=8
    [[ "$buf_mb" -gt 256 ]] && buf_mb=256
    buf_bytes=$(( buf_mb * 1024 * 1024 ))

    if [[ "$mem" -lt 512 ]]; then
        profile="micro"
    elif [[ "$mem" -lt 1024 ]]; then
        profile="small"
    elif [[ "$mem" -lt 2048 ]]; then
        profile="medium"
    elif [[ "$mem" -lt 4096 ]]; then
        profile="large"
    else
        profile="xlarge"
    fi
    info "内存: ${mem}MB | Profile: $profile | Buffer: ${buf_mb}MB | Qdisc: ${chosen_qdisc}"

    # 3. 备份现有 /etc/sysctl.conf
    if [[ -f /etc/sysctl.conf ]]; then
        local bak
        bak=$(mktemp /etc/sysctl.conf.bak.XXXXXX)
        cp /etc/sysctl.conf "$bak"
        info "已备份原内核参数至: $bak"
    fi

    # 4. 构造参数并过滤当前内核不存在的键（移除已废弃 tcp_fack 与易误伤多路由的 rp_filter=1）
    local block_tmp raw_lines line key val applied=0 failures=""
    block_tmp=$(mktemp)
    raw_lines=$(cat <<SYSCTL
net.core.default_qdisc=${chosen_qdisc}
net.ipv4.tcp_congestion_control=bbr
net.core.rmem_max=${buf_bytes}
net.core.wmem_max=${buf_bytes}
net.ipv4.tcp_rmem=4096 87380 ${buf_bytes}
net.ipv4.tcp_wmem=4096 65536 ${buf_bytes}
net.ipv4.tcp_fin_timeout=8
net.ipv4.tcp_tw_reuse=1
net.ipv4.tcp_window_scaling=1
net.ipv4.tcp_timestamps=1
net.ipv4.tcp_sack=1
net.ipv4.tcp_no_metrics_save=1
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_mtu_probing=1
SYSCTL
)

    {
        printf '\n# === BBR Blast Smooth v2.4 (Profile: %s) ===\n' "$profile"
        printf '# 系统: %s | 内存: %sMB | 缓冲: %sMB\n' "$os_name" "$mem" "$buf_mb"
        printf '# 生成时间: %s\n\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            key=${line%%=*}
            if sysctl_key_present "$key"; then
                printf '%s\n' "$line"
            fi
        done <<EOF
${raw_lines}
EOF
        printf '# === END BBR ===\n'
    } > "$block_tmp"

    sed -i '/# === BBR Blast/,/# === END BBR/d' /etc/sysctl.conf 2>/dev/null || true
    cat "$block_tmp" >> /etc/sysctl.conf

    # Debian 13+ 移除了 /etc/sysctl.d/99-sysctl.conf，同步写入独立 drop-in
    if { [[ "$os_id" == "debian" || "$os_id" == "ubuntu" ]]; } && [[ -d /etc/sysctl.d && ! -e /etc/sysctl.d/99-sysctl.conf ]]; then
        cp "$block_tmp" /etc/sysctl.d/99-bbr-smart.conf
        chmod 644 /etc/sysctl.d/99-bbr-smart.conf
    fi

    # 5. 逐条应用本脚本参数，不受无关存量 sysctl.d 错误影响
    while IFS= read -r line; do
        case "$line" in
            ''|'#'*) continue ;;
            *=*) ;;
            *) continue ;;
        esac
        key=${line%%=*}
        val=${line#*=}
        if sysctl -w "${key}=${val}" >/dev/null 2>&1; then
            applied=$((applied + 1))
        else
            failures="${failures:+${failures} }${key}"
        fi
    done < "$block_tmp"
    rm -f -- "$block_tmp"

    if [[ -n "$failures" ]]; then
        warn "以下内核参数写入失败: ${failures}"
    fi

    # 6. 持久化内核模块与 Alpine OpenRC boot 服务
    mkdir -p /etc/modules-load.d
    {
        printf '%s\n' tcp_bbr
        if [[ "$chosen_qdisc" == "fq" ]]; then
            printf '%s\n' sch_fq
        elif [[ "$chosen_qdisc" == "fq_codel" ]]; then
            printf '%s\n' sch_fq_codel
        fi
    } > /etc/modules-load.d/bbr.conf

    if [[ -f /etc/alpine-release ]] && command -v rc-update &>/dev/null; then
        rc-update add modules boot >/dev/null 2>&1 || warn "无法注册 OpenRC modules 开机服务"
        rc-update add sysctl boot >/dev/null 2>&1 || warn "无法注册 OpenRC sysctl 开机服务"
    fi

    # 7. 验证实际生效状态
    local cc qd
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    qd=$(sysctl -n net.core.default_qdisc 2>/dev/null || true)
    if [[ "$cc" == "bbr" && "$qd" == "$chosen_qdisc" && "$applied" -gt 0 ]]; then
        info "BBR 启用成功 ✓ (congestion=${cc}, qdisc=${qd})"
        return 0
    else
        warn "BBR 未完全生效 (congestion=${cc}, qdisc=${qd})，请检查内核或宿主机权限"
        return 1
    fi
}

# ============ 卸载 ============
uninstall() {
    warn "卸载 shadowsocks-rust..."
    get_service_manager
    service_action stop 2>/dev/null || true
    if [[ "$INIT" == "openrc" ]]; then
        rc-update del ss-rust default 2>/dev/null || true
        rm -f /etc/init.d/ss-rust /var/log/ss-rust.log /run/ss-rust.pid
    else
        systemctl disable ss-rust 2>/dev/null || true
        rm -f /etc/systemd/system/ss-rust.service
        systemctl daemon-reload
    fi
    rm -f /usr/local/bin/ssserver /usr/local/bin/sslocal /usr/local/bin/ssurl
    rm -rf /etc/shadowsocks-rust
    info "卸载完成"
}

# ============ 安装流程 ============
do_install() {
    get_pkg_manager
    install_deps
    sync_time
    install_ssrust || error "shadowsocks-rust 安装失败"
    select_and_configure
    setup_service
    gen_subscribe
    show_result
    echo ""
    read -rp "是否开启 BBR 加速? [Y/n]: " bbr_choice
    bbr_choice=${bbr_choice:-Y}
    if [[ "$bbr_choice" =~ ^[Yy]$ ]]; then
        setup_bbr || true
    fi
}

# ============ 管理菜单 ============
show_menu() {
    echo ""
    echo -e "${CYAN}════════════════════════════════════════${NC}"
    echo -e "${CYAN}  🚀 SS-Rust 管理面板${NC}"
    echo -e "${CYAN}════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${GREEN}1.${NC} 重新安装 (选择节点类型)"
    echo -e "  ${GREEN}2.${NC} 查看配置 + 节点信息"
    echo -e "  ${GREEN}3.${NC} 修改端口"
    echo -e "  ${GREEN}4.${NC} 重置密钥"
    echo -e "  ${GREEN}5.${NC} 启动服务"
    echo -e "  ${GREEN}6.${NC} 停止服务"
    echo -e "  ${GREEN}7.${NC} 重启服务"
    echo -e "  ${GREEN}8.${NC} 查看日志"
    echo -e "  ${RED}9.${NC} 卸载"
    echo -e "  ${GREEN}10.${NC} ⚡ BBR 加速优化"
    echo -e "  ${YELLOW}0.${NC} 退出"
    echo ""
    read -rp "请选择 [0-10]: " choice

    case "$choice" in
        1) do_install ;;
        2) show_config ;;
        3) change_port ;;
        4) reset_keys ;;
        5) service_action start && info "已启动" ;;
        6) service_action stop && info "已停止" ;;
        7) service_action restart && info "已重启" ;;
        8) service_logs ;;
        9) uninstall ;;
        10) setup_bbr ;;
        0) exit 0 ;;
        *) warn "无效选择" ;;
    esac
}

# ============ 主入口 ============
main() {
    case "${1:-}" in
        -h|--help|help)
            echo "用法: sh ss-rust.sh [install|uninstall|show|restart|start|stop|logs|reset|bbr]"
            echo "支持 systemd Linux 和 Alpine Linux (OpenRC + musl)；安装和管理需要 root。"
            return 0
            ;;
    esac
    check_root
    case "${1:-}" in
        install)            do_install ;;
        uninstall|remove)   uninstall ;;
        show|config|info)   show_config ;;
        restart)            service_action restart && info "已重启" ;;
        start)              service_action start && info "已启动" ;;
        stop)               service_action stop && info "已停止" ;;
        log|logs)           service_logs ;;
        reset)              reset_keys ;;
        bbr)                setup_bbr ;;
        *)
            if [[ -f /etc/shadowsocks-rust/config.json ]]; then
                show_menu
            else
                do_install
            fi
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
