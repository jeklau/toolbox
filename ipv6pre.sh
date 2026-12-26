#!/usr/bin/env bash
set -u

# ---------- 权限与命令可用性检查 ----------
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then
        SUDO="sudo"
    else
        echo "错误：当前不是 root，且系统未安装 sudo。" >&2
        echo "解决：要么切换 root 运行；要么安装 sudo（Debian/Ubuntu: apt update && apt install -y sudo）。" >&2
        exit 1
    fi
fi

# 选择 ping 命令（优先 ping6；没有则用 ping -6）
PING_CMD=""
PING_MODE=""
if command -v ping6 >/dev/null 2>&1; then
    PING_CMD="ping6"
    PING_MODE="ping6"
elif command -v ping >/dev/null 2>&1; then
    PING_CMD="ping"
    PING_MODE="ping-6"
else
    echo "错误：未找到 ping6 或 ping 命令。请安装 iputils-ping。" >&2
    exit 1
fi

declare -a ip_array=()
interface_name=""
temp_file=""
temp_progress_file=""
err_file=""

# 校验合法 IPv6 地址（支持 :: 压缩的短地址，如 2606:4700::1）
is_valid_ipv6() {
    local addr="$1"
    local left right part count=0
    local -a left_parts=() right_parts=() all_parts=()

    [[ -n "$addr" && "$addr" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ "$addr" == *:* ]] || return 1
    # 不能包含 ::: 或超过一个 ::
    [[ "$addr" != *:::* ]] || return 1
    local stripped="${addr//::/}"
    if (( (${#addr} - ${#stripped}) > 2 )); then
        return 1
    fi

    if [[ "$addr" == *::* ]]; then
        left="${addr%%::*}"
        right="${addr#*::}"
        [[ "$left" != :* && "$left" != *: ]] || return 1
        [[ "$right" != :* && "$right" != *: ]] || return 1
        if [[ -n "$left" ]]; then
            IFS=':' read -r -a left_parts <<< "$left"
        fi
        if [[ -n "$right" ]]; then
            IFS=':' read -r -a right_parts <<< "$right"
        fi
        count=$(( ${#left_parts[@]} + ${#right_parts[@]} ))
        (( count < 8 )) || return 1
        all_parts=("${left_parts[@]}" "${right_parts[@]}")
    else
        [[ "$addr" != :* && "$addr" != *: ]] || return 1
        IFS=':' read -r -a all_parts <<< "$addr"
        (( ${#all_parts[@]} == 8 )) || return 1
    fi

    for part in "${all_parts[@]}"; do
        [[ "$part" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
    done
    return 0
}

# 展开任意合法 IPv6（含 :: 零压缩）并输出前 4 段 (/64 前缀)
expand_ipv6_prefix64() {
    local addr="$1"
    local left right missing i
    local -a left_parts=() right_parts=() full_parts=()

    is_valid_ipv6 "$addr" || return 1

    if [[ "$addr" == *::* ]]; then
        left="${addr%%::*}"
        right="${addr#*::}"
        if [[ -n "$left" ]]; then
            IFS=':' read -r -a left_parts <<< "$left"
        fi
        if [[ -n "$right" ]]; then
            IFS=':' read -r -a right_parts <<< "$right"
        fi
        missing=$(( 8 - ${#left_parts[@]} - ${#right_parts[@]} ))
        full_parts=("${left_parts[@]}")
        for (( i=0; i<missing; i++ )); do
            full_parts+=("0")
        done
        full_parts+=("${right_parts[@]}")
    else
        IFS=':' read -r -a full_parts <<< "$addr"
    fi

    printf '%s:%s:%s:%s\n' "${full_parts[0]}" "${full_parts[1]}" "${full_parts[2]}" "${full_parts[3]}"
}

rand_u16() {
    printf '%x' $(( ((RANDOM & 1) << 15) | RANDOM ))
}

ping_ipv6() {
    local src_ip="$1"
    local target_ipv6="$2"
    local out_file="$3"

    local ping_output

    if [ "$PING_MODE" = "ping6" ]; then
        ping_output=$($PING_CMD -I "$src_ip" -i 0.3 -c 30 "$target_ipv6" 2>&1)
        # 回退：部分实现 -I 不能接源地址
        if echo "$ping_output" | grep -qiE 'invalid argument|unknown|bind|Cannot assign requested address|bad address|cannot assign|Usage:'; then
            ping_output=$($PING_CMD -I "$interface_name" -S "$src_ip" -i 0.3 -c 30 "$target_ipv6" 2>&1)
        fi
    else
        # ping -6
        ping_output=$($PING_CMD -6 -I "$src_ip" -i 0.3 -c 30 "$target_ipv6" 2>&1)
        if echo "$ping_output" | grep -qiE 'invalid argument|unknown|bind|Cannot assign requested address|bad address|cannot assign|Usage:'; then
            ping_output=$($PING_CMD -6 -I "$interface_name" -S "$src_ip" -i 0.3 -c 30 "$target_ipv6" 2>&1)
        fi
    fi

    local loss
    loss=$(echo "$ping_output" | grep -oE '[0-9]+(\.[0-9]+)?% packet loss' | awk '{print $1}' | head -n 1)

    # 无有效统计则跳过
    if [ -z "${loss:-}" ]; then
        return
    fi

    # 100% 丢包跳过
    if [ "$loss" = "100%" ] || [ "$loss" = "100.0%" ]; then
        return
    fi

    # 取 avg RTT
    local avg
    avg=$(echo "$ping_output" | awk -F'=' '/rtt|round-trip/ {print $2}' | awk -F'/' '{print $2}' | head -n 1)

    [ -z "${avg:-}" ] && return
    echo "$src_ip $avg" >> "$out_file"
}

cleanup() {
    local pids
    pids=$(jobs -pr 2>/dev/null || true)
    if [ -n "$pids" ]; then
        # shellcheck disable=SC2086
        kill $pids 2>/dev/null || true
        wait 2>/dev/null || true
    fi
    if [ -n "${interface_name:-}" ] && [ "${#ip_array[@]}" -gt 0 ]; then
        local src_ip
        for src_ip in "${ip_array[@]}"; do
            $SUDO ip -6 addr del "$src_ip"/64 dev "$interface_name" 2>/dev/null || true
        done
    fi
    [ -n "${temp_file:-}" ] && [ -f "$temp_file" ] && rm -f "$temp_file"
    [ -n "${temp_progress_file:-}" ] && [ -f "$temp_progress_file" ] && rm -f "$temp_progress_file"
    [ -n "${err_file:-}" ] && [ -f "$err_file" ] && rm -f "$err_file"
}

print_progress_bar() {
    local -i current=$1
    local -i total=$2
    local -i filled=$((current * 60 / total))
    local -i empty=$((60 - filled))
    local bars="" spaces=""
    if (( filled > 0 )); then
        bars=$(printf "%${filled}s" "" | tr ' ' '|')
    fi
    if (( empty > 0 )); then
        spaces=$(printf "%${empty}s" "")
    fi
    local percent=$((current * 100 / total))
    printf "\r[%s%s] %d%% (%d/%d)" "${bars}" "${spaces}" "${percent}" "${current}" "${total}"
}

start_time=$(date +%s)
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------- 获取默认 IPv6 网卡与前缀 ----------
interface_name=$(ip -6 route | awk '/^default/ {for (i=1; i<=NF; i++) if ($i == "dev") {print $(i+1); exit}}')
if [ -z "${interface_name:-}" ]; then
    echo "未找到默认 IPv6 路由对应的网卡（ip -6 route default）。" >&2
    exit 1
fi

current_ipv6=$(ip -6 addr show "$interface_name" | awk '/inet6/ && $2 !~ /^fe80:/ {split($2, a, "/"); print a[1]; exit}')
if [ -z "${current_ipv6:-}" ]; then
    echo "未在网卡 $interface_name 上找到全局 IPv6（非 fe80::/10）。" >&2
    exit 1
fi

current_prefix=$(expand_ipv6_prefix64 "$current_ipv6") || {
    echo "无法解析当前 IPv6 的 /64 前缀: $current_ipv6" >&2
    exit 1
}

echo ""
echo "网卡当前配置的IPv6： $current_ipv6"
echo "分配该虚拟机的IPv6： $current_prefix::/64"
echo ""

if ! read -r -p "请输入你要检测的对端IPv6: " target_ipv6; then
    echo "读取输入失败。" >&2
    exit 1
fi
if ! is_valid_ipv6 "$target_ipv6"; then
    echo "你输入的这个 IPv6 地址格式无效。" >&2
    exit 1
fi

if ! read -r -p "请输入你要测试多少个IPv6（1-5000，建议512M机型小于500个）: " ipv6_num; then
    echo "读取输入失败。" >&2
    exit 1
fi
if ! [[ "$ipv6_num" =~ ^[0-9]+$ ]]; then
    echo "数量必须是数字。" >&2
    exit 1
fi
if [ "$ipv6_num" -lt 1 ] || [ "$ipv6_num" -gt 5000 ]; then
    echo "数量必须在 1 到 5000 之间。" >&2
    exit 1
fi

declare -A used_ip_addrs
used_ip_addrs["$current_ipv6"]=1

echo ""
echo "在 $current_prefix::/64 中生成$ipv6_num个IPv6进行检测 请等待任务完成"

current_count=0
err_file=$(mktemp)

# 最大重试次数，避免无限卡死（可按需调大）
max_tries=$((ipv6_num * 300))
tries=0
first_err_printed=0

for (( i=0; i<ipv6_num; i++ )); do
    while : ; do
        ((tries += 1))
        if [ "$tries" -gt "$max_tries" ]; then
            echo ""
            echo "错误：生成IPv6阶段连续失败，已超过最大重试次数（$max_tries）。" >&2
            echo "最近一次错误信息如下：" >&2
            tail -n 1 "$err_file" 2>/dev/null || true
            echo ""
            echo "常见原因："
            echo "1) 你的环境不允许在网卡上随意添加大量 IPv6（云厂商/安全策略限制）。"
            echo "2) 该地址段并不是你真正可用的 /64（仅有单个地址或非 /64）。"
            echo "3) 容器环境缺少 NET_ADMIN 能力。"
            exit 1
        fi

        random_part="$(rand_u16):$(rand_u16):$(rand_u16):$(rand_u16)"
        test_ipv6="$current_prefix:$random_part"

        if [ -z "${used_ip_addrs[$test_ipv6]+x}" ]; then
            # 关键：这里不再吞掉错误，而是记录下来，便于定位
            if $SUDO ip -6 addr add "$test_ipv6"/64 dev "$interface_name" 2>>"$err_file"; then
                used_ip_addrs["$test_ipv6"]=1
                ip_array+=("$test_ipv6")
                ((current_count += 1))
                print_progress_bar "$current_count" "$ipv6_num"
                break
            else
                # 第一次失败给一个明显提示（避免用户认为卡死）
                if [ "$first_err_printed" -eq 0 ]; then
                    first_err_printed=1
                    echo ""
                    echo "提示：添加IPv6失败，正在重试生成（已记录错误原因）。若持续失败将自动退出并打印原因。"
                    echo -ne "\r"
                fi
                continue
            fi
        fi
    done
done

echo ""
sleep 2

temp_file=$(mktemp)

# 动态并发（至少 1，最多 200）
total_jobs=${#ip_array[@]}
quarter_jobs=$(( (total_jobs + 3) / 4 ))
parallel_jobs=$quarter_jobs
if [ "$parallel_jobs" -lt 1 ]; then parallel_jobs=1; fi
if [ "$parallel_jobs" -gt 200 ]; then parallel_jobs=200; fi

completed_jobs=0
temp_progress_file=$(mktemp)

echo
echo "对$total_jobs个IPv6进行Ping测试中 请等待任务完成"
print_progress_bar "$completed_jobs" "$total_jobs"

{
    for src_ip in "${ip_array[@]}"; do
        (
            ping_ipv6 "$src_ip" "$target_ipv6" "$temp_file"
            # 只删一次，静默错误
            $SUDO ip -6 addr del "$src_ip"/64 dev "$interface_name" 2>/dev/null || true
            echo >> "$temp_progress_file"
        ) &

        if (( $(jobs -pr | wc -l) >= parallel_jobs )); then
            wait -n
            completed_jobs=$(wc -l < "$temp_progress_file")
            print_progress_bar "$completed_jobs" "$total_jobs"
        fi
    done
    wait
}

completed_jobs=$(wc -l < "$temp_progress_file")
print_progress_bar "$completed_jobs" "$total_jobs"
echo ""

echo "====================================================="
echo "IPv6                                     Average"
sort -k2 -n "$temp_file" | head -n 10 | while read -r line; do
    ipv6=$(echo "$line" | awk '{print $1}')
    rtt=$(echo "$line" | awk '{print $2}')
    printf "%-40s %s ms\n" "$ipv6" "$rtt"
done
echo "====================================================="

end_time=$(date +%s)
elapsed_time=$((end_time - start_time))
echo "脚本总耗时: $elapsed_time 秒。"
