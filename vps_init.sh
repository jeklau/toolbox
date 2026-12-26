#!/bin/bash

# ==============================================================================
# VPS 通用初始化脚本 (适用于 Debian & Ubuntu LTS)
# 版本: 7.9.16 (BBR 参数深度优化版)
# ------------------------------------------------------------------------------
# 改进日志 (v7.9.16):
# - [优化] configure_bbr: 引入 tcp_tw_reuse, tcp_slow_start_after_idle 等关键参数
# - [优化] configure_bbr: 补全 TCP 读写缓冲区配置，提升高带宽下的吞吐性能
# ==============================================================================
set -Eeuo pipefail

# --- 默认配置 ---
TIMEZONE=$(timedatectl show --property=Timezone --value 2>/dev/null || echo "UTC")
SWAP_SIZE_MB="auto"
INSTALL_PACKAGES=(sudo wget zip vim curl)
PRIMARY_DNS_V4="1.1.1.1"
SECONDARY_DNS_V4="8.8.8.8"
PRIMARY_DNS_V6="2606:4700:4700::1111"
SECONDARY_DNS_V6="2001:4860:4860::8888"
NEW_HOSTNAME=""
BBR_MODE="default"
ENABLE_FAIL2BAN=true
FAIL2BAN_EXTRA_PORT=""
SKIP_UPGRADE=false
# --- SSH 相关配置 ---
NEW_SSH_PORT=""
NEW_SSH_PASSWORD="${VPS_INIT_SSH_PASSWORD:-}"
NEW_SSH_PASSWORD_FILE=""
CLI_PASSWORD_USED=false

# --- 颜色和全局变量 ---
readonly GREEN='\033[0;32m' RED='\033[0;31m' YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m' CYAN='\033[0;36m' NC='\033[0m'

non_interactive=false
spinner_pid=0
LOG_FILE=""
VERIFICATION_PASSED=0
VERIFICATION_FAILED=0
VERIFICATION_WARNINGS=0

# ==============================================================================
# --- 核心辅助函数 ---
# ==============================================================================

log() {
    echo -e "$1"
}

handle_error() {
    local exit_code=$? line_number=$1
    # [FIX] 增加 2>/dev/null || true 确保 tput 失败时不会再次触发错误
    command -v tput >/dev/null 2>&1 && tput cnorm 2>/dev/null || true
    local error_message="\n${RED}[ERROR] 脚本在第 ${line_number} 行失败 (退出码: ${exit_code})${NC}"
    echo -e "$error_message"
    [[ -n "$LOG_FILE" ]] && echo "[ERROR] Script failed at line ${line_number} (exit code: ${exit_code})" >> "$LOG_FILE"
    [[ $spinner_pid -ne 0 ]] && kill "$spinner_pid" 2>/dev/null
    exit "$exit_code"
}

start_spinner() {
    # 如果 tput 不可用或非 TTY，则不显示 spinner
    if ! command -v tput >/dev/null 2>&1 || [[ ! -t 1 ]]; then
        echo -e "${CYAN}${1:-}${NC}"
        return
    fi
    echo -n -e "${CYAN}${1:-}${NC}"
    ( while :; do for c in '/' '-' '\' '|'; do echo -ne "\b$c"; sleep 0.1; done; done ) &
    spinner_pid=$!
    # [FIX] 增加 2>/dev/null || true 防止 'tput civis' 失败时终止脚本
    tput civis 2>/dev/null || true
}

stop_spinner() {
    if [[ $spinner_pid -ne 0 ]]; then
        kill "$spinner_pid" 2>/dev/null
        wait "$spinner_pid" 2>/dev/null || true
        spinner_pid=0
    fi
    # [FIX] 增加 2>/dev/null || true
    if command -v tput >/dev/null 2>&1 && [[ -t 1 ]]; then
        tput cnorm 2>/dev/null || true
        echo -e "\b${GREEN}✔${NC}"
    else
        echo -e "${GREEN}✔${NC}"
    fi
}

show_progress() {
    local current=$1 total=$2 width=40
    local percent=$((current * 100 / total))
    local filled=$((current * width / total))
    local empty=$((width - filled))
    printf "\r["
    printf "%*s" "$filled" "" | tr ' ' '='
    printf "%*s" "$empty" "" | tr ' ' '-'
    printf "] %d%%" "$percent"
}

is_valid_ipv4() {
    local ip="$1" octet
    local -a octets
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS='.' read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        (( 10#$octet >= 0 && 10#$octet <= 255 )) || return 1
    done
    return 0
}

is_valid_ipv6() {
    local ip="$1"
    [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" == *:* && "$ip" != *:::* ]]
}

is_valid_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

get_public_ipv4() {
    local ip
    for cmd in "curl -fs -4 --max-time 5" "wget -qO- -4 --timeout=5"; do
        for url in "https://api.ipify.org" "https://ip.sb"; do
            # shellcheck disable=SC2086
            ip=$($cmd "$url" 2>/dev/null | tr -d '[:space:]') || continue
            if is_valid_ipv4 "$ip"; then
                echo "$ip"
                return 0
            fi
        done
    done
    return 1
}

has_ipv6() {
    if ip -6 route show default 2>/dev/null | grep -q 'default' || ip -6 addr show 2>/dev/null | grep -q 'inet6.*scope global'; then
        return 0
    fi
    if command -v ping &>/dev/null; then
        ping -6 -c 1 -W 3 dns.google >/dev/null 2>&1 && return 0
    fi
    if command -v curl &>/dev/null; then
        curl -6 -s --head --max-time 5 "https://[2606:4700:4700::1111]/" >/dev/null 2>&1 && return 0
    fi
    return 1
}

check_disk_space() {
    local required_mb="$1" available_mb
    available_mb=$(df -BM / | awk 'NR==2 {gsub(/M/,"",$4); print $4}' || echo 0)
    [[ "$available_mb" -eq 0 ]] && { log "${RED}[ERROR] 无法获取可用磁盘空间信息。${NC}"; return 1; }
    if [[ "$available_mb" -lt "$required_mb" ]]; then
        log "${RED}[ERROR] 磁盘空间不足: 需要${required_mb}MB，可用${available_mb}MB${NC}"
        return 1
    fi
}

is_container() {
    case "$(systemd-detect-virt --container 2>/dev/null)" in
        docker|lxc|openvz|containerd|podman) return 0 ;;
    esac
    [[ -f /.dockerenv ]] || [[ -f /run/.containerenv ]] ||
    grep -q 'container=lxc\|container=docker' /proc/1/environ 2>/dev/null
}

compare_version() {
    printf '%s\n' "$@" | sort -V | head -n1
}

is_kernel_version_ge() {
    local required="$1" current
    current=$(uname -r | grep -oP '^\d+\.\d+' || echo "0.0")
    [[ "$(compare_version "$current" "$required")" = "$required" ]]
}

verify_privileges() {
    local checks=0
    [[ $EUID -eq 0 ]] && ((checks += 1))
    [[ -w /etc/passwd ]] && ((checks += 1))
    [[ $EUID -eq 0 ]] || groups | grep -qE '\b(sudo|wheel|admin)\b' && ((checks += 1))
    if [[ $checks -lt 2 ]]; then
        log "${RED}[ERROR] 权限不足，需要root权限或完整sudo权限${NC}"
        return 1
    fi
    return 0
}

# ==============================================================================
# --- 改进的验证函数 ---
# ==============================================================================

record_verification() {
    local component="$1" status="$2" message="$3"
    case "$status" in
        "PASS") log "    ${GREEN}✓${NC} ${component}: ${message}"; ((VERIFICATION_PASSED += 1)) ;;
        "WARN") log "    ${YELLOW}⚠${NC} ${component}: ${message}"; ((VERIFICATION_WARNINGS += 1)) ;;
        "FAIL") log "    ${RED}✗${NC} ${component}: ${message}"; ((VERIFICATION_FAILED += 1)) ;;
    esac
}

verify_config() {
    local component="$1" expected="$2" actual="$3"
    if [[ "$actual" = "$expected" ]]; then
        record_verification "$component" "PASS" "已设置为 '${actual}'"
    else
        record_verification "$component" "FAIL" "期望 '${expected}'，实际 '${actual}'"
    fi
}

verify_bbr() {
    local current_cc current_qdisc
    current_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "N/A")
    current_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "N/A")
    if [[ "$BBR_MODE" = "none" ]]; then
        [[ "$current_cc" != "bbr" ]] && record_verification "BBR" "PASS" "已禁用" || record_verification "BBR" "WARN" "可能需要重启生效 (当前: ${current_cc})"
    elif [[ "$current_cc" = "bbr" && "$current_qdisc" = "fq" ]]; then
        record_verification "BBR" "PASS" "已启用 (${BBR_MODE}模式)"
    else
        record_verification "BBR" "FAIL" "配置异常: ${current_cc}/${current_qdisc}"
    fi
}

