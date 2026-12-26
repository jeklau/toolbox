#!/usr/bin/env bash

# ==============================================================================
# 脚本名称: restore_ssh_password.sh
# 功能描述: 修改 root 密码并启用 SSH 密码登录模式
# 安全警告: 此脚本会降低系统安全性，请确保在受控环境下使用
# 编写环境: Bash 4.0+（Linux systemd / OpenRC / SysVinit）
# ==============================================================================

# 严格模式：出错即停止，变量未定义报错，管道错误传播
set -euo pipefail
IFS=$'\n\t'

# --- 变量定义 ---
readonly SSH_CONFIG="/etc/ssh/sshd_config"
readonly SSH_DROPIN_DIR="/etc/ssh/sshd_config.d"
readonly SSH_DROPIN_FILE="${SSH_DROPIN_DIR}/00-restore-ssh-password.conf"
BACKUP_FILE=""
DROPIN_CREATED=false
DROPIN_BACKUP=""

# --- 函数定义 ---

log_info() {
    printf "\e[32m[INFO]\e[0m %s\n" "$1"
}

log_warn() {
    printf "\e[33m[WARN]\e[0m %s\n" "$1"
}

log_error() {
    printf "\e[31m[ERROR]\e[0m %s\n" "$1" >&2
}

check_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        log_error "此脚本必须以 root 用户权限运行。"
        exit 1
    fi
}

backup_config() {
    local ts
    ts=$(date +%F_%H-%M-%S)
    if [[ -f "${SSH_CONFIG}" ]]; then
        BACKUP_FILE="${SSH_CONFIG}.bak.${ts}"
        cp -p "${SSH_CONFIG}" "${BACKUP_FILE}"
        log_info "已备份 SSH 配置至: ${BACKUP_FILE}"
    else
        log_error "未找到 SSH 配置文件: ${SSH_CONFIG}"
        exit 1
    fi
    if [[ -f "${SSH_DROPIN_FILE}" ]]; then
        DROPIN_BACKUP="${SSH_DROPIN_FILE}.bak.${ts}"
        cp -p "${SSH_DROPIN_FILE}" "${DROPIN_BACKUP}"
    fi
}

rollback_config() {
    log_warn "正在回滚 SSH 配置..."
    if [[ -n "${BACKUP_FILE}" && -f "${BACKUP_FILE}" ]]; then
        cp -p "${BACKUP_FILE}" "${SSH_CONFIG}"
    fi
    if [[ -n "${DROPIN_BACKUP}" && -f "${DROPIN_BACKUP}" ]]; then
        cp -p "${DROPIN_BACKUP}" "${SSH_DROPIN_FILE}"
    elif [[ "${DROPIN_CREATED}" = true ]]; then
        rm -f "${SSH_DROPIN_FILE}"
    fi
    log_info "已恢复原 SSH 配置。"
}

update_sshd_config() {
    local key="$1"
    local value="$2"
    local tmp_cfg

    tmp_cfg=$(mktemp "${SSH_CONFIG}.tmp.XXXXXX")
    # 仅修改第一个 Match 块之前的顶层指令，避免破坏 Match 块内配置
    awk -v k="${key}" -v v="${value}" '
        BEGIN { in_match = 0; replaced = 0 }
        /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/ {
            if (!in_match && !replaced) {
                print k " " v
                replaced = 1
            }
            in_match = 1
            print
            next
        }
        !in_match && $0 ~ ("^[[:space:]]*#?[[:space:]]*" k "([[:space:]]+|=)") {
            if (!replaced) {
                print k " " v
                replaced = 1
            }
            next
        }
        { print }
        END {
            if (!replaced) {
                print k " " v
            }
        }
    ' "${SSH_CONFIG}" > "${tmp_cfg}"
    chmod --reference="${SSH_CONFIG}" "${tmp_cfg}" 2>/dev/null || chmod 644 "${tmp_cfg}"
    mv -f "${tmp_cfg}" "${SSH_CONFIG}"
    log_info "设置 ${key} 为 ${value}"
}

