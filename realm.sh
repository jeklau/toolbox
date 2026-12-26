#!/bin/sh
# shellcheck shell=bash
# Alpine 可使用 sh realm.sh 启动；仅以下引导段使用 POSIX sh 语法。
if [ -z "${BASH_VERSION:-}" ]; then
    if [ ! -f "$0" ]; then
        printf '%s\n' '请先下载脚本，再运行 sh realm.sh；不要通过管道传给 sh。' >&2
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

set -Eeuo pipefail

# ============================================================
# Realm 一键转发管理脚本
#
# 系统：
#   - systemd Linux（Debian / Ubuntu / CentOS / Rocky / AlmaLinux 等）
#   - Alpine Linux（OpenRC + musl）
#
# 支持：
#   - Realm 自动安装 / 修复
#   - Realm 在线升级
#   - IPv4 / IPv6 / 域名
#   - 自定义本地监听 IP 和端口
#   - 自定义远程 IP / 域名
#   - 远程端口留空时默认使用本地监听端口
#   - TCP
#   - UDP
#   - TCP + UDP
#   - 查看规则
#   - 删除指定规则
#   - 清空全部规则
#   - 查看服务状态和错误日志
#   - 配置修改失败自动回滚
#   - Realm 升级失败自动回滚
#
# Realm:
#   https://github.com/zhboner/realm
# ============================================================


# ============================================================
# 颜色
# ============================================================

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
PLAIN='\033[0m'

INFO="[${GREEN}INFO${PLAIN}]"
ERROR="[${RED}ERROR${PLAIN}]"
TIP="[${YELLOW}TIP${PLAIN}]"


# ============================================================
# Realm 路径
# ============================================================

REALM_BIN="/usr/local/bin/realm"

CONF_DIR="/etc/realm"
CONF_FILE="${CONF_DIR}/config.toml"

SYSTEMD_SERVICE_FILE="/etc/systemd/system/realm.service"
OPENRC_SERVICE_FILE="/etc/init.d/realm"
OPENRC_LOG_FILE="/var/log/realm.log"
OPENRC_PID_FILE="/run/realm.pid"
SERVICE_FILE="${SYSTEMD_SERVICE_FILE}"

INIT_SYSTEM=""

REALM_REPO="zhboner/realm"

GITHUB_API="https://api.github.com/repos/${REALM_REPO}/releases/latest"
GITHUB_RELEASE="https://github.com/${REALM_REPO}/releases/latest"


# ============================================================
# 协议选择结果
# ============================================================

RULE_PROTOCOL=""
RULE_NO_TCP=""
RULE_USE_UDP=""

ACTIVE_TMP_DIR=""

cleanup_active_tmp() {
    if [[ -n "${ACTIVE_TMP_DIR:-}" && -d "${ACTIVE_TMP_DIR}" ]]; then
        rm -rf -- "${ACTIVE_TMP_DIR}"
    fi
    ACTIVE_TMP_DIR=""
}
trap cleanup_active_tmp EXIT INT TERM


# ============================================================
# 日志
# ============================================================

log_info() {
    printf '%b\n' "${INFO} $*"
}


log_error() {
    printf '%b\n' "${ERROR} $*"
}


log_tip() {
    printf '%b\n' "${TIP} $*"
}


# ============================================================
# Root 权限
# ============================================================

check_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        log_error "请使用 root 用户运行此脚本！"
        exit 1
    fi
}


# ============================================================
# 系统与命令检测
# ============================================================

command_exists() {
    command -v "$1" >/dev/null 2>&1
}


is_alpine() {
    [[ -f /etc/alpine-release ]]
}


detect_init_system() {
    if [[ -d /run/systemd/system ]] && command_exists systemctl; then
        INIT_SYSTEM="systemd"
        SERVICE_FILE="${SYSTEMD_SERVICE_FILE}"
        return 0
    fi

    if command_exists rc-service && command_exists rc-update; then
        INIT_SYSTEM="openrc"
        SERVICE_FILE="${OPENRC_SERVICE_FILE}"
        return 0
    fi

    if command_exists systemctl; then
        INIT_SYSTEM="systemd"
        SERVICE_FILE="${SYSTEMD_SERVICE_FILE}"
        return 0
    fi

    INIT_SYSTEM=""

    if is_alpine; then
        SERVICE_FILE="${OPENRC_SERVICE_FILE}"
    else
        SERVICE_FILE="${SYSTEMD_SERVICE_FILE}"
    fi

    return 1
}


require_init_system() {
    if ! detect_init_system; then
        if is_alpine; then
            log_error "未检测到 OpenRC 服务管理器，请先运行 apk add --no-cache openrc 或执行菜单 1 自动安装依赖。"
        else
            log_error "未检测到受支持的服务管理器（systemd / OpenRC）。"
        fi
        return 1
    fi

    return 0
}


get_init_label() {
    detect_init_system || true

    case "${INIT_SYSTEM}" in
        openrc)
            printf '%s\n' "OpenRC"
            ;;

        systemd)
            printf '%s\n' "systemd"
            ;;

        *)
            printf '%s\n' "系统"
            ;;
    esac
}


install_alpine_dependencies() {
    local apk_packages=""
    local need_ca=0

    if ! command_exists curl; then
        apk_packages="${apk_packages:+${apk_packages} }curl"
        need_ca=1
    fi

    if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
        need_ca=1
    fi

    if ((need_ca == 1)); then
        apk_packages="${apk_packages:+${apk_packages} }ca-certificates"
    fi

    if ! command_exists tar; then
        apk_packages="${apk_packages:+${apk_packages} }tar"
    fi

    if ! detect_init_system; then
        apk_packages="${apk_packages:+${apk_packages} }openrc"
    fi

    if [[ -z "${apk_packages}" ]]; then
        return 0
    fi

    log_info "检测到 Alpine Linux，正在自动安装缺少的依赖：${apk_packages}"

    # shellcheck disable=SC2086
    if ! apk add --no-cache ${apk_packages}; then
        log_error "Alpine 依赖安装失败，请检查软件源和网络连接。"
        return 1
    fi

    return 0
}


check_dependencies() {
    local command_name
    local missing=""

    if is_alpine && command_exists apk; then
        if ! install_alpine_dependencies; then
            return 1
        fi
    fi

    for command_name in \
        curl \
        tar \
        awk \
        sed \
        grep \
        find \
        install \
        mktemp \
        cp \
        mv \
        rm \
        date \
        head \
        tail; do

        if ! command_exists "${command_name}"; then
            missing="${missing:+${missing} }${command_name}"
        fi
    done

    if ! detect_init_system; then
        if is_alpine; then
            missing="${missing:+${missing} }openrc"
        else
            missing="${missing:+${missing} }systemctl"
        fi
    fi

    if [[ -n "${missing}" ]]; then
        log_error "缺少必要命令：${missing}"

        echo
        log_tip "Debian / Ubuntu："
        echo "apt update && apt install -y curl tar"

        echo
        log_tip "CentOS / Rocky / AlmaLinux："
        echo "dnf install -y curl tar"

        echo
        log_tip "Alpine Linux："
        echo "apk add --no-cache curl ca-certificates tar openrc"

        return 1
    fi

    return 0
}


# ============================================================
# Realm 状态检测
# ============================================================

realm_installed() {
    [[ -x "${REALM_BIN}" ]]
}


service_exists() {
    detect_init_system || true
    [[ -f "${SERVICE_FILE}" ]]
}


# ============================================================
# CPU 架构与 C 库检测
# ============================================================

get_libc() {
    local ldd_output=""

    if is_alpine; then
        printf '%s\n' "musl"
        return 0
    fi

    if command_exists ldd; then
        ldd_output="$(ldd --version 2>&1 || true)"
        if [[ "${ldd_output}" == *musl* || "${ldd_output}" == *MUSL* ]]; then
            printf '%s\n' "musl"
            return 0
        fi
    fi

    printf '%s\n' "gnu"
}