verify_swap() {
    local current_swap_mb
    current_swap_mb=$(awk '/SwapTotal/ {print int($2/1024 + 0.5)}' /proc/meminfo)
    if [[ "$SWAP_SIZE_MB" = "0" ]]; then
        [[ $current_swap_mb -eq 0 ]] && record_verification "Swap" "PASS" "已禁用" || record_verification "Swap" "FAIL" "期望禁用但仍有${current_swap_mb}MB"
    else
        [[ $current_swap_mb -gt 0 ]] && record_verification "Swap" "PASS" "${current_swap_mb}MB" || record_verification "Swap" "FAIL" "未配置"
    fi
}

verify_dns() {
    local status="FAIL" message="" dns_servers=""
    
    if (systemctl is-active --quiet cloud-init 2>/dev/null || [[ -d /etc/cloud ]]); then
        status="WARN"
        message="云环境可能覆盖; "
    fi
    
    if (systemctl is-active --quiet systemd-resolved 2>/dev/null); then
        local conf_file="/etc/systemd/resolved.conf.d/99-custom-dns.conf"
        if [[ -f "$conf_file" ]]; then
            dns_servers=$(grep -E "^\s*DNS=" "$conf_file" | sed -e 's/DNS=//' -e 's/^\s*//' -e 's/\s*$//')
        fi
        message+="systemd-resolved: "
    else
        local conf_file="/etc/resolv.conf"
        if [[ -f "$conf_file" ]]; then
            dns_servers=$(grep -E "^\s*nameserver" "$conf_file" | awk '{print $2}' | paste -sd ' ' -)
        fi
        message+="resolv.conf: "
    fi
    
    if [[ -n "$dns_servers" ]]; then
        [[ "$status" != "WARN" ]] && status="PASS"
        message+="${dns_servers}"
    else
        status="FAIL"
        message+="配置缺失"
    fi
    
    record_verification "DNS" "$status" "$message"
}

verify_time_sync() {
    if (timedatectl status 2>/dev/null | grep -q 'NTP service: active'); then
        record_verification "时间同步" "PASS" "systemd-timesyncd (NTP) 已激活"
    elif (systemctl is-active --quiet systemd-timesyncd 2>/dev/null); then
        record_verification "时间同步" "PASS" "systemd-timesyncd 服务运行中"
    # [FIX] chrony/ntp 是警告，因为用户不想用它们
    elif (systemctl is-active --quiet chrony 2>/dev/null || systemctl is-active --quiet ntp 2>/dev/null); then
        record_verification "时间同步" "WARN" "正在使用第三方NTP (chrony/ntp)"
    else
        record_verification "时间同步" "FAIL" "NTP服务未运行"
    fi
}

run_verification() {
    log "\n${YELLOW}=============== 配置验证 ===============${NC}"
    VERIFICATION_PASSED=0 VERIFICATION_FAILED=0 VERIFICATION_WARNINGS=0
    # 验证时临时关闭 set -e
    set +e
    [[ -n "$NEW_HOSTNAME" ]] && verify_config "主机名" "$NEW_HOSTNAME" "$(hostname)"
    verify_config "时区" "$TIMEZONE" "$(timedatectl show --property=Timezone --value 2>/dev/null || echo 'N/A')"
    verify_time_sync
    verify_bbr
    verify_swap
    verify_dns
    local installed=0 total=0 pkg
    for pkg in "${INSTALL_PACKAGES[@]}"; do ((total += 1)); dpkg -l "$pkg" >/dev/null 2>&1 && ((installed += 1)); done
    [[ $installed -eq $total ]] && record_verification "软件包" "PASS" "全部已安装 ($installed/$total)" || record_verification "软件包" "FAIL" "部分缺失 ($installed/$total)"
    if [[ -n "$NEW_SSH_PORT" ]]; then
        local current_port=""
        if [[ -f /etc/ssh/sshd_config.d/00-vps-init-port.conf ]]; then
            current_port=$(grep -oP '^\s*Port\s+\K\d+' /etc/ssh/sshd_config.d/00-vps-init-port.conf | head -n1)
        fi
        if [[ -z "$current_port" ]]; then
            current_port=$(grep -oP '^\s*Port\s+\K\d+' /etc/ssh/sshd_config | head -n1)
        fi
        [[ -z "$current_port" ]] && current_port="22"
        verify_config "SSH端口" "$NEW_SSH_PORT" "$current_port"
    fi
    if [[ "$ENABLE_FAIL2BAN" = true ]]; then
        if (systemctl is-active --quiet fail2ban 2>/dev/null); then
            record_verification "Fail2ban" "PASS" "运行正常"
        else
            record_verification "Fail2ban" "FAIL" "服务异常"
        fi
    fi
    # 恢复 set -e
    set -e
    log "\n${BLUE}验证结果: ${GREEN}通过 ${VERIFICATION_PASSED}${NC}, ${YELLOW}警告 ${VERIFICATION_WARNINGS}${NC}, ${RED}失败 ${VERIFICATION_FAILED}${NC}"
}

