#!/usr/bin/env bash

# ====================================================
# Nftables 端口转发管理工具 (全功能豪华版 V3)
# ====================================================

set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "❌ 错误: 此脚本必须以 root 权限运行。请使用 sudo 执行。" >&2
    exit 1
fi

if ! command -v nft &> /dev/null; then
    echo "❌ 错误: 未检测到 nftables。请先安装: apt install nftables 或 yum install nftables" >&2
    exit 1
fi

CONF_FILE="/etc/nftables.conf"
TMP_FILE=""
TMP_SAVE_FILE=""

cleanup_tmp() {
    [[ -n "${TMP_FILE:-}" && -f "${TMP_FILE}" ]] && rm -f -- "${TMP_FILE}"
    [[ -n "${TMP_SAVE_FILE:-}" && -f "${TMP_SAVE_FILE}" ]] && rm -f -- "${TMP_SAVE_FILE}"
    TMP_FILE=""
    TMP_SAVE_FILE=""
}
trap cleanup_tmp EXIT INT TERM

validate_ipv4() {
    local ip="$1"
    local octet
    local -a octets
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS='.' read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        (( 10#$octet >= 0 && 10#$octet <= 255 )) || return 1
    done
    return 0
}

validate_port_spec() {
    local spec="$1"
    local p1 p2
    if [[ "$spec" =~ ^[0-9]+$ ]]; then
        (( 10#$spec >= 1 && 10#$spec <= 65535 )) || return 1
        return 0
    elif [[ "$spec" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        p1="${BASH_REMATCH[1]}"
        p2="${BASH_REMATCH[2]}"
        (( 10#$p1 >= 1 && 10#$p2 <= 65535 && 10#$p1 < 10#$p2 )) || return 1
        return 0
    fi
    return 1
}

enable_ip_forward() {
    echo "[*] 正在确保系统 IPv4 转发已开启..."
    mkdir -p /etc/sysctl.d
    printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/99-ipforward.conf
    if ! sysctl -p /etc/sysctl.d/99-ipforward.conf > /dev/null 2>&1; then
        echo "⚠️  警告: 应用 net.ipv4.ip_forward 失败，请检查内核/容器权限。" >&2
    fi
}

enable_nft_service() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl enable --now nftables > /dev/null 2>&1 || echo "⚠️  警告: 无法通过 systemd 启用 nftables 服务，请手动确认开机自启。" >&2
    fi
}

flush_managed_tables() {
    if nft list table ip nat >/dev/null 2>&1; then
        nft delete table ip nat
    fi
    if nft list table inet port_forward >/dev/null 2>&1; then
        nft delete table inet port_forward
    fi
}

get_forward_inputs() {
    echo ""
    echo "请选择端口转发引擎模式："
    echo "  1) ip nat (静态模式: 使用 SNAT，适合内网转发，比如前置转发到IX)"
    echo "  2) inet port_forward (动态模式: 使用 Masquerade，适合本机动态获取 IP，比如IX转发到落地)"
    read -r -p "▶ 请选择 [1-2]: " FW_MODE || return 1

    if [[ "${FW_MODE}" != "1" && "${FW_MODE}" != "2" ]]; then
        echo "❌ 错误: 无效的选择，请输入 1 或 2。" >&2
        return 1
    fi

    RELAY_LAN_IP=""
    if [[ "${FW_MODE}" == "1" ]]; then
        read -r -p "▶ 请输入本机内网 IP (SNAT 伪装用, 例如 10.1.1.1): " RELAY_LAN_IP || return 1
        if ! validate_ipv4 "${RELAY_LAN_IP}"; then
            echo "❌ 错误: 本机内网 IPv4 格式无效。" >&2
            return 1
        fi
    fi

    read -r -p "▶ 请输入目标机器 IP (例如 1.1.1.1): " DEST_IP || return 1
    if ! validate_ipv4 "${DEST_IP}"; then
        echo "❌ 错误: 目标 IPv4 格式无效。" >&2
        return 1
    fi

    read -r -p "▶ 请输入需要转发的入口端口或范围 (例如 12345 或 12345-54321): " IN_PORT || return 1
    if ! validate_port_spec "${IN_PORT}"; then
        echo "❌ 错误: 入口端口或端口范围无效（范围 1-65535，且起始端口须小于结束端口）。" >&2
        return 1
    fi

    read -r -p "▶ 请输入目标机器接收的端口 (如与上面相同，请直接回车跳过): " OUT_PORT || return 1

    if [[ -z "${OUT_PORT}" ]]; then
        DNAT_TARGET="${DEST_IP}"
        SNAT_PORT_MATCH="${IN_PORT}"
    else
        if ! validate_port_spec "${OUT_PORT}"; then
            echo "❌ 错误: 目标端口或端口范围无效（范围 1-65535）。" >&2
            return 1
        fi
        if [[ "${IN_PORT}" == *"-"* && "${OUT_PORT}" != *"-"* ]]; then
            echo "⚠️  警告: 入口是一个端口范围，不支持映射到单一目标端口。已自动重置为等端口(1:1)转发。"
            DNAT_TARGET="${DEST_IP}"
            SNAT_PORT_MATCH="${IN_PORT}"
        elif [[ "${IN_PORT}" != *"-"* && "${OUT_PORT}" == *"-"* ]]; then
            echo "❌ 错误: 单一入口端口不能映射到目标端口范围。" >&2
            return 1
        else
            DNAT_TARGET="${DEST_IP}:${OUT_PORT}"
            SNAT_PORT_MATCH="${OUT_PORT}"
        fi
    fi
}

generate_rules() {
    if [[ "${FW_MODE}" == "1" ]]; then
        cat <<EOF
table ip nat {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        tcp dport ${IN_PORT} dnat to ${DNAT_TARGET}
        udp dport ${IN_PORT} dnat to ${DNAT_TARGET}
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip daddr ${DEST_IP} tcp dport ${SNAT_PORT_MATCH} snat to ${RELAY_LAN_IP}
        ip daddr ${DEST_IP} udp dport ${SNAT_PORT_MATCH} snat to ${RELAY_LAN_IP}
    }
}
EOF
    elif [[ "${FW_MODE}" == "2" ]]; then
        cat <<EOF
table inet port_forward {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        meta nfproto ipv4 tcp dport ${IN_PORT} dnat to ${DNAT_TARGET}
        meta nfproto ipv4 udp dport ${IN_PORT} dnat to ${DNAT_TARGET}
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip daddr ${DEST_IP} tcp dport ${SNAT_PORT_MATCH} masquerade
        ip daddr ${DEST_IP} udp dport ${SNAT_PORT_MATCH} masquerade
    }
}
EOF
    fi
}

save_rules() {
    local backup_file=""
    echo "[*] 正在持久化保存到 ${CONF_FILE} ..."
    TMP_SAVE_FILE=$(mktemp "${CONF_FILE}.tmp.XXXXXX")
    {
        printf '#!/usr/sbin/nft -f\n'
        printf 'flush ruleset\n\n'
        nft list ruleset
    } > "${TMP_SAVE_FILE}"

    if ! nft -c -f "${TMP_SAVE_FILE}" >/dev/null 2>&1; then
        echo "❌ 错误: 生成的持久化规则校验失败，未覆写 ${CONF_FILE}。" >&2
        rm -f -- "${TMP_SAVE_FILE}"
        TMP_SAVE_FILE=""
        return 1
    fi

    if [[ -f "${CONF_FILE}" ]]; then
        backup_file=$(mktemp "${CONF_FILE}.bak.XXXXXX")
        cp -p "${CONF_FILE}" "${backup_file}"
        echo "[*] 已备份原配置至 ${backup_file}"
    fi

    chmod 0644 "${TMP_SAVE_FILE}"
    mv -f "${TMP_SAVE_FILE}" "${CONF_FILE}"
    TMP_SAVE_FILE=""
}

while true; do
    echo ""
    echo "====================================================="
    echo "            Nftables 端口转发管理菜单            "
    echo "====================================================="
    echo "  1) 重置本工具转发并添加 (仅清空 ip nat / inet port_forward)"
    echo "  2) 在原有规则上增加转发 (追加模式，不影响现有业务)"
    echo "  3) 一键清空本工具转发规则 (保留其他系统防火墙表)"
    echo "  4) 查看当前生效的完整转发规则"
    echo "  5) 批量删除单条/多条规则 (按 Handle 编号精准删除)"
    echo "  0) 退出脚本"
    echo "====================================================="
    read -r -p "请输入选项 [0-5]: " CHOICE || break

    case "$CHOICE" in
        1)
            echo "-----------------------------------------------------"
            echo "⚠️  注意: 这将清空本工具管理的转发规则表 (ip nat / inet port_forward)，保留其他防火墙表。"
            read -r -p "确认继续吗？(y/N): " CONFIRM || continue
            if [[ "${CONFIRM,,}" == "y" ]]; then
                get_forward_inputs || continue
                TMP_FILE=$(mktemp)
                generate_rules > "${TMP_FILE}"
                if ! nft -c -f "${TMP_FILE}"; then
                    echo "❌ 错误: 生成的规则语法校验失败，未修改系统配置。" >&2
                    cleanup_tmp
                    continue
                fi
                enable_ip_forward
                flush_managed_tables
                nft -f "${TMP_FILE}"
                cleanup_tmp
                save_rules
                enable_nft_service
                echo "✅ 转发规则已成功重置并生效！"
            else
                echo "已取消操作。"
            fi
            ;;
        2)
            echo "-----------------------------------------------------"
            get_forward_inputs || continue
            TMP_FILE=$(mktemp)
            generate_rules > "${TMP_FILE}"
            if ! nft -c -f "${TMP_FILE}"; then
                echo "❌ 错误: 生成的规则语法校验失败，未修改系统配置。" >&2
                cleanup_tmp
                continue
            fi
            enable_ip_forward
            echo "[*] 正在追加规则到当前系统..."
            nft -f "${TMP_FILE}"
            cleanup_tmp
            save_rules
            enable_nft_service
            echo "✅ 转发规则已成功追加并保存！"
            ;;
        3)
            echo "-----------------------------------------------------"
            read -r -p "⚠️  确认清空本工具管理的转发规则表 (ip nat / inet port_forward)？(y/N): " CONFIRM || continue
            if [[ "${CONFIRM,,}" == "y" ]]; then
                flush_managed_tables
                save_rules
                echo "✅ 本工具管理的转发规则已清空（未影响其他防火墙表）。"
            else
                echo "已取消操作。"
            fi
            ;;
        4)
            echo "-----------------------------------------------------"
            echo "当前系统生效的规则集如下："
            echo "-----------------------------------------------------"
            set +e
            RULES=$(nft list ruleset 2>/dev/null)
            if [[ -z "$RULES" ]]; then
                echo "当前系统没有任何生效的规则。"
            else
                echo "$RULES"
            fi
            set -e
            ;;
        5)
            echo "-----------------------------------------------------"
            echo "当前规则列表及 Handle 编号："
            echo "-----------------------------------------------------"
            set +e
            RULES_WITH_HANDLE=$(nft -a list ruleset 2>/dev/null)
            if [[ -z "$RULES_WITH_HANDLE" ]]; then
                echo "当前系统没有任何生效的规则，无需删除。"
                set -e
                continue
            fi
            echo "$RULES_WITH_HANDLE"
            set -e
            echo "-----------------------------------------------------"

            # 简化协议族和表名的输入
            echo "请选择你要操作的表域："
            echo "  1) ip 协议族的 nat 表 (对应静态模式)"
            echo "  2) inet 协议族的 port_forward 表 (对应动态模式)"
            read -r -p "请输入 [1-2, 直接回车取消]: " TBL_CHOICE || continue

            [[ -z "$TBL_CHOICE" ]] && continue

            if [[ "$TBL_CHOICE" == "1" ]]; then
                D_FAM="ip"
                D_TAB="nat"
            elif [[ "$TBL_CHOICE" == "2" ]]; then
                D_FAM="inet"
                D_TAB="port_forward"
            else
                echo "❌ 无效的选择。"
                continue
            fi

            # 简化链名的输入
            echo "请选择你要操作的链 (方向)："
            echo "  1) prerouting (入站，即入口端口转发规则)"
            echo "  2) postrouting (出站，即回程 SNAT/伪装规则)"
            read -r -p "请输入 [1-2]: " CHN_CHOICE || continue

            if [[ "$CHN_CHOICE" == "1" ]]; then
                D_CHN="prerouting"
            elif [[ "$CHN_CHOICE" == "2" ]]; then
                D_CHN="postrouting"
            else
                echo "❌ 无效的选择。"
                continue
            fi

            # 批量输入 Handle 进行循环删除（使用数组避免通配符展开）
            read -r -p "请输入要删除的 Handle 编号 (多个编号用空格隔开，如 '5 8 12'): " D_HANS || continue
            [[ -z "$D_HANS" ]] && continue

            read -r -a HANDLE_LIST <<< "$D_HANS"
            SUCCESS_COUNT=0
            for H in "${HANDLE_LIST[@]}"; do
                if [[ ! "$H" =~ ^[0-9]+$ ]]; then
                    echo "❌ 跳过非法 Handle 编号: $H"
                    continue
                fi
                if nft delete rule "$D_FAM" "$D_TAB" "$D_CHN" handle "$H" 2>/dev/null; then
                    echo "✅ 成功删除 Handle $H"
                    ((SUCCESS_COUNT += 1))
                else
                    echo "❌ 删除 Handle $H 失败 (可能编号不存在或输入有误)"
                fi
            done

            # 只要成功删除了至少一条规则，就触发持久化保存
            if [[ "$SUCCESS_COUNT" -gt 0 ]]; then
                save_rules
            fi
            ;;
        0)
            echo "退出程序。Bye!"
            exit 0
            ;;
        *)
            echo "❌ 无效的选项，请输入 0-5 之间的数字。"
            ;;
    esac
done