get_arch() {
    local arch
    local libc

    arch="$(uname -m)"
    libc="$(get_libc)"

    case "${arch}" in
        x86_64 | amd64)
            printf 'x86_64-unknown-linux-%s\n' "${libc}"
            ;;

        aarch64 | arm64)
            printf 'aarch64-unknown-linux-%s\n' "${libc}"
            ;;

        armv7l | armv7)
            printf 'armv7-unknown-linux-%seabihf\n' "${libc}"
            ;;

        *)
            return 1
            ;;
    esac
}


# ============================================================
# 端口验证
#
# 参数：
#   $1 = 端口
#
# 返回：
#   0 = 合法
#   1 = 非法
# ============================================================

validate_port() {
    local port="$1"

    if [[ ! "${port}" =~ ^[0-9]+$ ]]; then
        return 1
    fi

    if ((port < 1 || port > 65535)); then
        return 1
    fi

    return 0
}


# ============================================================
# 地址规范化
# ============================================================

normalize_host() {
    local host="$1"

    # 去掉用户手动输入的 IPv6 []
    host="${host#\[}"
    host="${host%\]}"

    if [[ -z "${host}" ]]; then
        return 1
    fi

    # 禁止输入 URL
    if [[ "${host}" == *"://"* ]]; then
        return 1
    fi

    # 禁止路径、引号、空白
    if [[ "${host}" =~ [[:space:]\"\'/] ]]; then
        return 1
    fi

    # 基础合法字符检查
    if [[ ! "${host}" =~ ^[A-Za-z0-9._:%-]+$ ]]; then
        return 1
    fi

    # 如果只有一个冒号，一般意味着用户误输入了：
    #
    # example.com:443
    #
    # 本脚本要求地址和端口分开输入。
    #
    # IPv6 正常情况下会包含多个冒号。
    if [[ "${host}" == *:* && "${host}" != *:*:* ]]; then
        return 1
    fi

    printf '%s\n' "${host}"
}


# ============================================================
# IPv4 / IPv6 格式化
#
# IPv4:
#   1.2.3.4
#
# IPv6:
#   240e::1
#
# 转换为：
#   [240e::1]
# ============================================================

format_address() {
    local input="$1"
    local address

    if ! address="$(normalize_host "${input}")"; then
        return 1
    fi

    if [[ "${address}" == *:* ]]; then
        printf '[%s]' "${address}"
    else
        printf '%s' "${address}"
    fi
}


# ============================================================
# 默认 Realm 配置
#
# Realm v2.9.6：
# 即使没有规则，也必须存在 endpoints 字段。
# ============================================================

write_default_config() {
    cat >"${CONF_FILE}" <<'EOF'
endpoints = []

[network]
no_tcp = false
use_udp = false
EOF

    chmod 0644 "${CONF_FILE}"
}


# ============================================================
# 获取转发规则数量
# ============================================================

get_rule_count() {
    if [[ ! -f "${CONF_FILE}" ]]; then
        printf '0\n'
        return
    fi

    grep -c \
        '^[[:space:]]*\[\[endpoints\]\][[:space:]]*$' \
        "${CONF_FILE}" 2>/dev/null || true
}


# ============================================================
# 检查：
#
# endpoints = []
# ============================================================

has_empty_endpoints() {
    if [[ ! -f "${CONF_FILE}" ]]; then
        return 1
    fi

    grep -Eq \
        '^[[:space:]]*endpoints[[:space:]]*=[[:space:]]*\[[[:space:]]*\][[:space:]]*$' \
        "${CONF_FILE}"
}


# ============================================================
# 无规则时确保：
#
# endpoints = []
# ============================================================

ensure_empty_endpoints() {
    local rule_count
    local tmp_file

    if [[ ! -f "${CONF_FILE}" ]]; then
        return 1
    fi

    rule_count="$(get_rule_count)"

    if ((rule_count > 0)); then
        return 0
    fi

    if has_empty_endpoints; then
        return 0
    fi

    tmp_file="$(
        mktemp "${CONF_DIR}/.config.toml.XXXXXX"
    )"

    {
        printf 'endpoints = []\n\n'
        cat "${CONF_FILE}"
    } >"${tmp_file}"

    chmod 0644 "${tmp_file}"

    mv -f "${tmp_file}" "${CONF_FILE}"
}


# ============================================================
# 添加第一条规则之前移除：
#
# endpoints = []
#
# 防止和 [[endpoints]] 重复定义。
# ============================================================

remove_empty_endpoints() {
    local tmp_file

    if [[ ! -f "${CONF_FILE}" ]]; then
        return 1
    fi

    if ! has_empty_endpoints; then
        return 0
    fi

    tmp_file="$(
        mktemp "${CONF_DIR}/.config.toml.XXXXXX"
    )"

    awk '
        !/^[[:space:]]*endpoints[[:space:]]*=[[:space:]]*\[[[:space:]]*\][[:space:]]*$/
    ' "${CONF_FILE}" >"${tmp_file}"

    chmod 0644 "${tmp_file}"

    mv -f "${tmp_file}" "${CONF_FILE}"
}


# ============================================================
# 自动修复 endpoints 字段
# ============================================================

repair_endpoints_field() {
    local rule_count

    rule_count="$(get_rule_count)"

    if ((rule_count > 0)); then
        remove_empty_endpoints
    else
        ensure_empty_endpoints
    fi
}


# ============================================================
# 初始化配置
# ============================================================

init_env() {
    mkdir -p "${CONF_DIR}"

    if [[ ! -f "${CONF_FILE}" ]]; then
        write_default_config
        return
    fi

    repair_endpoints_field
}


# ============================================================
# 配置备份
#
# stdout：
#   返回备份文件路径
# ============================================================

backup_config() {
    local backup_file

    backup_file="${CONF_FILE}.bak.$(date +%Y%m%d%H%M%S).$$"

    if ! cp -a "${CONF_FILE}" "${backup_file}"; then
        return 1
    fi

    printf '%s\n' "${backup_file}"
}


# ============================================================
# 服务管理（systemd / OpenRC）
# ============================================================

write_systemd_service_file() {
    mkdir -p /etc/systemd/system

    cat >"${SYSTEMD_SERVICE_FILE}" <<EOF
[Unit]
Description=Realm TCP/UDP Forwarder
Documentation=https://github.com/${REALM_REPO}
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=30
StartLimitBurst=5

[Service]
Type=simple
User=root
WorkingDirectory=${CONF_DIR}
ExecStart=${REALM_BIN} -c ${CONF_FILE}

Restart=on-failure
RestartSec=3

LimitNOFILE=1048576

Environment=RUST_BACKTRACE=1

[Install]
WantedBy=multi-user.target
EOF
}


write_openrc_service_file() {
    mkdir -p /etc/init.d

    cat >"${OPENRC_SERVICE_FILE}" <<EOF
#!/sbin/openrc-run
name="realm"
description="Realm TCP/UDP Forwarder"
supervisor="supervise-daemon"
command="${REALM_BIN}"
command_args="-c ${CONF_FILE}"
directory="${CONF_DIR}"
pidfile="${OPENRC_PID_FILE}"
respawn_delay=3
respawn_max=5
respawn_period=30
output_log="${OPENRC_LOG_FILE}"
error_log="${OPENRC_LOG_FILE}"

_realm_nofile_limit() {
    _hard="\$(ulimit -Hn 2>/dev/null || true)"
    case "\$_hard" in
        unlimited)
            printf '%s\n' "1048576"
            ;;
        '' | *[!0-9]*)
            printf '%s\n' "65535"
            ;;
        *)
            if [ "\$_hard" -ge 1048576 ]; then
                printf '%s\n' "1048576"
            else
                printf '%s\n' "\$_hard"
            fi
            ;;
    esac
}

rc_ulimit="-n \$(_realm_nofile_limit)"

depend() {
    need net
    after firewall
}

start_pre() {
    export RUST_BACKTRACE=1
    checkpath --file --mode 0600 --owner root:root "\$output_log"
}
EOF

    chmod 0755 "${OPENRC_SERVICE_FILE}"
}


write_service_file() {
    if ! require_init_system; then
        return 1
    fi

    case "${INIT_SYSTEM}" in
        openrc)
            write_openrc_service_file
            ;;

        systemd)
            write_systemd_service_file
            ;;

        *)
            return 1
            ;;
    esac
}