# ==============================================================================
# --- 参数解析 ---
# ==============================================================================

usage() {
    cat << EOF
${YELLOW}用法: $0 [选项]${NC}
${BLUE}核心选项:${NC}
  --hostname <name>           设置主机名
  --timezone <tz>             设置时区
  --swap <size_mb>            设置Swap大小，'auto'/'0'
  --ip-dns <'主 备'>           设置IPv4 DNS
  --ip6-dns <'主 备'>          设置IPv6 DNS
${BLUE}BBR选项:${NC}
  --bbr                       启用默认BBR (默认)
  --bbr-optimized             启用优化BBR (高配置)
  --no-bbr                    禁用BBR
${BLUE}安全选项:${NC}
  --fail2ban [port]           启用Fail2ban
  --no-fail2ban               禁用Fail2ban
  --ssh-port <port>           设置SSH端口
  --ssh-password-file <path>  从权限为 0600 的文件读取 root 密码（推荐）
  --ssh-password <pass>       设置root密码（不推荐：会暴露在 shell 历史与进程列表；亦可用环境变量 VPS_INIT_SSH_PASSWORD）
${BLUE}其他:${NC}
  --no-upgrade                跳过系统 full-upgrade 与 autoremove
  -h, --help                  显示帮助
  --non-interactive           非交互模式
${GREEN}示例: $0 --bbr-optimized --ssh-port 2222${NC}
EOF
    exit 0
}

require_arg_value() {
    local opt="$1" argc="$2"
    if [[ "$argc" -lt 2 ]]; then
        echo -e "${RED}错误: 选项 ${opt} 缺少参数值${NC}" >&2
        exit 2
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) usage ;;
            --hostname) require_arg_value "$1" $#; NEW_HOSTNAME="$2"; shift 2 ;;
            --timezone) require_arg_value "$1" $#; TIMEZONE="$2"; shift 2 ;;
            --swap)
                require_arg_value "$1" $#
                if [[ "$2" != "auto" && ! "$2" =~ ^[0-9]+$ ]]; then
                    echo -e "${RED}错误: --swap 参数必须为 'auto' 或非负整数（MB）: $2${NC}" >&2
                    exit 2
                fi
                SWAP_SIZE_MB="$2"; shift 2 ;;
            --ip-dns)
                require_arg_value "$1" $#
                read -r PRIMARY_DNS_V4 SECONDARY_DNS_V4 <<< "$2"
                if ! is_valid_ipv4 "${PRIMARY_DNS_V4:-}" || ! is_valid_ipv4 "${SECONDARY_DNS_V4:-}"; then
                    echo -e "${RED}错误: --ip-dns 需要两个合法的 IPv4 地址（例如 '1.1.1.1 8.8.8.8'）${NC}" >&2
                    exit 2
                fi
                shift 2 ;;
            --ip6-dns)
                require_arg_value "$1" $#
                read -r PRIMARY_DNS_V6 SECONDARY_DNS_V6 <<< "$2"
                if ! is_valid_ipv6 "${PRIMARY_DNS_V6:-}" || ! is_valid_ipv6 "${SECONDARY_DNS_V6:-}"; then
                    echo -e "${RED}错误: --ip6-dns 需要两个合法的 IPv6 地址${NC}" >&2
                    exit 2
                fi
                shift 2 ;;
            --bbr) BBR_MODE="default"; shift ;;
            --bbr-optimized) BBR_MODE="optimized"; shift ;;
            --no-bbr) BBR_MODE="none"; shift ;;
            --fail2ban)
                ENABLE_FAIL2BAN=true
                if [[ -n "${2:-}" && ! "$2" =~ ^- ]]; then
                    if ! is_valid_port "$2"; then
                        echo -e "${RED}错误: --fail2ban 额外端口无效: $2${NC}" >&2
                        exit 2
                    fi
                    FAIL2BAN_EXTRA_PORT="$2"; shift
                fi
                shift ;;
            --no-fail2ban) ENABLE_FAIL2BAN=false; shift ;;
            --ssh-port)
                require_arg_value "$1" $#
                if ! is_valid_port "$2"; then
                    echo -e "${RED}错误: --ssh-port 必须为 1-65535 的整数: $2${NC}" >&2
                    exit 2
                fi
                NEW_SSH_PORT="$2"; shift 2 ;;
            --ssh-password-file)
                require_arg_value "$1" $#
                NEW_SSH_PASSWORD_FILE="$2"; shift 2 ;;
            --ssh-password)
                require_arg_value "$1" $#
                NEW_SSH_PASSWORD="$2"
                CLI_PASSWORD_USED=true
                shift 2 ;;
            --no-upgrade) SKIP_UPGRADE=true; shift ;;
            --non-interactive) non_interactive=true; shift ;;
            *) echo -e "${RED}未知选项: $1${NC}" >&2; usage ;;
        esac
    done
}

# ==============================================================================
# --- 功能函数 ---
# ==============================================================================

