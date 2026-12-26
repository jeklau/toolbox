#!/usr/bin/env bash

set -euo pipefail

# ================= 配置区 =================
# 推荐通过环境变量或权限为 0600 的配置文件（默认 /etc/cf-ddns.conf）提供凭据，
# 避免将真实 API Token 直接写入受版本控制的脚本文件。
CF_DDNS_CONF="${CF_DDNS_CONF:-/etc/cf-ddns.conf}"
if [[ -f "$CF_DDNS_CONF" ]]; then
    conf_perm=$(stat -c '%a' "$CF_DDNS_CONF" 2>/dev/null || stat -f '%Lp' "$CF_DDNS_CONF" 2>/dev/null || echo "")
    if [[ -n "$conf_perm" && "$conf_perm" != "600" && "$conf_perm" != "400" ]]; then
        echo "警告: 配置文件 $CF_DDNS_CONF 权限为 ${conf_perm}，建议执行 chmod 600 \"$CF_DDNS_CONF\"。" >&2
    fi
    # 仅解析 KEY=VALUE 键值，不执行任意 shell 代码
    while IFS='=' read -r k v || [[ -n "${k:-}" ]]; do
        [[ -z "$k" || "$k" =~ ^[[:space:]]*# ]] && continue
        k="${k//[[:space:]]/}"
        v="${v%$'\r'}"
        v="${v#\"}" ; v="${v%\"}"
        v="${v#\'}" ; v="${v%\'}"
        case "$k" in
            CF_TOKEN)    CF_TOKEN="${CF_TOKEN:-$v}" ;;
            ZONE_ID)     ZONE_ID="${ZONE_ID:-$v}" ;;
            RECORD_NAME) RECORD_NAME="${RECORD_NAME:-$v}" ;;
        esac
    done < "$CF_DDNS_CONF"
fi

CF_TOKEN="${CF_TOKEN:-在这里填入你的_API_Token}"
ZONE_ID="${ZONE_ID:-在这里填入你的_Zone_ID}"
RECORD_NAME="${RECORD_NAME:-nat.yourdomain.com}"  # 你要解析的完整域名
# ==========================================

for cmd in curl jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "错误: 缺少必要命令 $cmd，请先安装。" >&2
        exit 1
    fi
done

if [[ -z "$CF_TOKEN" || "$CF_TOKEN" == *"在这里填入"* || -z "$ZONE_ID" || "$ZONE_ID" == *"在这里填入"* || -z "$RECORD_NAME" || "$RECORD_NAME" == "nat.yourdomain.com" ]]; then
    echo "错误: 请先配置有效的 CF_TOKEN、ZONE_ID 和 RECORD_NAME（推荐写入 /etc/cf-ddns.conf 或通过环境变量传入）。" >&2
    exit 1
fi

if [[ ! "$ZONE_ID" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "错误: ZONE_ID 格式无效。" >&2
    exit 1
fi

if [[ ! "$RECORD_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    echo "错误: RECORD_NAME 域名格式无效: $RECORD_NAME" >&2
    exit 1
fi

is_valid_ipv4() {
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

cf_api() {
    local method="$1"
    local url="$2"
    local data="${3:-}"
    # 通过 stdin 传入 Authorization 请求头，避免 Token 暴露在 ps / /proc/<pid>/cmdline 中
    if [[ -n "$data" ]]; then
        printf 'header = "Authorization: Bearer %s"\nheader = "Content-Type: application/json"\n' "$CF_TOKEN" \
            | curl --fail --silent --show-error --connect-timeout 10 --max-time 20 \
                -X "$method" -K - --data "$data" "$url"
    else
        printf 'header = "Authorization: Bearer %s"\nheader = "Content-Type: application/json"\n' "$CF_TOKEN" \
            | curl --fail --silent --show-error --connect-timeout 10 --max-time 20 \
                -X "$method" -K - "$url"
    fi
}

# 强制通过 IPv4 获取当前 VPS 的真实公网 IP
CURRENT_IP=""
for ip_url in "https://api.ip.sb/ip" "https://api.ipify.org"; do
    candidate=$(curl --fail --silent --show-error -4 --connect-timeout 10 --max-time 15 "$ip_url" 2>/dev/null | tr -d '[:space:]' || true)
    if is_valid_ipv4 "$candidate"; then
        CURRENT_IP="$candidate"
        break
    fi
done

if [[ -z "$CURRENT_IP" ]]; then
    echo "错误: 无法获取有效的当前 IPv4 地址，请检查网络。" >&2
    exit 1
fi

# 获取 Cloudflare 上该域名的记录 ID 和当前 IP
RECORD_INFO=$(cf_api GET "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records?type=A&name=${RECORD_NAME}") || {
    echo "错误: 请求 Cloudflare API 查询记录失败。" >&2
    exit 1
}

API_OK=$(jq -r '.success // false' <<< "$RECORD_INFO" 2>/dev/null || echo "false")
if [[ "$API_OK" != "true" ]]; then
    echo "错误: Cloudflare API 返回失败:" >&2
    echo "$RECORD_INFO" >&2
    exit 1
fi

RECORD_ID=$(jq -r '.result[0].id // empty' <<< "$RECORD_INFO" 2>/dev/null || true)
CF_IP=$(jq -r '.result[0].content // empty' <<< "$RECORD_INFO" 2>/dev/null || true)

if [[ -z "$RECORD_ID" || "$RECORD_ID" == "null" ]]; then
    echo "错误: 未在 Cloudflare 找到记录，请先去后台手动创建一条名为 $RECORD_NAME 的 A 记录。" >&2
    exit 1
fi

# 判断 IP 是否变化，如果没变则退出
if [[ "$CURRENT_IP" == "$CF_IP" ]]; then
    echo "IP 未改变 ($CURRENT_IP)，无需更新。"
    exit 0
fi

# 安全构造 JSON 负载并执行更新
PAYLOAD=$(jq -n \
    --arg name "$RECORD_NAME" \
    --arg content "$CURRENT_IP" \
    '{type: "A", name: $name, content: $content, ttl: 120, proxied: false}')

UPDATE_RESULT=$(cf_api PUT "https://api.cloudflare.com/client/v4/zones/${ZONE_ID}/dns_records/${RECORD_ID}" "$PAYLOAD") || {
    echo "错误: 请求 Cloudflare API 更新记录失败。" >&2
    exit 1
}

SUCCESS=$(jq -r '.success // false' <<< "$UPDATE_RESULT" 2>/dev/null || echo "false")

if [[ "$SUCCESS" == "true" ]]; then
    echo "DDNS 更新成功！新 IP: $CURRENT_IP"
else
    echo "DDNS 更新失败！" >&2
    echo "$UPDATE_RESULT" >&2
    exit 1
fi