reload_service_manager() {
    detect_init_system || return 0

    case "${INIT_SYSTEM}" in
        systemd)
            systemctl daemon-reload
            ;;

        openrc)
            return 0
            ;;
    esac
}


enable_service() {
    if ! require_init_system; then
        return 1
    fi

    case "${INIT_SYSTEM}" in
        openrc)
            rc-update add realm default >/dev/null 2>&1
            ;;

        systemd)
            systemctl enable realm >/dev/null 2>&1
            ;;
    esac
}


disable_service() {
    detect_init_system || return 0

    case "${INIT_SYSTEM}" in
        openrc)
            rc-update del realm default >/dev/null 2>&1 || true
            ;;

        systemd)
            systemctl disable realm >/dev/null 2>&1 || true
            ;;
    esac
}


reset_failed_service() {
    local rc=0

    detect_init_system || return 0

    case "${INIT_SYSTEM}" in
        openrc)
            if service_exists; then
                rc-service realm status >/dev/null 2>&1 || rc=$?
                if ((rc != 0 && rc != 3)); then
                    rc-service realm zap >/dev/null 2>&1 || true
                fi
            fi
            ;;

        systemd)
            systemctl reset-failed realm 2>/dev/null || true
            ;;
    esac
}


stop_service() {
    detect_init_system || return 0

    case "${INIT_SYSTEM}" in
        openrc)
            if service_exists; then
                rc-service realm stop >/dev/null 2>&1 || true
                reset_failed_service
            fi
            ;;

        systemd)
            systemctl stop realm 2>/dev/null || true
            ;;
    esac
}


get_openrc_child_pid() {
    local sup_pid=""
    local status_file
    local pid=""
    local ppid=""
    local state=""
    local line=""

    if [[ ! -r "${OPENRC_PID_FILE}" ]]; then
        return 0
    fi

    read -r sup_pid <"${OPENRC_PID_FILE}" || true

    if [[ ! "${sup_pid}" =~ ^[0-9]+$ ]]; then
        return 0
    fi

    if ! kill -0 "${sup_pid}" 2>/dev/null; then
        return 0
    fi

    for status_file in /proc/[0-9]*/status; do
        [[ -r "${status_file}" ]] || continue
        pid="${status_file#/proc/}"
        pid="${pid%/status}"
        ppid=""
        state=""

        while IFS= read -r line; do
            case "${line}" in
                State:*)
                    state="${line#State:}"
                    state="${state#"${state%%[![:space:]]*}"}"
                    ;;

                PPid:*)
                    ppid="${line#PPid:}"
                    ppid="${ppid#"${ppid%%[![:space:]]*}"}"
                    ;;
            esac

            if [[ -n "${state}" && -n "${ppid}" ]]; then
                break
            fi
        done <"${status_file}" 2>/dev/null || continue

        if [[ "${ppid}" == "${sup_pid}" && "${state}" != Z* ]]; then
            printf '%s\n' "${pid}"
            return 0
        fi
    done

    return 0
}


service_is_active() {
    local child_pid=""

    detect_init_system || return 1

    case "${INIT_SYSTEM}" in
        openrc)
            if ! service_exists; then
                return 1
            fi

            if ! rc-service realm status >/dev/null 2>&1; then
                return 1
            fi

            child_pid="$(get_openrc_child_pid)"
            [[ -n "${child_pid}" ]]
            ;;

        systemd)
            systemctl is-active --quiet realm 2>/dev/null
            ;;

        *)
            return 1
            ;;
    esac
}


show_service_status_detail() {
    detect_init_system || return 0

    case "${INIT_SYSTEM}" in
        openrc)
            rc-service realm status || true
            ;;

        systemd)
            systemctl status \
                realm \
                --no-pager \
                -l || true
            ;;
    esac
}


# ============================================================
# Realm 最近日志
# ============================================================

show_recent_logs() {
    detect_init_system || true

    echo

    printf '%b\n' \
        "${YELLOW}================ Realm 最近日志 ================${PLAIN}"

    case "${INIT_SYSTEM}" in
        openrc)
            if [[ -f "${OPENRC_LOG_FILE}" ]]; then
                tail -n 30 "${OPENRC_LOG_FILE}" 2>/dev/null || true
            else
                log_tip "暂无日志文件：${OPENRC_LOG_FILE}"
            fi
            ;;

        systemd)
            journalctl \
                -u realm \
                -n 30 \
                --no-pager \
                -o cat 2>/dev/null || true
            ;;

        *)
            log_tip "当前系统未检测到受支持的服务日志来源。"
            ;;
    esac

    printf '%b\n' \
        "${YELLOW}=================================================${PLAIN}"

    echo
}


# ============================================================
# Realm 重启并检测
# ============================================================

restart_realm_checked() {
    local pid1=""
    local pid2=""

    if ! require_init_system; then
        return 1
    fi

    reset_failed_service

    case "${INIT_SYSTEM}" in
        openrc)
            if rc-service realm status >/dev/null 2>&1; then
                if ! rc-service realm restart; then
                    log_error "OpenRC 无法重启 Realm。"
                    show_recent_logs
                    return 1
                fi
            else
                if ! rc-service realm start; then
                    log_error "OpenRC 无法启动 Realm。"
                    show_recent_logs
                    return 1
                fi
            fi

            sleep 1

            if ! rc-service realm status >/dev/null 2>&1; then
                stop_service
                log_error "Realm 启动后立即退出。"
                show_recent_logs
                return 1
            fi

            pid1="$(get_openrc_child_pid)"

            if [[ -z "${pid1}" ]]; then
                stop_service
                log_error "Realm 启动后立即退出。"
                show_recent_logs
                return 1
            fi

            sleep 1

            if ! rc-service realm status >/dev/null 2>&1; then
                stop_service
                log_error "Realm 启动后运行异常。"
                show_recent_logs
                return 1
            fi

            pid2="$(get_openrc_child_pid)"

            if [[ -z "${pid2}" || "${pid2}" != "${pid1}" ]]; then
                stop_service
                log_error "Realm 启动后运行异常。"
                show_recent_logs
                return 1
            fi

            return 0
            ;;

        systemd)
            if ! systemctl restart realm; then
                log_error "systemd 无法启动 Realm。"

                show_recent_logs

                return 1
            fi

            sleep 1

            if ! systemctl is-active --quiet realm; then
                log_error "Realm 启动后立即退出。"

                show_recent_logs

                return 1
            fi

            sleep 1

            if ! systemctl is-active --quiet realm; then
                log_error "Realm 启动后运行异常。"

                show_recent_logs

                return 1
            fi

            return 0
            ;;

        *)
            return 1
            ;;
    esac
}


# ============================================================
# 当前 Realm 版本
# ============================================================

get_current_version() {
    local output

    if ! realm_installed; then
        printf '%s\n' "unknown"
        return
    fi

    output="$(
        "${REALM_BIN}" --version 2>/dev/null ||
            true
    )"

    local version_re='([0-9]+\.[0-9]+\.[0-9]+)'
    if [[ "${output}" =~ ${version_re} ]]; then
        printf 'v%s\n' "${BASH_REMATCH[1]}"
    else
        printf '%s\n' "unknown"
    fi
}


validate_release_tag() {
    local tag="$1"
    local tag_re='^v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$'
    [[ "${tag}" =~ ${tag_re} ]]
}


compute_sha256() {
    local file="$1"
    if command_exists sha256sum; then
        sha256sum "${file}" | awk '{print tolower($1)}'
    elif command_exists openssl; then
        openssl dgst -sha256 "${file}" | awk '{print tolower($NF)}'
    else
        return 1
    fi
}