pre_flight_checks() {
    log "${BLUE}[INFO] 系统预检查...${NC}"
    verify_privileges || exit 1
    if is_container; then
        log "${YELLOW}[WARN] 容器环境，某些功能可能受限${NC}"
        [[ "$non_interactive" = false ]] && { read -p "继续? [y/N] " -r < /dev/tty; [[ ! "$REPLY" =~ ^[Yy]$ ]] && exit 0; }
    fi
    [[ ! -f /etc/os-release ]] && { log "${RED}错误: 系统信息缺失${NC}"; exit 1; }
    source /etc/os-release
    local supported=false
    [[ "$ID" = "debian" && "$VERSION_ID" =~ ^(10|11|12|13)$ ]] && supported=true
    [[ "$ID" = "ubuntu" && "$VERSION_ID" =~ ^(20\.04|22\.04|24\.04)$ ]] && supported=true
    if [[ "$supported" = "false" ]]; then
        log "${YELLOW}[WARN] 系统: ${PRETTY_NAME} (建议使用Debian 10-13或Ubuntu 20.04-24.04)${NC}"
        [[ "$non_interactive" = false ]] && { read -p "继续? [y/N] " -r < /dev/tty; [[ ! "$REPLY" =~ ^[Yy]$ ]] && exit 0; }
    fi
    log "${GREEN}✅ 系统: ${PRETTY_NAME}${NC}"
}

install_packages() {
    log "\n${YELLOW}=============== 1. 软件包安装 ===============${NC}"
    start_spinner "更新软件包列表... "
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >> "$LOG_FILE" 2>&1
    stop_spinner
    start_spinner "安装基础软件包... "
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${INSTALL_PACKAGES[@]}" >> "$LOG_FILE" 2>&1
    stop_spinner
    if command -v vim &>/dev/null; then
        cat > /etc/vim/vimrc.local << 'EOF'
syntax on
set nocompatible
set backspace=indent,eol,start
set ruler
set showcmd
set hlsearch
set incsearch
set autoindent
set tabstop=4
set shiftwidth=4
set expandtab
set encoding=utf-8
set mouse=a
set nobackup
set noswapfile
EOF
        [[ -d /root ]] && ! grep -q "source /etc/vim/vimrc.local" /root/.vimrc 2>/dev/null && echo "source /etc/vim/vimrc.local" >> /root/.vimrc
    fi
    log "${GREEN}✅ 软件包安装完成${NC}"
}