write_dropin_if_included() {
    # 现代云镜像（如 Ubuntu 22.04/24.04 的 50-cloud-init.conf）会在 sshd_config 顶部 Include drop-in，
    # OpenSSH 采用先匹配生效（first-match-wins），因此写入 00- 前缀高优先级 drop-in 防止被覆盖。
    if [[ -d "${SSH_DROPIN_DIR}" ]] && grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "${SSH_CONFIG}"; then
        cat > "${SSH_DROPIN_FILE}" <<'EOF'
# Managed by restore_ssh_password.sh (overrides cloud-init drop-ins)
PasswordAuthentication yes
PermitRootLogin yes
PubkeyAuthentication yes
EOF
        chmod 644 "${SSH_DROPIN_FILE}"
        DROPIN_CREATED=true
        log_info "已写入高优先级配置: ${SSH_DROPIN_FILE}"
    fi
}

restart_ssh_service() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        if systemctl list-unit-files --no-legend ssh.service 2>/dev/null | grep -q '^ssh\.service'; then
            systemctl restart ssh
            return 0
        elif systemctl list-unit-files --no-legend sshd.service 2>/dev/null | grep -q '^sshd\.service'; then
            systemctl restart sshd
            return 0
        elif systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null; then
            return 0
        fi
    elif command -v rc-service >/dev/null 2>&1; then
        if [[ -x /etc/init.d/sshd ]]; then
            rc-service sshd restart
            return 0
        elif [[ -x /etc/init.d/ssh ]]; then
            rc-service ssh restart
            return 0
        fi
    elif command -v service >/dev/null 2>&1; then
        if [[ -x /etc/init.d/ssh ]]; then
            service ssh restart
            return 0
        elif [[ -x /etc/init.d/sshd ]]; then
            service sshd restart
            return 0
        fi
    fi

    log_error "未找到支持的服务管理器或 ssh/sshd 服务，请手动重启 sshd。"
    return 1
}

apply_changes() {
    log_info "正在校验 SSH 配置语法..."
    if ! sshd -t; then
        log_error "SSH 配置语法校验失败！"
        rollback_config
        return 1
    fi

    log_info "正在重启 SSH 服务..."
    if ! restart_ssh_service; then
        rollback_config
        return 1
    fi
    log_info "配置已成功应用。"
}

# --- 主逻辑 ---

main() {
    check_root

    if ! command -v sshd >/dev/null 2>&1; then
        log_error "未找到 sshd 命令，请确认已安装 openssh-server。"
        exit 1
    fi

    echo "------------------------------------------------"
    log_warn "该脚本将修改 root 密码并开启密码登录权限。"
    echo "------------------------------------------------"

    # 交互式安全获取密码，避免在 history 中留下明文
    read -rsp "请输入新的 root 密码: " NEW_PASS
    echo
    if [[ -z "${NEW_PASS}" ]]; then
        log_error "密码不能为空，操作终止。"
        exit 1
    fi

    read -rsp "请再次输入密码以确认: " CONFIRM_PASS
    echo

    if [[ "${NEW_PASS}" != "${CONFIRM_PASS}" ]]; then
        log_error "两次输入的密码不一致，操作终止。"
        exit 1
    fi

    # 1. 备份并修改 SSH 配置，先通过 sshd -t 校验再修改密码并重启
    backup_config

    log_info "正在调整 sshd_config 参数..."
    update_sshd_config "PasswordAuthentication" "yes"
    update_sshd_config "PermitRootLogin" "yes"
    update_sshd_config "PubkeyAuthentication" "yes"
    write_dropin_if_included

    # 2. 先校验配置语法，通过后再更新 root 密码并重启服务
    log_info "正在预检 SSH 配置语法..."
    if ! sshd -t; then
        log_error "SSH 配置语法校验失败，未修改 root 密码！"
        rollback_config
        exit 1
    fi

    log_info "正在修改 root 用户密码..."
    printf 'root:%s\n' "${NEW_PASS}" | chpasswd

    # 3. 应用配置并重启 SSH
    apply_changes

    log_info "完成！请新开终端测试密码登录 root 账户，确认无误后再关闭当前会话。"
}

# 触发主逻辑
main "$@"