get_release_asset_sha256() {
    local version="$1"
    local asset_name="$2"
    local release_api="https://api.github.com/repos/${REALM_REPO}/releases/tags/${version}"
    local release_json=""
    local digest=""

    release_json="$(
        curl \
            --proto '=https' \
            --tlsv1.2 \
            --fail \
            --silent \
            --show-error \
            --location \
            --connect-timeout 10 \
            --max-time 30 \
            -H "Accept: application/vnd.github+json" \
            -H "User-Agent: realm-manager-script" \
            "${release_api}" 2>/dev/null || true
    )"

    if [[ -z "${release_json}" ]]; then
        return 1
    fi

    # 从 GitHub Release API 的资产对象（depth == 2）中提取对应文件的 digest ("sha256:<64hex>")，
    # 避免资产内部嵌套的 uploader 对象（depth == 3）干扰匹配状态。
    digest="$(
        printf '%s\n' "${release_json}" \
            | awk '
                {
                    gsub(/\{/, "\n{\n")
                    gsub(/\}/, "\n}\n")
                    gsub(/,/, "\n")
                    print
                }
            ' \
            | awk -v target="${asset_name}" '
                BEGIN { depth = 0; matched = 0; sha = "" }
                /^[[:space:]]*\{[[:space:]]*$/ {
                    depth++
                    if (depth == 2) {
                        matched = 0
                        sha = ""
                    }
                    next
                }
                /^[[:space:]]*\}[[:space:]]*$/ {
                    if (depth == 2 && matched && sha != "") {
                        print tolower(sha)
                        exit 0
                    }
                    if (depth == 2) {
                        matched = 0
                        sha = ""
                    }
                    if (depth > 0) depth--
                    next
                }
                depth == 2 && index($0, "\"name\"") > 0 && index($0, "\"" target "\"") > 0 {
                    matched = 1
                }
                depth == 2 && $0 ~ /"digest"[[:space:]]*:[[:space:]]*"sha256:[0-9a-fA-F]+"/ {
                    val = $0
                    sub(/.*"sha256:/, "", val)
                    sub(/".*/, "", val)
                    sha = val
                }
            '
    )"

    local hex_re='^[0-9a-f]{64}$'
    if [[ "${digest}" =~ ${hex_re} ]]; then
        printf '%s\n' "${digest}"
        return 0
    fi
    return 1
}


check_tar_safe() {
    local archive="$1"
    local entries=""
    entries="$(tar -tzf "${archive}" 2>/dev/null)" || return 1
    if printf '%s\n' "${entries}" | awk '/^\// || /(^|\/)\.\.(\/|$)/ { found = 1 } END { exit !found }'; then
        return 1
    fi
    return 0
}


# ============================================================
# 获取 GitHub 最新 Realm 版本
# ============================================================

get_latest_version() {
    local api_response=""
    local latest_version=""
    local effective_url=""
    local tag_re='"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)"'

    # --------------------------------------------------------
    # 优先使用 GitHub API
    # --------------------------------------------------------

    if api_response="$(
        curl \
            --proto '=https' \
            --tlsv1.2 \
            --fail \
            --silent \
            --show-error \
            --location \
            --connect-timeout 10 \
            --max-time 30 \
            -H "Accept: application/vnd.github+json" \
            -H "User-Agent: realm-manager-script" \
            "${GITHUB_API}"
    )"; then

        if [[ "${api_response}" =~ ${tag_re} ]]; then
            latest_version="${BASH_REMATCH[1]}"
        fi
    fi

    # --------------------------------------------------------
    # GitHub API 失败时获取 releases/latest 重定向
    # --------------------------------------------------------

    if [[ -z "${latest_version}" ]]; then

        if effective_url="$(
            curl \
                --proto '=https' \
                --tlsv1.2 \
                --silent \
                --show-error \
                --location \
                --connect-timeout 10 \
                --max-time 30 \
                --output /dev/null \
                --write-out '%{url_effective}' \
                "${GITHUB_RELEASE}"
        )"; then

            latest_version="${effective_url##*/}"

            if [[ "${latest_version}" == "latest" ]]; then
                latest_version=""
            fi
        fi
    fi

    if [[ -z "${latest_version}" ]] || ! validate_release_tag "${latest_version}"; then
        return 1
    fi

    printf '%s\n' "${latest_version}"
}


# ============================================================
# 下载 Realm Release
#
# 参数：
#   $1 = Realm 版本
#   $2 = 临时目录
#
# stdout：
#   Realm 二进制路径
# ============================================================

download_realm_release() {
    local version="$1"
    local tmp_dir="$2"

    local suffix
    local asset_name
    local archive
    local download_url
    local expected_sha=""
    local actual_sha=""
    local hex_re='^[0-9a-f]{64}$'
    local extracted_realm=""

    if ! validate_release_tag "${version}"; then
        log_error "非法的 Realm 版本号：${version}" >&2
        return 1
    fi

    if ! suffix="$(get_arch)"; then
        log_error "不支持 CPU 架构：$(uname -m)" >&2
        return 1
    fi

    asset_name="realm-${suffix}.tar.gz"
    archive="${tmp_dir}/realm.tar.gz"

    download_url="https://github.com/${REALM_REPO}/releases/download/${version}/${asset_name}"

    printf '%b\n' \
        "${INFO} 下载地址：${download_url}" >&2

    if ! curl \
        --proto '=https' \
        --tlsv1.2 \
        --fail \
        --location \
        --show-error \
        --connect-timeout 15 \
        --retry 3 \
        --output "${archive}" \
        "${download_url}"; then

        log_error "Realm 下载失败。" >&2

        return 1
    fi

    # --------------------------------------------------------
    # SHA-256 完整性校验（优先 REALM_EXPECTED_SHA256，其次 GitHub Release API digest）
    # --------------------------------------------------------

    if [[ -n "${REALM_EXPECTED_SHA256:-}" ]]; then
        expected_sha="$(printf '%s' "${REALM_EXPECTED_SHA256}" | tr '[:upper:]' '[:lower:]')"
        if [[ ! "${expected_sha}" =~ ${hex_re} ]]; then
            log_error "环境变量 REALM_EXPECTED_SHA256 格式无效。" >&2
            return 1
        fi
    else
        expected_sha="$(get_release_asset_sha256 "${version}" "${asset_name}" || true)"
    fi

    if [[ -n "${expected_sha}" ]]; then
        if ! actual_sha="$(compute_sha256 "${archive}")"; then
            log_error "缺少 sha256sum 或 openssl，无法校验 Realm 压缩包完整性。" >&2
            return 1
        fi
        if [[ "${actual_sha}" != "${expected_sha}" ]]; then
            log_error "Realm 压缩包 SHA-256 校验失败！（期望: ${expected_sha}，实际: ${actual_sha}）" >&2
            return 1
        fi
        printf '%b\n' "${INFO} SHA-256 完整性校验通过。" >&2
    else
        printf '%b\n' "${TIP} 未能从 GitHub API 获取官方 SHA-256 摘要，跳过摘要比对（可通过 REALM_EXPECTED_SHA256 强制校验）。" >&2
    fi

    # --------------------------------------------------------
    # 压缩包完整性与路径安全检测
    # --------------------------------------------------------

    if ! tar -tzf "${archive}" >/dev/null 2>&1; then
        log_error "下载文件不是有效 tar.gz 压缩包。" >&2
        return 1
    fi

    if ! check_tar_safe "${archive}"; then
        log_error "压缩包包含非法路径（绝对路径或 .. 穿越），拒绝解压。" >&2
        return 1
    fi

    if ! tar -xzf \
        "${archive}" \
        -C "${tmp_dir}"; then

        log_error "Realm 解压失败。" >&2

        return 1
    fi

    extracted_realm="$(
        find "${tmp_dir}" \
            -maxdepth 3 \
            -type f \
            -name realm \
            -print | head -n 1 || true
    )"

    if [[ -z "${extracted_realm}" ]]; then
        log_error "压缩包中未找到 Realm 二进制。" >&2
        return 1
    fi

    chmod +x "${extracted_realm}"

    # --------------------------------------------------------
    # 检测新二进制是否能正常执行
    # --------------------------------------------------------

    if ! "${extracted_realm}" \
        --version >/dev/null 2>&1; then

        log_error "下载的 Realm 二进制无法执行。" >&2

        return 1
    fi

    printf '%s\n' "${extracted_realm}"
}


# ============================================================
# 安装 / 修复 Realm
# ============================================================