configure_hostname() {
    log "\n${YELLOW}=============== 2. 主机名配置 ===============${NC}"
    local current_hostname
    current_hostname=$(hostname)
    log "${BLUE}当前主机名: ${current_hostname}${NC}"
    local final_hostname="$current_hostname"
    if [[ -n "$NEW_HOSTNAME" ]]; then
        if [[ "$NEW_HOSTNAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]; then
            hostnamectl set-hostname "$NEW_HOSTNAME" >> "$LOG_FILE" 2>&1
            final_hostname="$NEW_HOSTNAME"
            log "${GREEN}✅ 主机名设为: ${NEW_HOSTNAME}${NC}"
        else
            log "${RED}[ERROR] 主机名格式错误${NC}"
            NEW_HOSTNAME=""
        fi
    
    # [FIX] 修复非交互模式下的逻辑漏洞（兼容纯 IPv6/离线主机，不因获取失败触发 set -e）
    elif [[ "$non_interactive" = true ]]; then
        local auto_ip
        auto_ip=$(get_public_ipv4 || true)
        
        if [[ -n "$auto_ip" ]]; then 
            final_hostname=$(echo "$auto_ip" | tr '.' '-')
            hostnamectl set-hostname "$final_hostname" >> "$LOG_FILE" 2>&1
            NEW_HOSTNAME="$final_hostname"
            log "${GREEN}✅ 自动设置主机名: ${final_hostname}${NC}"
        else
            log "${YELLOW}[WARN] 无法自动获取公网IP，跳过自动设置主机名。${NC}"
        fi
    elif [[ "$non_interactive" = false ]]; then
        read -p "修改主机名? [y/N] " -r < /dev/tty
        if [[ "$REPLY" =~ ^[Yy]$ ]]; then
            read -r -p "输入新主机名: " new_name < /dev/tty
            if [[ -n "$new_name" && "$new_name" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]]; then
                hostnamectl set-hostname "$new_name" >> "$LOG_FILE" 2>&1
                final_hostname="$new_name"
                NEW_HOSTNAME="$new_name"
            fi
        fi
    fi
    if [[ "$final_hostname" != "$current_hostname" ]]; then
        if grep -q "^127\.0\.1\.1" /etc/hosts; then
            sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t${final_hostname}/" /etc/hosts
        else
            echo -e "127.0.1.1\t${final_hostname}" >> /etc/hosts
        fi
    fi
}

configure_timezone() {
    log "\n${YELLOW}=============== 3. 时区配置 ===============${NC}"
    timedatectl set-timezone "$TIMEZONE" >> "$LOG_FILE" 2>&1
    log "${GREEN}✅ 时区: ${TIMEZONE}${NC}"
}

# [修改 v7.9.14] 严格按照 "仅 systemd-timesyncd" 逻辑
configure_time_sync() {
    log "\n${YELLOW}=============== 4. 时间同步配置 ===============${NC}"
    
    # 1. 检查 'chrony' 或 'ntp' (如果已安装, 尊重用户)
    if (systemctl is-active --quiet chrony 2>/dev/null || \
       systemctl is-active --quiet ntp 2>/dev/null || \
       systemctl is-active --quiet ntpd 2>/dev/null); then
        log "${YELLOW}[WARN] 检测到已有的NTP服务 (chrony/ntp) 正在运行，跳过。${NC}"
        log "${YELLOW}       (脚本被配置为仅使用 systemd-timesyncd)${NC}"
        return
    fi

    if ! command -v timedatectl >/dev/null 2>&1; then
        log "${RED}[ERROR] 未找到 timedatectl 命令, 无法配置 systemd-timesyncd。${NC}"
        return
    fi

    local timesyncd_enabled=false
    
    # 2. 尝试启用 (如果服务已存在)
    if systemctl cat systemd-timesyncd >/dev/null 2>&1; then
        start_spinner "启用 systemd-timesyncd (NTP)... "
        systemctl unmask systemd-timesyncd >> "$LOG_FILE" 2>&1 || true
        
        if timedatectl set-ntp true >> "$LOG_FILE" 2>&1; then
            timesyncd_enabled=true
        else
            systemctl enable --now systemd-timesyncd >> "$LOG_FILE" 2>&1 || true
        fi
        stop_spinner
    fi
    
    # 3. 检查是否成功，如果不成功 (或服务不存在)，则尝试安装
    if [ "$timesyncd_enabled" = false ] && ! (systemctl is-active --quiet systemd-timesyncd 2>/dev/null); then
        log "${YELLOW}[WARN] systemd-timesyncd 未运行或不存在，尝试安装...${NC}"
        start_spinner "安装 systemd-timesyncd... "
        # 确保 apt-get update 运行过
        DEBIAN_FRONTEND=noninteractive apt-get update -qq >> "$LOG_FILE" 2>&1
        DEBIAN_FRONTEND=noninteractive apt-get install -y systemd-timesyncd >> "$LOG_FILE" 2>&1
        stop_spinner

        # 4. 安装后再次尝试启用
        start_spinner "再次尝试启用 systemd-timesyncd... "
        systemctl unmask systemd-timesyncd >> "$LOG_FILE" 2>&1 || true
        if timedatectl set-ntp true >> "$LOG_FILE" 2>&1; then
             : # 成功
        else
            systemctl enable --now systemd-timesyncd >> "$LOG_FILE" 2>&1 || true
        fi
        stop_spinner
    fi
    
    # 5. 最终验证
    if (timedatectl status 2>/dev/null | grep -q 'NTP service: active'); then
        log "${GREEN}✅ systemd-timesyncd (NTP) 已启用并激活。${NC}"
    elif (systemctl is-active --quiet systemd-timesyncd 2>/dev/null); then
        log "${GREEN}✅ systemd-timesyncd (NTP) 服务正在运行。${NC}"
    else
        log "${RED}[ERROR] 尝试启用 'systemd-timesyncd' 失败！${NC}"
        log "${RED}       (脚本被配置为不回退到 chrony)${NC}"
    fi
}

# ==============================================================================
# --- 重点修改区域：configure_bbr ---
# ==============================================================================
configure_bbr() {
    log "\n${YELLOW}=============== 5. BBR配置 (优化版) ===============${NC}"
    local config_file="/etc/sysctl.d/99-bbr.conf"
    
    if [[ "$BBR_MODE" = "none" ]]; then
        log "${BLUE}[INFO] 跳过BBR配置${NC}"
        rm -f "$config_file"
        sysctl -p >> "$LOG_FILE" 2>&1 || true
        return
    fi
    
    if ! is_kernel_version_ge "4.9"; then
        log "${RED}[ERROR] 内核版本过低 ($(uname -r))，需要4.9+${NC}"
        return 1
    fi
    
    local mem_mb
    mem_mb=$(free -m | awk '/^Mem:/{print $2}')
    log "${BLUE}检测到内存: ${mem_mb}MB${NC}"
    
    case "$BBR_MODE" in
        "optimized")
            log "${BLUE}配置优化BBR (高性能参数)...${NC}"
            
            if [[ $mem_mb -lt 1024 ]]; then
                log "${YELLOW}[WARN] 内存较低，建议使用默认BBR模式${NC}"
            fi
            
            # 动态计算参数 (根据内存分级)
            local rmem_wmem somaxconn
            if [[ $mem_mb -ge 4096 ]]; then
                # 4GB+ 内存
                rmem_wmem=67108864  # 64MB
                somaxconn=65535
            elif [[ $mem_mb -ge 1024 ]]; then
                # 1GB-4GB 内存
                rmem_wmem=33554432  # 32MB
                somaxconn=32768
            else
                # <1GB 内存
                rmem_wmem=16777216  # 16MB
                somaxconn=16384
            fi
            
            cat > "$config_file" << EOF
# --- BBR 核心 ---
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# --- 缓冲区优化 (配合 TCP 读写) ---
net.core.rmem_max = ${rmem_wmem}
net.core.wmem_max = ${rmem_wmem}
net.ipv4.tcp_rmem = 4096 87380 ${rmem_wmem}
net.ipv4.tcp_wmem = 4096 65536 ${rmem_wmem}

# --- 连接队列与积压 ---
net.core.somaxconn = ${somaxconn}
net.ipv4.tcp_max_syn_backlog = ${somaxconn}
net.core.netdev_max_backlog = ${somaxconn}

# --- 连接复用与超时 (关键优化) ---
net.ipv4.tcp_fin_timeout = 30
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.ip_local_port_range = 10000 65535

# --- 保活探测 ---
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_keepalive_probes = 5

# --- 其他 ---
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_mtu_probing = 1
EOF
            ;;
        *)
            log "${BLUE}配置标准BBR...${NC}"
            cat > "$config_file" << EOF
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
            ;;
    esac
    
    sysctl -p "$config_file" >> "$LOG_FILE" 2>&1
    log "${GREEN}✅ BBR配置完成${NC}"
}

configure_swap() {
    log "\n${YELLOW}=============== 6. Swap配置 ===============${NC}"
    [[ "$SWAP_SIZE_MB" = "0" ]] && { log "${BLUE}Swap已禁用${NC}"; return; }
    local swap_mb
    if [[ "$SWAP_SIZE_MB" = "auto" ]]; then
        local mem_mb
        mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
        if [[ $mem_mb -lt 1024 ]]; then swap_mb=$mem_mb
        elif [[ $mem_mb -lt 4096 ]]; then swap_mb=2048
        else swap_mb=4096; fi
        log "${BLUE}自动设置Swap: ${swap_mb}MB${NC}"
    else
        if [[ ! "$SWAP_SIZE_MB" =~ ^[0-9]+$ ]]; then
            log "${RED}[ERROR] 无效的 Swap 大小: ${SWAP_SIZE_MB}${NC}"
            return 1
        fi
        swap_mb="$SWAP_SIZE_MB"
    fi
    check_disk_space $((swap_mb + 100)) || return 1
    local swap_file="/swapfile"
    if [[ -f "$swap_file" ]]; then
        local current_size_mb
        current_size_mb=$(($(stat -c %s "$swap_file" 2>/dev/null || echo 0) / 1024 / 1024))
        if [[ "$current_size_mb" -eq "$swap_mb" ]]; then
            chmod 600 "$swap_file"
            if ! grep -Fq "$swap_file" /proc/swaps 2>/dev/null; then
                swapon "$swap_file" >> "$LOG_FILE" 2>&1 || { mkswap "$swap_file" >> "$LOG_FILE" 2>&1 && swapon "$swap_file" >> "$LOG_FILE" 2>&1; }
            fi
            grep -q "$swap_file" /etc/fstab || echo "$swap_file none swap sw 0 0" >> /etc/fstab
            log "${GREEN}✅ Swap文件已存在并已激活 (${current_size_mb}MB)${NC}"
            return
        fi
        swapoff "$swap_file" 2>/dev/null || true
        rm -f "$swap_file"
    fi
    log "${BLUE}创建${swap_mb}MB Swap文件...${NC}"
    if command -v fallocate &>/dev/null; then
        start_spinner "快速创建Swap... "
        fallocate -l "${swap_mb}M" "$swap_file" >> "$LOG_FILE" 2>&1
        stop_spinner
    else
        log "${BLUE}使用dd创建，请稍候...${NC}"
        dd if=/dev/zero of="$swap_file" bs=1M count="$swap_mb" status=progress 2>&1 | while IFS= read -r line; do
            if [[ "$line" =~ ([0-9]+)\ bytes.*copied ]]; then
                local copied_bytes=${BASH_REMATCH[1]}
                local copied_mb=$((copied_bytes / 1024 / 1024))
                show_progress "$copied_mb" "$swap_mb"
            fi
        done
        echo ""
    fi
    chmod 600 "$swap_file"
    mkswap "$swap_file" >> "$LOG_FILE" 2>&1
    swapon "$swap_file" >> "$LOG_FILE" 2>&1
    grep -q "$swap_file" /etc/fstab || echo "$swap_file none swap sw 0 0" >> /etc/fstab
    log "${GREEN}✅ ${swap_mb}MB Swap已配置${NC}"
}

configure_dns() {
    log "\n${YELLOW}=============== 7. DNS配置 ===============${NC}"
    if (systemctl is-active --quiet cloud-init 2>/dev/null || [[ -d /etc/cloud ]]); then
        log "${YELLOW}[WARN] 云环境检测，DNS可能被覆盖${NC}"
    fi
    if (systemctl is-active --quiet systemd-resolved 2>/dev/null); then
        log "${BLUE}配置systemd-resolved...${NC}"
        mkdir -p /etc/systemd/resolved.conf.d
        cat > /etc/systemd/resolved.conf.d/99-custom-dns.conf << EOF
[Resolve]
DNS=${PRIMARY_DNS_V4} ${SECONDARY_DNS_V4}$(has_ipv6 && echo " ${PRIMARY_DNS_V6} ${SECONDARY_DNS_V6}")
FallbackDNS=1.0.0.1 8.8.4.4
EOF
        systemctl restart systemd-resolved >> "$LOG_FILE" 2>&1 || log "${YELLOW}[WARN] systemd-resolved 重启失败${NC}"
    else
        log "${BLUE}配置resolv.conf...${NC}"
        chattr -i /etc/resolv.conf 2>/dev/null || true
        cat > /etc/resolv.conf << EOF
nameserver ${PRIMARY_DNS_V4}
nameserver ${SECONDARY_DNS_V4}
$(has_ipv6 && echo "nameserver ${PRIMARY_DNS_V6}")
$(has_ipv6 && echo "nameserver ${SECONDARY_DNS_V6}")
EOF
    fi
    log "${GREEN}✅ DNS配置完成${NC}"
}

detect_ssh_service() {
    if systemctl list-unit-files --no-legend ssh.service 2>/dev/null | grep -q '^ssh\.service'; then
        echo "ssh"
    elif systemctl list-unit-files --no-legend sshd.service 2>/dev/null | grep -q '^sshd\.service'; then
        echo "sshd"
    elif systemctl status ssh >/dev/null 2>&1; then
        echo "ssh"
    else
        echo "sshd"
    fi
}

update_ssh_port_config() {
    local new_port="$1"
    # 如果启用了 /etc/ssh/sshd_config.d，写入高优先级 drop-in 并在主配置 Match 块前注释旧 Port
    if [[ -d /etc/ssh/sshd_config.d ]] && grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
        printf 'Port %s\n' "$new_port" > /etc/ssh/sshd_config.d/00-vps-init-port.conf
        chmod 644 /etc/ssh/sshd_config.d/00-vps-init-port.conf
    fi
    # 仅处理第一个 Match 块之前的顶层 Port 指令，避免破坏 Match 块内配置
    awk -v port="$new_port" '
        BEGIN { in_match = 0; replaced = 0 }
        /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ {
            if (!in_match && !replaced) {
                print "Port " port
                replaced = 1
            }
            in_match = 1
            print
            next
        }
        !in_match && /^[[:space:]]*#?[[:space:]]*Port[[:space:]]+/ {
            if (!replaced) {
                print "Port " port
                replaced = 1
            }
            next
        }
        { print }
        END {
            if (!replaced) {
                print "Port " port
            }
        }
    ' /etc/ssh/sshd_config > /etc/ssh/sshd_config.tmp.vps_init
    mv -f /etc/ssh/sshd_config.tmp.vps_init /etc/ssh/sshd_config
}