install_realm() {
    local latest_version
    local tmp_dir
    local realm_file
    local rule_count
    local init_label

    if ! check_dependencies; then
        return
    fi

    init_label="$(get_init_label)"

    # --------------------------------------------------------
    # 已经安装 Realm
    #
    # 执行配置和服务修复
    # --------------------------------------------------------

    if realm_installed; then

        log_tip "Realm 已安装，正在检查配置及服务..."

        init_env

        if ! write_service_file; then
            return
        fi

        reload_service_manager

        if ! enable_service; then
            log_error "无法启用 Realm ${init_label} 服务。"
            return
        fi

        rule_count="$(get_rule_count)"

        if ((rule_count > 0)); then

            if restart_realm_checked; then
                log_info "Realm 服务已修复并启动。"
            else
                log_error "Realm 服务启动失败。"
                return
            fi

        else

            stop_service

            log_info "Realm 配置已修复。"
            log_tip "当前没有转发规则，Realm 保持停止状态。"
        fi

        echo
        log_info "当前版本：$(get_current_version)"

        return
    fi

    # --------------------------------------------------------
    # 全新安装
    # --------------------------------------------------------

    if ! get_arch >/dev/null; then
        log_error "不支持 CPU 架构：$(uname -m)"
        return
    fi

    log_info "正在获取 Realm 最新版本..."

    if ! latest_version="$(get_latest_version)"; then
        log_error "无法获取 Realm 最新版本。"
        log_tip "请检查服务器是否可以连接 GitHub。"
        return
    fi

    log_info "最新版本：${latest_version}"

    tmp_dir="$(mktemp -d)"
    ACTIVE_TMP_DIR="${tmp_dir}"

    if ! realm_file="$(
        download_realm_release \
            "${latest_version}" \
            "${tmp_dir}"
    )"; then

        cleanup_active_tmp
        return
    fi

    log_info "正在安装 Realm..."

    mkdir -p "$(dirname "${REALM_BIN}")"

    if ! install \
        -m 0755 \
        "${realm_file}" \
        "${REALM_BIN}"; then

        log_error "Realm 安装失败。"

        cleanup_active_tmp

        return
    fi

    cleanup_active_tmp

    init_env

    if ! write_service_file; then
        return
    fi

    reload_service_manager

    if ! enable_service; then
        log_error "无法启用 Realm ${init_label} 服务。"
        return
    fi

    rule_count="$(get_rule_count)"

    if ((rule_count > 0)); then

        if ! restart_realm_checked; then
            log_error "Realm 服务启动失败。"
            return
        fi

        log_info "Realm 已安装并启动。"

    else

        stop_service

        log_info "Realm 安装成功。"
        log_tip "当前没有转发规则。"
        log_tip "添加第一条规则后 Realm 自动启动。"
    fi

    echo

    log_info "版本：$(get_current_version)"
    log_info "程序：${REALM_BIN}"
    log_info "配置：${CONF_FILE}"
}


# ============================================================
# 协议选择
# ============================================================

select_protocol() {
    local protocol_choice

    echo
    printf '%b\n' "${BLUE}请选择转发协议：${PLAIN}"
    echo

    echo "  1. TCP"
    echo "  2. UDP"
    echo "  3. TCP + UDP"

    echo

    read -r \
        -p "请选择协议 [1-3，默认 3]: " \
        protocol_choice

    protocol_choice="${protocol_choice:-3}"

    case "${protocol_choice}" in
        1)
            RULE_PROTOCOL="TCP"
            RULE_NO_TCP="false"
            RULE_USE_UDP="false"
            ;;

        2)
            RULE_PROTOCOL="UDP"
            RULE_NO_TCP="true"
            RULE_USE_UDP="true"
            ;;

        3)
            RULE_PROTOCOL="TCP+UDP"
            RULE_NO_TCP="false"
            RULE_USE_UDP="true"
            ;;

        *)
            log_error "无效协议选项。"
            return 1
            ;;
    esac
}


# ============================================================
# 添加转发规则
# ============================================================

add_rule() {
    local listen_addr
    local listen_port

    local remote_addr
    local remote_port

    local formatted_listen
    local formatted_remote

    local confirm
    local backup_file
    local old_rule_count

    if ! realm_installed; then
        log_error "Realm 尚未安装，请先执行菜单 1。"
        return
    fi

    init_env

    # --------------------------------------------------------
    # 自动修复系统服务
    # --------------------------------------------------------

    if ! service_exists; then
        local init_label
        init_label="$(get_init_label)"

        log_tip "Realm ${init_label} 服务不存在，正在创建..."

        if ! write_service_file; then
            return
        fi

        reload_service_manager
        enable_service || true
    fi

    echo

    printf '%b\n' \
        "${BLUE}===========================================${PLAIN}"

    printf '%b\n' \
        "${BLUE}           添加 Realm 转发规则${PLAIN}"

    printf '%b\n' \
        "${BLUE}===========================================${PLAIN}"

    echo

    # --------------------------------------------------------
    # 本地 IP
    # --------------------------------------------------------

    read -r \
        -p "请输入本地监听 IP [默认 0.0.0.0]: " \
        listen_addr

    listen_addr="${listen_addr:-0.0.0.0}"

    if ! formatted_listen="$(
        format_address "${listen_addr}"
    )"; then

        log_error "本地监听 IP 格式不正确。"

        return
    fi

    # --------------------------------------------------------
    # 本地端口
    # --------------------------------------------------------

    read -r \
        -p "请输入本地监听端口: " \
        listen_port

    if ! validate_port "${listen_port}"; then
        log_error "本地端口必须为 1-65535。"
        return
    fi

    # --------------------------------------------------------
    # 远程地址
    # --------------------------------------------------------

    read -r \
        -p "请输入远程 IP / DDNS / 域名: " \
        remote_addr

    if ! formatted_remote="$(
        format_address "${remote_addr}"
    )"; then

        log_error "远程 IP / 域名格式不正确。"
        log_tip "只输入 IP 或域名，不要包含 http://、https:// 或端口。"

        return
    fi

    # --------------------------------------------------------
    # 远程端口
    #
    # 留空：
    #   自动使用本地监听端口
    #
    # 例如：
    #
    #   本地 5000
    #   远程端口直接回车
    #
    # 最终：
    #
    #   0.0.0.0:5000 -> remote:5000
    # --------------------------------------------------------

    read -r \
        -p "请输入远程端口 [默认 ${listen_port}]: " \
        remote_port

    remote_port="${remote_port:-${listen_port}}"

    if ! validate_port "${remote_port}"; then
        log_error "远程端口必须为 1-65535。"
        return
    fi

    # --------------------------------------------------------
    # 协议
    # --------------------------------------------------------

    if ! select_protocol; then
        return
    fi

    # --------------------------------------------------------
    # 最终确认
    # --------------------------------------------------------

    echo

    printf '%b\n' \
        "${YELLOW}即将添加转发规则：${PLAIN}"

    echo

    printf '  协议：%s\n' \
        "${RULE_PROTOCOL}"

    echo

    printf '  本地：%s:%s\n' \
        "${formatted_listen}" \
        "${listen_port}"

    echo "             ↓"

    printf '  远程：%s:%s\n' \
        "${formatted_remote}" \
        "${remote_port}"

    # 显示是否为同端口转发
    if [[ "${listen_port}" == "${remote_port}" ]]; then
        echo
        log_tip "远程端口未单独指定，使用本地端口 ${listen_port}。"
    fi

    echo

    read -r \
        -p "确认添加？[Y/n]: " \
        confirm

    confirm="${confirm:-y}"

    if [[ ! "${confirm}" =~ ^[Yy]$ ]]; then
        log_tip "已取消。"
        return
    fi

    # --------------------------------------------------------
    # 配置备份
    # --------------------------------------------------------

    if ! backup_file="$(backup_config)"; then
        log_error "无法备份 Realm 配置。"
        return
    fi

    old_rule_count="$(get_rule_count)"

    # --------------------------------------------------------
    # 有实际规则时不能同时存在：
    #
    # endpoints = []
    #
    # 所以添加前移除。
    # --------------------------------------------------------

    if ! remove_empty_endpoints; then
        log_error "无法处理 endpoints 配置。"

        rm -f "${backup_file}"

        return
    fi

    # --------------------------------------------------------
    # 写入 Realm endpoint
    # --------------------------------------------------------

    cat >>"${CONF_FILE}" <<EOF