configure_ssh() {
    log "\n${YELLOW}=============== 8. SSH配置 ===============${NC}"

    if [[ -n "$NEW_SSH_PASSWORD_FILE" ]]; then
        if [[ ! -r "$NEW_SSH_PASSWORD_FILE" ]]; then
            log "${RED}[ERROR] 无法读取密码文件: ${NEW_SSH_PASSWORD_FILE}${NC}"
            return 1
        fi
        local pf_perm
        pf_perm=$(stat -c '%a' "$NEW_SSH_PASSWORD_FILE" 2>/dev/null || echo "")
        if [[ -n "$pf_perm" && "$pf_perm" != "600" && "$pf_perm" != "400" ]]; then
            log "${YELLOW}[WARN] 密码文件 ${NEW_SSH_PASSWORD_FILE} 权限为 ${pf_perm}，建议设为 0600${NC}"
        fi
        IFS= read -r NEW_SSH_PASSWORD < "$NEW_SSH_PASSWORD_FILE" || true
        NEW_SSH_PASSWORD="${NEW_SSH_PASSWORD%$'\r'}"
    fi

    if [[ -z "$NEW_SSH_PORT" && "$non_interactive" = false ]]; then
        read -r -p "SSH端口 (1-65535，留空跳过): " NEW_SSH_PORT < /dev/tty
        if [[ -n "$NEW_SSH_PORT" ]] && ! is_valid_port "$NEW_SSH_PORT"; then
            log "${RED}[ERROR] SSH 端口无效（必须为 1-65535）: ${NEW_SSH_PORT}，已跳过修改端口${NC}"
            NEW_SSH_PORT=""
        fi
    fi

    if [[ -z "$NEW_SSH_PASSWORD" && "$non_interactive" = false ]]; then
        local pass1="" pass2=""
        read -r -s -p "root密码 (输入时不可见, 留空跳过): " pass1 < /dev/tty
        echo
        if [[ -n "$pass1" ]]; then
            read -r -s -p "请再次输入 root 密码以确认: " pass2 < /dev/tty
            echo
            if [[ "$pass1" != "$pass2" ]]; then
                log "${RED}[ERROR] 两次输入的 root 密码不一致，已跳过修改密码${NC}"
            else
                NEW_SSH_PASSWORD="$pass1"
            fi
        fi
    fi

    if [[ "$CLI_PASSWORD_USED" = true ]]; then
        log "${RED}[SECURITY WARNING] 使用 --ssh-password 参数会将密码记录在 shell 历史与进程列表中，建议改用 --ssh-password-file 或环境变量 VPS_INIT_SSH_PASSWORD！${NC}"
    fi

    if [[ -n "$NEW_SSH_PORT" || -n "$NEW_SSH_PASSWORD" ]]; then
        if ! dpkg -l openssh-server >/dev/null 2>&1; then
            start_spinner "安装openssh-server... "
            DEBIAN_FRONTEND=noninteractive apt-get install -y openssh-server >> "$LOG_FILE" 2>&1
            stop_spinner
        fi
    fi

    local ssh_changed=false
    local ssh_backup=""
    local had_dropin=false
    local dropin_backup=""
    local had_socket_override=false
    local socket_override_backup=""
    local socket_override_dir="/etc/systemd/system/ssh.socket.d"
    local socket_override="${socket_override_dir}/override.conf"
    local ssh_socket_active=false

    if [[ -n "$NEW_SSH_PORT" ]] && is_valid_port "$NEW_SSH_PORT"; then
        local ts
        ts=$(date +%Y%m%d-%H%M%S)
        ssh_backup="/etc/ssh/sshd_config.backup.${ts}"
        cp -p /etc/ssh/sshd_config "$ssh_backup"
        if [[ -f /etc/ssh/sshd_config.d/00-vps-init-port.conf ]]; then
            had_dropin=true
            dropin_backup="/etc/ssh/sshd_config.d/00-vps-init-port.conf.backup.${ts}"
            cp -p /etc/ssh/sshd_config.d/00-vps-init-port.conf "$dropin_backup"
        fi
        if [[ -f "$socket_override" ]]; then
            had_socket_override=true
            socket_override_backup="${socket_override}.backup.${ts}"
            cp -p "$socket_override" "$socket_override_backup"
        fi
        update_ssh_port_config "$NEW_SSH_PORT"
        ssh_changed=true
        log "${GREEN}✅ SSH端口设为: ${NEW_SSH_PORT}${NC}"
    fi

    if [[ -n "$NEW_SSH_PASSWORD" ]]; then
        printf 'root:%s\n' "${NEW_SSH_PASSWORD}" | chpasswd >> "$LOG_FILE" 2>&1
        log "${GREEN}✅ root密码已设置${NC}"
    fi

    if [[ "$ssh_changed" = true ]]; then
        local ssh_svc
        ssh_svc=$(detect_ssh_service)
        if systemctl is-active --quiet ssh.socket 2>/dev/null || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
            ssh_socket_active=true
        fi

        if sshd -t 2>>"$LOG_FILE"; then
            if [[ "$ssh_socket_active" = true ]]; then
                # Ubuntu 24.04 等启用了 ssh.socket 时，需要同步修改 socket ListenStream
                mkdir -p "$socket_override_dir"
                cat > "$socket_override" << EOF
[Socket]
ListenStream=
ListenStream=${NEW_SSH_PORT}
EOF
                systemctl daemon-reload >> "$LOG_FILE" 2>&1
                if ! systemctl restart ssh.socket >> "$LOG_FILE" 2>&1; then
                    log "${RED}[ERROR] ssh.socket 重启失败，正在恢复备份配置${NC}"
                    cp -p "$ssh_backup" /etc/ssh/sshd_config
                    if [[ "$had_dropin" = true && -f "$dropin_backup" ]]; then
                        cp -p "$dropin_backup" /etc/ssh/sshd_config.d/00-vps-init-port.conf
                    else
                        rm -f /etc/ssh/sshd_config.d/00-vps-init-port.conf
                    fi
                    if [[ "$had_socket_override" = true && -f "$socket_override_backup" ]]; then
                        cp -p "$socket_override_backup" "$socket_override"
                    else
                        rm -f "$socket_override"
                    fi
                    systemctl daemon-reload >> "$LOG_FILE" 2>&1 || true
                    systemctl restart ssh.socket >> "$LOG_FILE" 2>&1 || true
                    return 1
                fi
                systemctl restart "$ssh_svc" >> "$LOG_FILE" 2>&1 || true
            else
                if ! systemctl restart "$ssh_svc" >> "$LOG_FILE" 2>&1; then
                    log "${RED}[ERROR] SSH 服务 (${ssh_svc}) 重启失败，正在恢复备份配置${NC}"
                    cp -p "$ssh_backup" /etc/ssh/sshd_config
                    if [[ "$had_dropin" = true && -f "$dropin_backup" ]]; then
                        cp -p "$dropin_backup" /etc/ssh/sshd_config.d/00-vps-init-port.conf
                    else
                        rm -f /etc/ssh/sshd_config.d/00-vps-init-port.conf
                    fi
                    systemctl restart "$ssh_svc" >> "$LOG_FILE" 2>&1 || true
                    return 1
                fi
            fi
            log "${YELLOW}[WARN] SSH端口已更改，请用新端口重连并确认连接正常后再关闭当前会话！${NC}"
        else
            log "${RED}[ERROR] SSH配置语法校验失败，已恢复备份${NC}"
            cp -p "$ssh_backup" /etc/ssh/sshd_config
            if [[ "$had_dropin" = true && -f "$dropin_backup" ]]; then
                cp -p "$dropin_backup" /etc/ssh/sshd_config.d/00-vps-init-port.conf
            else
                rm -f /etc/ssh/sshd_config.d/00-vps-init-port.conf
            fi
            systemctl restart "$ssh_svc" >> "$LOG_FILE" 2>&1 || true
        fi
    fi
}