[[endpoints]]
listen = "${formatted_listen}:${listen_port}"
remote = "${formatted_remote}:${remote_port}"
network = { no_tcp = ${RULE_NO_TCP}, use_udp = ${RULE_USE_UDP} }
EOF

    # --------------------------------------------------------
    # 重启 Realm 验证
    # --------------------------------------------------------

    if restart_realm_checked; then

        rm -f "${backup_file}"

        echo

        log_info "转发规则添加成功！"

        echo

        printf '协议：%s\n' \
            "${RULE_PROTOCOL}"

        printf '%s:%s -> %s:%s\n' \
            "${formatted_listen}" \
            "${listen_port}" \
            "${formatted_remote}" \
            "${remote_port}"

        return
    fi

    # --------------------------------------------------------
    # 添加失败自动回滚
    # --------------------------------------------------------

    log_error "新规则导致 Realm 启动失败。"
    log_tip "正在恢复原配置..."

    mv -f "${backup_file}" "${CONF_FILE}"

    if ((old_rule_count > 0)); then
        restart_realm_checked || true
    else
        stop_service
    fi

    log_error "新规则已自动回滚。"
}


# ============================================================
# 查看转发规则
#
# 使用 Bash 原生解析。
#
# 避免：
#   mawk
#   gawk
#   busybox awk
#
# 之间的兼容问题。
# ============================================================

list_rules() {
    local rule_count
    local count=0

    local line=""
    local listen=""
    local remote=""
    local protocol=""

    local in_endpoint=0

    if [[ ! -f "${CONF_FILE}" ]]; then
        log_error "Realm 配置文件不存在。"
        return
    fi

    rule_count="$(get_rule_count)"

    echo

    printf '%b\n' \
        "${YELLOW}==================== Realm 转发规则 ====================${PLAIN}"

    if ((rule_count == 0)); then
        echo

        log_tip "当前没有 Realm 转发规则。"

        echo

        return
    fi

    printf "%-6s %-12s %-32s %-3s %-32s\n" \
        "编号" \
        "协议" \
        "本地监听" \
        "" \
        "远程目标"

    echo "------------------------------------------------------------------------------------------"

    # --------------------------------------------------------
    # 输出一条 endpoint
    # --------------------------------------------------------

    print_endpoint_row() {
        if ((in_endpoint == 0)); then
            return
        fi

        ((count += 1))

        printf "%-6s %-12s %-32s %-3s %-32s\n" \
            "${count}" \
            "${protocol}" \
            "${listen}" \
            "→" \
            "${remote}"
    }

    # --------------------------------------------------------
    # Bash 原生读取 TOML
    # --------------------------------------------------------

    while IFS= read -r line || [[ -n "${line}" ]]; do

        # ----------------------------------------------------
        # [[endpoints]]
        # ----------------------------------------------------

        if [[ "${line}" =~ ^[[:space:]]*\[\[endpoints\]\][[:space:]]*$ ]]; then

            if ((in_endpoint == 1)); then
                print_endpoint_row
            fi

            in_endpoint=1

            listen=""
            remote=""
            protocol="继承全局"

            continue
        fi

        if [[ "${line}" =~ ^[[:space:]]*\[ ]]; then
            if ((in_endpoint == 1)); then
                print_endpoint_row
                in_endpoint=0
            fi
            continue
        fi

        if ((in_endpoint == 0)); then
            continue
        fi

        # ----------------------------------------------------
        # listen
        # ----------------------------------------------------

        local listen_re='^[[:space:]]*listen[[:space:]]*=[[:space:]]*"([^"]*)"'
        if [[ "${line}" =~ ${listen_re} ]]; then

            listen="${BASH_REMATCH[1]}"

            continue
        fi

        # ----------------------------------------------------
        # remote
        # ----------------------------------------------------

        local remote_re='^[[:space:]]*remote[[:space:]]*=[[:space:]]*"([^"]*)"'
        if [[ "${line}" =~ ${remote_re} ]]; then

            remote="${BASH_REMATCH[1]}"

            continue
        fi

        # ----------------------------------------------------
        # network
        # ----------------------------------------------------

        if [[ "${line}" =~ ^[[:space:]]*network[[:space:]]*= ]]; then

            if [[ "${line}" =~ no_tcp[[:space:]]*=[[:space:]]*true ]] &&
               [[ "${line}" =~ use_udp[[:space:]]*=[[:space:]]*true ]]; then

                protocol="UDP"

            elif [[ "${line}" =~ no_tcp[[:space:]]*=[[:space:]]*false ]] &&
                 [[ "${line}" =~ use_udp[[:space:]]*=[[:space:]]*true ]]; then

                protocol="TCP+UDP"

            elif [[ "${line}" =~ no_tcp[[:space:]]*=[[:space:]]*false ]] &&
                 [[ "${line}" =~ use_udp[[:space:]]*=[[:space:]]*false ]]; then

                protocol="TCP"

            else
                protocol="自定义"
            fi

            continue
        fi

    done <"${CONF_FILE}"

    # 最后一条 endpoint
    if ((in_endpoint == 1)); then
        print_endpoint_row
    fi

    echo "------------------------------------------------------------------------------------------"

    log_info "当前共 ${count} 条转发规则。"

    echo
}


# ============================================================
# 删除指定规则
# ============================================================

delete_rule() {
    local rule_number
    local total
    local remaining

    local tmp_file
    local backup_file
    local confirm

    if [[ ! -f "${CONF_FILE}" ]]; then
        log_error "Realm 配置文件不存在。"
        return
    fi

    total="$(get_rule_count)"

    if ((total == 0)); then
        log_tip "当前没有可删除的规则。"
        return
    fi

    list_rules

    read -r \
        -p "请输入需要删除的规则编号: " \
        rule_number

    if [[ ! "${rule_number}" =~ ^[0-9]+$ ]]; then
        log_error "请输入正确的数字编号。"
        return
    fi

    if ((rule_number < 1 || rule_number > total)); then
        log_error "规则编号不存在。"
        return
    fi

    read -r \
        -p "确认删除规则 ${rule_number}？[y/N]: " \
        confirm

    if [[ ! "${confirm}" =~ ^[Yy]$ ]]; then
        log_tip "已取消。"
        return
    fi

    tmp_file="$(
        mktemp "${CONF_DIR}/.config.toml.XXXXXX"
    )"

    # --------------------------------------------------------
    # 删除指定 endpoint
    #
    # 使用简单 POSIX Awk，
    # 保证 mawk/gawk 兼容。
    # --------------------------------------------------------

    if ! awk -v target="${rule_number}" '
        BEGIN {
            endpoint = 0
            skip = 0
        }

        /^[[:space:]]*\[\[endpoints\]\][[:space:]]*$/ {
            endpoint++

            if (endpoint == target) {
                skip = 1
                next
            }

            skip = 0
            print
            next
        }

        skip == 1 && /^[[:space:]]*\[/ {
            skip = 0
            print
            next
        }

        skip == 0 {
            print
        }
    ' "${CONF_FILE}" >"${tmp_file}"; then

        log_error "处理 Realm 配置失败。"

        rm -f "${tmp_file}"

        return
    fi

    chmod 0644 "${tmp_file}"

    if ! backup_file="$(backup_config)"; then
        log_error "无法备份 Realm 配置。"

        rm -f "${tmp_file}"

        return
    fi

    mv -f "${tmp_file}" "${CONF_FILE}"

    # --------------------------------------------------------
    # 如果删除的是最后一条规则，
    # 恢复：
    #
    # endpoints = []
    # --------------------------------------------------------

    repair_endpoints_field

    remaining="$(get_rule_count)"

    # --------------------------------------------------------
    # 已无任何规则
    # --------------------------------------------------------

    if ((remaining == 0)); then

        stop_service

        rm -f "${backup_file}"

        echo

        log_info "规则 ${rule_number} 删除成功！"

        log_tip "当前已经没有转发规则，Realm 服务已停止。"

        return
    fi

    # --------------------------------------------------------
    # 还有其它规则
    # --------------------------------------------------------

    if restart_realm_checked; then

        rm -f "${backup_file}"

        log_info "规则 ${rule_number} 删除成功！"

        return
    fi

    # --------------------------------------------------------
    # 删除失败，恢复原配置
    # --------------------------------------------------------

    log_error "删除规则后 Realm 启动失败。"
    log_tip "正在恢复原配置..."

    mv -f "${backup_file}" "${CONF_FILE}"

    restart_realm_checked || true

    log_error "删除操作已自动回滚。"
}


# ============================================================
# 清空所有规则
# ============================================================

clear_rules() {
    local total
    local confirm

    local tmp_file
    local backup_file

    if [[ ! -f "${CONF_FILE}" ]]; then
        log_error "Realm 配置文件不存在。"
        return
    fi

    total="$(get_rule_count)"

    if ((total == 0)); then

        repair_endpoints_field

        stop_service

        log_tip "当前已经没有 Realm 转发规则。"

        return
    fi

    echo

    printf '%b\n' \
        "${RED}警告：此操作将删除全部 Realm 转发规则！${PLAIN}"

    echo

    read -r \
        -p "请输入 YES 确认清空全部规则: " \
        confirm

    if [[ "${confirm}" != "YES" ]]; then
        log_tip "已取消。"
        return
    fi

    tmp_file="$(
        mktemp "${CONF_DIR}/.config.toml.XXXXXX"
    )"

    # --------------------------------------------------------
    # 删除全部 [[endpoints]]
    # --------------------------------------------------------

    if ! awk '
        /^[[:space:]]*\[\[endpoints\]\][[:space:]]*$/ {
            skip = 1
            next
        }

        skip == 1 && /^[[:space:]]*\[/ {
            skip = 0
            print
            next
        }

        skip == 0 {
            print
        }
    ' "${CONF_FILE}" >"${tmp_file}"; then

        log_error "处理 Realm 配置失败。"

        rm -f "${tmp_file}"

        return
    fi

    chmod 0644 "${tmp_file}"

    if ! backup_file="$(backup_config)"; then
        log_error "无法备份 Realm 配置。"

        rm -f "${tmp_file}"

        return
    fi

    mv -f "${tmp_file}" "${CONF_FILE}"

    repair_endpoints_field

    stop_service

    rm -f "${backup_file}"

    echo

    log_info "所有 Realm 转发规则已清空。"

    log_tip "Realm 服务已停止。"
}


# ============================================================
# 查看 Realm 状态
# ============================================================

show_status() {
    local rule_count
    local init_label

    echo

    if ! realm_installed; then
        log_error "Realm 尚未安装。"
        return
    fi

    log_info "Realm 版本：$(get_current_version)"

    if [[ -f "${CONF_FILE}" ]]; then
        rule_count="$(get_rule_count)"
    else
        rule_count="0"
    fi

    log_info "转发规则：${rule_count} 条"

    echo

    init_label="$(get_init_label)"

    if ! service_exists; then
        log_error "Realm ${init_label} 服务不存在。"
        return
    fi

    # --------------------------------------------------------
    # 正常运行
    # --------------------------------------------------------

    if service_is_active; then

        printf '%b\n' \
            "${GREEN}● Realm 服务运行正常${PLAIN}"

        echo

        show_service_status_detail

        return
    fi

    # --------------------------------------------------------
    # 没规则时停止属于正常
    # --------------------------------------------------------

    if ((rule_count == 0)); then

        printf '%b\n' \
            "${YELLOW}● Realm 当前未运行${PLAIN}"

        echo

        log_tip "当前没有转发规则，因此 Realm 停止属于正常状态。"

        return
    fi

    # --------------------------------------------------------
    # 有规则但没运行
    # --------------------------------------------------------

    printf '%b\n' \
        "${RED}● Realm 服务运行异常${PLAIN}"

    echo

    show_service_status_detail

    show_recent_logs
}


# ============================================================
# 重启 Realm
# ============================================================

restart_realm() {
    local rule_count
    local init_label

    if ! realm_installed; then
        log_error "Realm 尚未安装。"
        return
    fi

    init_label="$(get_init_label)"

    if ! service_exists; then
        log_error "Realm ${init_label} 服务不存在。"
        return
    fi

    init_env

    rule_count="$(get_rule_count)"

    if ((rule_count == 0)); then

        stop_service

        log_tip "当前没有转发规则，无需启动 Realm。"

        return
    fi

    if restart_realm_checked; then
        log_info "Realm 服务已成功重启。"
    else
        log_error "Realm 服务重启失败。"
    fi
}


# ============================================================
# 在线升级 Realm
# ============================================================

update_realm() {
    local current_version
    local latest_version

    local tmp_dir
    local new_realm

    local backup_file
    local new_binary

    local confirm
    local rule_count

    if ! realm_installed; then
        log_error "Realm 尚未安装。"
        return
    fi

    if ! check_dependencies; then
        return
    fi

    init_env

    echo

    printf '%b\n' \
        "${BLUE}===========================================${PLAIN}"

    printf '%b\n' \
        "${BLUE}             Realm 在线升级${PLAIN}"

    printf '%b\n' \
        "${BLUE}===========================================${PLAIN}"

    echo

    current_version="$(get_current_version)"

    log_info "当前版本：${current_version}"

    log_info "正在查询 GitHub 最新版本..."

    if ! latest_version="$(get_latest_version)"; then
        log_error "获取 Realm 最新版本失败。"
        return
    fi

    log_info "最新版本：${latest_version}"

    # --------------------------------------------------------
    # 已是最新版
    # --------------------------------------------------------

    if [[ "${current_version}" == "${latest_version}" ]]; then

        # 顺便刷新服务配置
        if write_service_file; then
            reload_service_manager
        fi

        log_info "当前 Realm 已经是最新版本。"

        return
    fi

    echo

    printf '%b\n' \
        "${YELLOW}检测到不同版本：${PLAIN}"

    echo

    printf '  %s\n' "${current_version}"

    echo "       ↓"

    printf '  %s\n' "${latest_version}"

    echo

    read -r \
        -p "确认升级 Realm？[Y/n]: " \
        confirm

    confirm="${confirm:-y}"

    if [[ ! "${confirm}" =~ ^[Yy]$ ]]; then
        log_tip "已取消升级。"
        return
    fi

    # --------------------------------------------------------
    # 下载新版本
    # --------------------------------------------------------

    tmp_dir="$(mktemp -d)"
    ACTIVE_TMP_DIR="${tmp_dir}"

    log_info "正在下载 Realm ${latest_version}..."

    if ! new_realm="$(
        download_realm_release \
            "${latest_version}" \
            "${tmp_dir}"
    )"; then

        cleanup_active_tmp

        return
    fi

    log_info "新版本二进制检测通过。"

    # --------------------------------------------------------
    # 备份旧版本
    # --------------------------------------------------------

    backup_file="${REALM_BIN}.rollback"
    new_binary="${REALM_BIN}.new"

    rm -f "${backup_file}"
    rm -f "${new_binary}"

    if ! cp -a \
        "${REALM_BIN}" \
        "${backup_file}"; then

        log_error "无法备份当前 Realm。"

        cleanup_active_tmp

        return
    fi

    log_info "旧版本 Realm 已备份。"

    # --------------------------------------------------------
    # 安装新版本到临时文件
    # --------------------------------------------------------

    if ! install \
        -m 0755 \
        "${new_realm}" \
        "${new_binary}"; then

        log_error "新 Realm 二进制写入失败。"

        rm -f "${backup_file}"

        cleanup_active_tmp

        return
    fi

    # --------------------------------------------------------
    # 同目录原子替换
    # --------------------------------------------------------

    if ! mv -f \
        "${new_binary}" \
        "${REALM_BIN}"; then

        log_error "Realm 二进制替换失败。"

        cp -a \
            "${backup_file}" \
            "${REALM_BIN}"

        rm -f "${backup_file}"

        cleanup_active_tmp

        return
    fi

    cleanup_active_tmp

    # --------------------------------------------------------
    # 更新服务配置（失败时回滚新二进制并清理备份）
    # --------------------------------------------------------

    if ! write_service_file; then
        log_error "更新 Realm 服务配置失败，正在回滚旧版本二进制..."
        if cp -a "${backup_file}" "${new_binary}" && mv -f "${new_binary}" "${REALM_BIN}"; then
            rm -f "${backup_file}"
            log_info "已回滚至旧版本二进制。"
        else
            rm -f "${new_binary}"
            log_error "Realm 二进制回滚失败！旧版本备份保留在：${backup_file}"
        fi
        return
    fi

    reload_service_manager

    enable_service || true

    rule_count="$(get_rule_count)"

    # --------------------------------------------------------
    # 没有规则则不启动服务
    # --------------------------------------------------------

    if ((rule_count == 0)); then

        stop_service

        rm -f "${backup_file}"

        echo

        log_info "Realm 升级成功！"

        log_info "当前版本：$(get_current_version)"

        log_tip "当前没有转发规则，Realm 服务保持停止。"

        return
    fi

    # --------------------------------------------------------
    # 验证新版本
    # --------------------------------------------------------

    log_info "正在启动并验证新版本 Realm..."

    if restart_realm_checked; then

        rm -f "${backup_file}"

        echo

        log_info "Realm 升级成功！"

        log_info "当前版本：$(get_current_version)"

        return
    fi

    # --------------------------------------------------------
    # 新版本失败，自动回滚
    # --------------------------------------------------------

    echo

    log_error "新版本 Realm 启动失败。"

    log_tip "正在自动回滚旧版本..."

    if ! cp -a "${backup_file}" "${new_binary}" ||
       ! mv -f "${new_binary}" "${REALM_BIN}"; then

        rm -f "${new_binary}"

        log_error "Realm 二进制自动回滚失败！"

        log_error "旧版本位于：${backup_file}"

        return
    fi

    if restart_realm_checked; then

        echo

        log_info "Realm 已成功回滚旧版本。"

        log_info "当前版本：$(get_current_version)"

        rm -f "${backup_file}"

        return
    fi

    log_error "回滚旧版后 Realm 仍然无法启动。"

    log_error "旧版本备份保留在：${backup_file}"

    show_recent_logs
}