configure_fail2ban() {
    log "\n${YELLOW}=============== 9. Fail2ban配置 ===============${NC}"
    
    local ports=("22")
    [[ -n "$NEW_SSH_PORT" && "$NEW_SSH_PORT" =~ ^[0-9]+$ ]] && ports+=("$NEW_SSH_PORT")
    [[ -n "$FAIL2BAN_EXTRA_PORT" && "$FAIL2BAN_EXTRA_PORT" =~ ^[0-9]+$ ]] && ports+=("$FAIL2BAN_EXTRA_PORT")
    
    if [[ "$non_interactive" = true && -z "$NEW_SSH_PORT" && -f /etc/ssh/sshd_config ]]; then
        local detected_port
        detected_port=$(grep -oP '^\s*Port\s+\K\d+' /etc/ssh/sshd_config | head -n1 || true)
        [[ -n "$detected_port" ]] && ports+=("$detected_port")
    fi
    
    local port_list
    port_list=$(printf "%s\n" "${ports[@]}" | sort -un | tr '\n' ',' | sed 's/,$//')

    # 自动将当前 SSH 管理员来源 IP 加入白名单，防止误封失联
    local ignore_ips="127.0.0.1/8 ::1"
    local admin_ip=""
    if [[ -n "${SSH_CLIENT:-}" ]]; then
        admin_ip="${SSH_CLIENT%% *}"
    elif [[ -n "${SSH_CONNECTION:-}" ]]; then
        admin_ip="${SSH_CONNECTION%% *}"
    fi
    if [[ -n "$admin_ip" ]] && { is_valid_ipv4 "$admin_ip" || is_valid_ipv6 "$admin_ip"; }; then
        ignore_ips="${ignore_ips} ${admin_ip}"
        log "${BLUE}已自动将当前管理 IP (${admin_ip}) 加入 Fail2ban 白名单${NC}"
    fi
    
    start_spinner "安装Fail2ban... "
    DEBIAN_FRONTEND=noninteractive apt-get install -y fail2ban >> "$LOG_FILE" 2>&1
    stop_spinner
    
    cat > /etc/fail2ban/jail.local << EOF
[DEFAULT]
bantime = 1h
findtime = 600
maxretry = 5
backend = systemd
ignoreip = ${ignore_ips}

[sshd]
enabled = true
port = ${port_list}
maxretry = 5
EOF
    
    systemctl enable fail2ban >> "$LOG_FILE" 2>&1
    systemctl restart fail2ban >> "$LOG_FILE" 2>&1
    
    if (systemctl is-active --quiet fail2ban); then
        log "${GREEN}✅ Fail2ban已启动，保护端口: ${port_list}（封禁时长 1h，重试上限 5 次）${NC}"
    else
        log "${RED}[ERROR] Fail2ban启动失败${NC}"
    fi
}

system_update() {
    log "\n${YELLOW}=============== 10. 系统更新 ===============${NC}"
    if [[ "$SKIP_UPGRADE" = true ]]; then
        log "${BLUE}[INFO] 已指定 --no-upgrade，跳过系统升级与清理${NC}"
        return
    fi
    start_spinner "系统升级... "
    DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y -o Dpkg::Options::="--force-confold" >> "$LOG_FILE" 2>&1
    stop_spinner
    start_spinner "清理缓存... "
    apt-get autoremove --purge -y >> "$LOG_FILE" 2>&1
    apt-get clean >> "$LOG_FILE" 2>&1
    stop_spinner
    log "${GREEN}✅ 系统更新完成${NC}"
}

# ==============================================================================
# --- 主函数 ---
# ==============================================================================
main() {
    trap 'handle_error ${LINENO}' ERR
    parse_args "$@"
    [[ $EUID -ne 0 ]] && { echo -e "${RED}需要root权限${NC}" >&2; exit 1; }

    {
        echo -e "${CYAN}==================== VPS初始化 ====================${NC}"
        echo -e "主机名: ${NEW_HOSTNAME:-自动/交互}"
        echo -e "时区: ${TIMEZONE}"
        echo -e "Swap: ${SWAP_SIZE_MB}"
        echo -e "BBR: ${BBR_MODE}"
        echo -e "DNS: ${PRIMARY_DNS_V4}, ${SECONDARY_DNS_V4}"
        echo -e "Fail2ban: ${ENABLE_FAIL2BAN}"
        echo -e "跳过系统升级: ${SKIP_UPGRADE}"
        [[ -n "$NEW_SSH_PORT" ]] && echo -e "SSH端口: ${NEW_SSH_PORT}"
        echo -e "${CYAN}===================================================${NC}"
    } >&2

    if [[ "$non_interactive" = false ]]; then
        read -p "开始配置? [Y/n] " -r < /dev/tty
        [[ "$REPLY" =~ ^[Nn]$ ]] && exit 0
    fi
    
    LOG_FILE="/var/log/vps-init-$(date +%Y%m%d-%H%M%S).log"
    ( umask 077; echo "VPS Init Log - $(date)" > "$LOG_FILE" )
    chmod 600 "$LOG_FILE"
    
    log "\n${BLUE}开始执行配置...${NC}"
    SECONDS=0
    
    pre_flight_checks
    install_packages
    configure_hostname
    configure_timezone
    configure_time_sync # [新增]
    configure_bbr
    configure_swap
    configure_dns
    configure_ssh
    [[ "$ENABLE_FAIL2BAN" = true ]] && configure_fail2ban
    system_update
    
    run_verification
    
    log "\n${YELLOW}==================== 完成 ====================${NC}"
    log "${GREEN}🎉 VPS初始化完成！${NC}"
    log "执行时间: ${SECONDS}秒"
    log "日志文件: ${LOG_FILE}"
    
    if [[ -n "$NEW_SSH_PORT" ]]; then
        log "\n${RED}⚠️  SSH端口已改为 ${NEW_SSH_PORT}，请用新端口重连！${NC}"
    fi
    
    if is_container; then
        log "\n${BLUE}容器环境，配置已生效${NC}"
    else
        log "\n${BLUE}建议重启以确保所有配置生效${NC}"
        if [[ "$non_interactive" = false ]]; then
            read -p "立即重启? [Y/n] " -r < /dev/tty
            [[ ! "$REPLY" =~ ^[Nn]$ ]] && { log "${BLUE}重启中...${NC}"; sleep 2; reboot; }
        fi
    fi
    
    [[ $VERIFICATION_FAILED -eq 0 ]] && exit 0 || exit 1
}

main "$@"