# ============================================================
# 卸载 Realm
# ============================================================

uninstall_realm() {
    local confirm

    detect_init_system || true

    echo

    printf '%b\n' \
        "${RED}=================================================${PLAIN}"

    printf '%b\n' \
        "${RED}                  危险操作${PLAIN}"

    printf '%b\n' \
        "${RED}=================================================${PLAIN}"

    echo

    echo "此操作将删除："

    echo

    echo "  ${REALM_BIN}"
    echo "  ${CONF_DIR}"
    echo "  ${SERVICE_FILE}"
    if [[ "${INIT_SYSTEM}" == "openrc" ]]; then
        echo "  ${OPENRC_LOG_FILE}"
    fi

    echo

    printf '%b\n' \
        "${RED}所有 Realm 配置和转发规则都会被删除！${PLAIN}"

    echo

    read -r \
        -p "请输入 YES 确认彻底卸载 Realm: " \
        confirm

    if [[ "${confirm}" != "YES" ]]; then
        log_tip "已取消卸载。"
        return
    fi

    stop_service

    disable_service

    rm -f -- "${SERVICE_FILE}"

    if [[ "${INIT_SYSTEM}" == "openrc" ]]; then
        rm -f -- "${OPENRC_LOG_FILE}"
        rm -f -- "${OPENRC_PID_FILE}"
    fi

    rm -f -- "${REALM_BIN}"

    rm -f -- "${REALM_BIN}.new"

    rm -f -- "${REALM_BIN}.rollback"

    # ========================================================
    # 高危操作保护
    #
    # 必须严格确认目录为 /etc/realm
    # 才允许执行 rm -rf。
    # ========================================================

    if [[ "${CONF_DIR}" == "/etc/realm" ]]; then

        rm -rf -- "${CONF_DIR}"

    else

        log_error "CONF_DIR 安全检查失败。"

        log_error "拒绝删除：${CONF_DIR}"

        return
    fi

    reload_service_manager

    reset_failed_service

    echo

    log_info "Realm 已彻底卸载。"
}


# ============================================================
# 主菜单
# ============================================================

show_menu() {
    local version
    local status
    local rule_count="0"

    clear 2>/dev/null || true

    if realm_installed; then
        version="$(get_current_version)"
    else
        version="未安装"
    fi

    if [[ -f "${CONF_FILE}" ]]; then
        rule_count="$(get_rule_count)"
    fi

    if service_exists &&
       service_is_active; then

        status="${GREEN}运行中${PLAIN}"

    else

        status="${YELLOW}未运行${PLAIN}"
    fi

    printf '%b\n' "${GREEN}"

    echo "=================================================="
    echo "             Realm 一键转发管理"
    echo "=================================================="

    printf '%b' "${PLAIN}"

    echo

    printf ' Realm 版本：%b\n' \
        "${GREEN}${version}${PLAIN}"

    printf ' 服务状态：%b\n' \
        "${status}"

    printf ' 转发规则：%s 条\n' \
        "${rule_count}"

    echo

    echo "  1. 安装 / 修复 Realm"

    echo

    echo "  2. 添加转发规则"
    echo "  3. 查看转发规则"
    echo "  4. 删除指定规则"
    echo "  5. 清空全部规则"

    echo

    echo "  6. 查看 Realm 状态"
    echo "  7. 重启 Realm"

    echo

    echo "  8. 在线升级 Realm"

    echo

    echo "  9. 卸载 Realm"

    echo

    echo "  0. 退出"

    echo

    echo "=================================================="
}


# ============================================================
# 帮助信息
# ============================================================

show_help() {
    cat <<'EOF'
Realm 一键转发管理脚本

用法:
  sh realm.sh          启动交互式管理菜单（需要 root 权限）
  sh realm.sh --help   显示此帮助信息

支持系统:
  - systemd Linux（Debian / Ubuntu / CentOS / Rocky / AlmaLinux 等）
  - Alpine Linux（OpenRC + musl）

支持架构:
  - x86_64 / amd64
  - aarch64 / arm64
  - armv7l / armv7

说明:
  - Alpine 未安装 Bash 时，以 root 运行 sh realm.sh 会自动安装 Bash 并切换执行。
  - Alpine 缺少依赖时会在安装 / 升级流程中自动通过 apk 安装。
  - OpenRC 服务位于 /etc/init.d/realm（加入 default 运行级别），日志位于 /var/log/realm.log。
  - systemd 服务位于 /etc/systemd/system/realm.service。
  - 配置文件位于 /etc/realm/config.toml。
EOF
}


# ============================================================
# Main
# ============================================================

main() {
    local choice

    case "${1:-}" in
        "")
            ;;

        -h | --help)
            show_help
            exit 0
            ;;

        *)
            log_error "不支持的参数：$1"
            log_tip "请使用 --help 查看用法，或直接运行脚本进入交互菜单。"
            exit 1
            ;;
    esac

    check_root

    while true; do

        show_menu

        if ! read -r \
            -p "请选择操作 [0-9]: " \
            choice; then
            echo
            log_info "已退出。"
            exit 0
        fi

        case "${choice}" in

            1)
                install_realm
                ;;

            2)
                add_rule
                ;;

            3)
                list_rules
                ;;

            4)
                delete_rule
                ;;

            5)
                clear_rules
                ;;

            6)
                show_status
                ;;

            7)
                restart_realm
                ;;

            8)
                update_realm
                ;;

            9)
                uninstall_realm
                ;;

            0)
                log_info "已退出。"
                exit 0
                ;;

            *)
                log_error "无效选项，请输入 0-9。"
                ;;
        esac

        echo

        read -r \
            -p "按 Enter 键继续..." \
            _ || true
    done
}


main "$@"
