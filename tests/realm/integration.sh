#!/bin/bash
# Destructive integration test: run only in disposable CI containers/VMs.
set -euo pipefail

[[ ${REALM_TEST_ENV:-} == disposable && $EUID -eq 0 ]] || {
    echo 'This test requires root and REALM_TEST_ENV=disposable.' >&2
    exit 1
}
[[ ! -e /etc/realm && ! -e /usr/local/bin/realm ]] || {
    echo 'Refusing to replace an existing realm installation.' >&2
    exit 1
}

init=$1
repo=$(cd "$(dirname "$0")/../.." && pwd)
scratch=$(mktemp -d)
export REALM_TEST_SCRATCH=$scratch
mkdir -p "$scratch/bin"

diagnostics() {
    local code=$?
    if [[ $code -ne 0 ]]; then
        for f in "$scratch"/*.log; do
            [[ -f "$f" ]] || continue
            echo "===== $f ====="
            cat "$f" || true
        done
        if [[ $init == openrc ]]; then
            echo "===== /var/log/realm.log ====="
            cat /var/log/realm.log 2>/dev/null || true
            rc-service realm status 2>/dev/null || true
        else
            /usr/bin/journalctl -u realm --no-pager -n 60 2>/dev/null || true
            /usr/bin/systemctl status realm --no-pager -l 2>/dev/null || true
        fi
    fi
    rm -rf -- "$scratch"
    exit "$code"
}
trap diagnostics EXIT

run_menu() {
    local log_file=$1
    bash "$repo/realm.sh" >"$log_file" 2>&1
}

active() {
    if [[ $init == openrc ]]; then
        rc-service realm status >/dev/null 2>&1
    else
        systemctl is-active --quiet realm
    fi
}

# ------------------------------------------------------------------
# 1. Clean installation (0 rules => installed, enabled, stays stopped)
# ------------------------------------------------------------------
if [[ $init == openrc ]]; then
    # Verify Alpine starts without curl/openrc and realm.sh auto-installs them.
    if command -v curl >/dev/null 2>&1; then
        echo 'Expected curl to be absent before realm.sh install' >&2
        exit 1
    fi
    if command -v rc-service >/dev/null 2>&1; then
        echo 'Expected rc-service to be absent before realm.sh install' >&2
        exit 1
    fi
else
    [[ -d /run/systemd/system ]]
    systemctl show --property=Version
fi

run_menu "$scratch/install.log" <<'EOF'
1

0
EOF

[[ -x /usr/local/bin/realm ]]
[[ -f /etc/realm/config.toml ]]
grep -Eq '^[[:space:]]*endpoints[[:space:]]*=[[:space:]]*\[\]' /etc/realm/config.toml

if [[ $init == openrc ]]; then
    command -v curl >/dev/null 2>&1
    command -v rc-service >/dev/null 2>&1
    [[ -x /etc/init.d/realm ]]
    [[ -L /etc/runlevels/default/realm ]]
    grep -q 'respawn_delay=3' /etc/init.d/realm
    grep -q 'respawn_max=5' /etc/init.d/realm
    grep -q 'respawn_period=30' /etc/init.d/realm

    # Set up Docker OpenRC runtime state & python3 for traffic verification.
    apk add --no-cache -q python3
    mkdir -p /run/openrc
    touch /run/openrc/softlevel
    printf '%s\n' 'rc_sys="docker"' >> /etc/rc.conf
    cat > /etc/init.d/ci-net <<'EOF'
#!/sbin/openrc-run
depend() { provide net; }
start() { return 0; }
stop() { return 0; }
EOF
    chmod +x /etc/init.d/ci-net
    rc-update add ci-net default
    rc-service ci-net start
else
    [[ -f /etc/systemd/system/realm.service ]]
    systemctl is-enabled --quiet realm
fi

if active; then
    echo 'Realm should stay stopped when 0 rules are configured' >&2
    exit 1
fi
python3 "$repo/tests/realm/verify.py" stopped
installed_ver="$(/usr/local/bin/realm --version | sed -nE 's/.*([0-9]+\.[0-9]+\.[0-9]+).*/v\1/p')"
[[ -n "$installed_ver" ]]
echo "PASS: clean install ($installed_ver), auto-deps, boot enablement, stopped with 0 rules"

# ------------------------------------------------------------------
# 2. Add rule #1 (TCP+UDP) and verify real forwarding + env + log mode
# ------------------------------------------------------------------
run_menu "$scratch/add-rule1.log" <<'EOF'
2
127.0.0.1
24101
127.0.0.1
24201
3
y

0
EOF

active
python3 "$repo/tests/realm/verify.py" running
python3 "$repo/tests/realm/verify.py" tcp 127.0.0.1 24101 127.0.0.1 24201
python3 "$repo/tests/realm/verify.py" udp 127.0.0.1 24101 127.0.0.1 24201
python3 "$repo/tests/realm/verify.py" env RUST_BACKTRACE 1
if [[ $init == openrc ]]; then
    [[ $(stat -c '%a' /var/log/realm.log) == 600 ]]
fi
echo 'PASS: add TCP+UDP rule, real TCP/UDP forwarding, RUST_BACKTRACE=1, log permissions'

# ------------------------------------------------------------------
# 3. Add rule #2 (TCP only, default remote port = listen port)
# ------------------------------------------------------------------
run_menu "$scratch/add-rule2.log" <<'EOF'
2
127.0.0.1
24102
127.0.0.2

1
y

0
EOF

active
python3 "$repo/tests/realm/verify.py" tcp 127.0.0.1 24102 127.0.0.2 24102
echo 'PASS: add TCP rule with default remote port'

# ------------------------------------------------------------------
# 4. List rules, status, and restart via menu
# ------------------------------------------------------------------
run_menu "$scratch/list-status-restart.log" <<'EOF'
3

6

7

0
EOF

grep -q '127.0.0.1:24101' "$scratch/list-status-restart.log"
grep -q '127.0.0.2:24102' "$scratch/list-status-restart.log"
grep -q '当前共 2 条转发规则' "$scratch/list-status-restart.log"
grep -q 'Realm 服务运行正常' "$scratch/list-status-restart.log"
grep -q 'Realm 服务已成功重启' "$scratch/list-status-restart.log"
python3 "$repo/tests/realm/verify.py" tcp 127.0.0.1 24101 127.0.0.1 24201
echo 'PASS: list rules, status, restart'

# ------------------------------------------------------------------
# 5. Bad rule triggers automatic rollback & keeps existing rule alive
# ------------------------------------------------------------------
run_menu "$scratch/bad-rule.log" <<'EOF'
2
invalid.listen.host
24199
127.0.0.1
24299
1
y

0
EOF

grep -q '新规则已自动回滚' "$scratch/bad-rule.log"
if grep -q 'invalid.listen.host:24199' /etc/realm/config.toml; then
    echo 'Rolled-back rule unexpectedly remained in /etc/realm/config.toml' >&2
    exit 1
fi
active
python3 "$repo/tests/realm/verify.py" tcp 127.0.0.1 24101 127.0.0.1 24201
echo 'PASS: bad rule automatic rollback'

# ------------------------------------------------------------------
# 6. Process crash recovery by real service supervisor
# ------------------------------------------------------------------
python3 "$repo/tests/realm/verify.py" crash
sleep 5
active
python3 "$repo/tests/realm/verify.py" running
python3 "$repo/tests/realm/verify.py" tcp 127.0.0.1 24101 127.0.0.1 24201
echo 'PASS: automatic supervisor recovery after SIGKILL'

# ------------------------------------------------------------------
# 7. Online upgrade failure auto-rollback + real version upgrade
# ------------------------------------------------------------------
# Build a fake broken release tarball for v9.9.9: passes --version, crashes on -c.
mkdir -p "$scratch/fake-v999"
cat > "$scratch/fake-v999/realm" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--version" ]; then
    echo "realm 9.9.9"
    exit 0
fi
echo "simulated broken realm startup failure" >&2
exit 1
EOF
chmod +x "$scratch/fake-v999/realm"
tar -czf "$scratch/fake-v999.tar.gz" -C "$scratch/fake-v999" realm
fake_sha256="$(sha256sum "$scratch/fake-v999.tar.gz" | awk '{print $1}')"

real_curl="$(command -v curl)"
printf '%s\n' 'v9.9.9' > "$scratch/mock_version"
cat > "$scratch/bin/curl" <<EOF
#!/bin/sh
mock_ver="\$(cat "$scratch/mock_version")"
case "\$*" in
    *api.github.com/repos/zhboner/realm/releases/latest*)
        printf '{"tag_name":"%s"}\n' "\$mock_ver"
        exit 0
        ;;
    *api.github.com/repos/zhboner/realm/releases/tags/v9.9.9*)
        printf '{"tag_name":"v9.9.9","assets":[{"name":"realm-x86_64-unknown-linux-gnu.tar.gz","digest":"sha256:%s"},{"name":"realm-x86_64-unknown-linux-musl.tar.gz","digest":"sha256:%s"},{"name":"realm-aarch64-unknown-linux-gnu.tar.gz","digest":"sha256:%s"},{"name":"realm-aarch64-unknown-linux-musl.tar.gz","digest":"sha256:%s"},{"name":"realm-armv7-unknown-linux-gnueabihf.tar.gz","digest":"sha256:%s"},{"name":"realm-armv7-unknown-linux-musleabihf.tar.gz","digest":"sha256:%s"}]}\n' \
            "$fake_sha256" "$fake_sha256" "$fake_sha256" "$fake_sha256" "$fake_sha256" "$fake_sha256"
        exit 0
        ;;
    */releases/download/v9.9.9/*)
        out=""
        prev=""
        for arg in "\$@"; do
            if [ "\$prev" = "--output" ] || [ "\$prev" = "-o" ]; then
                out="\$arg"
                break
            fi
            prev="\$arg"
        done
        cp "$scratch/fake-v999.tar.gz" "\$out"
        exit 0
        ;;
    *)
        exec "$real_curl" "\$@"
        ;;
esac
EOF
chmod +x "$scratch/bin/curl"
export PATH="$scratch/bin:$PATH"

run_menu "$scratch/upgrade-rollback.log" <<'EOF'
8
y

0
EOF

grep -q 'Realm 已成功回滚旧版本' "$scratch/upgrade-rollback.log"
[[ "$(/usr/local/bin/realm --version | sed -nE 's/.*([0-9]+\.[0-9]+\.[0-9]+).*/v\1/p')" == "$installed_ver" ]]
active
python3 "$repo/tests/realm/verify.py" tcp 127.0.0.1 24101 127.0.0.1 24201
echo 'PASS: broken upgrade automatic rollback'

# Real version switch/upgrade test (e.g., to v2.9.5 and back to installed_ver)
target_ver="v2.9.5"
if [[ "$installed_ver" == "v2.9.5" ]]; then
    target_ver="v2.9.6"
fi
printf '%s\n' "$target_ver" > "$scratch/mock_version"

run_menu "$scratch/upgrade-real.log" <<'EOF'
8
y

0
EOF

grep -q 'Realm 升级成功' "$scratch/upgrade-real.log"
[[ "$(/usr/local/bin/realm --version | sed -nE 's/.*([0-9]+\.[0-9]+\.[0-9]+).*/v\1/p')" == "$target_ver" ]]
active
python3 "$repo/tests/realm/verify.py" tcp 127.0.0.1 24101 127.0.0.1 24201
echo "PASS: real online upgrade ($installed_ver -> $target_ver)"

# ------------------------------------------------------------------
# 8. Delete single rule, then clear all rules (service stops cleanly)
# ------------------------------------------------------------------
run_menu "$scratch/delete-rule.log" <<'EOF'
4
2
y

0
EOF

grep -q '规则 2 删除成功' "$scratch/delete-rule.log"
if grep -q '127.0.0.2:24102' /etc/realm/config.toml; then
    echo 'Deleted rule unexpectedly remained in /etc/realm/config.toml' >&2
    exit 1
fi
active
python3 "$repo/tests/realm/verify.py" tcp 127.0.0.1 24101 127.0.0.1 24201

run_menu "$scratch/clear-rules.log" <<'EOF'
5
YES

0
EOF

grep -q '所有 Realm 转发规则已清空' "$scratch/clear-rules.log"
grep -Eq '^[[:space:]]*endpoints[[:space:]]*=[[:space:]]*\[\]' /etc/realm/config.toml
if active; then
    echo 'Realm should be stopped after clearing all rules' >&2
    exit 1
fi
python3 "$repo/tests/realm/verify.py" stopped
echo 'PASS: delete rule, clear all rules, service stopped'

# ------------------------------------------------------------------
# 9. Complete uninstall & cleanup verification
# ------------------------------------------------------------------
run_menu "$scratch/uninstall.log" <<'EOF'
9
YES

0
EOF

grep -q 'Realm 已彻底卸载' "$scratch/uninstall.log"
[[ ! -e /etc/realm && ! -e /usr/local/bin/realm ]]
[[ ! -e /usr/local/bin/realm.new && ! -e /usr/local/bin/realm.rollback ]]
if [[ $init == openrc ]]; then
    [[ ! -e /etc/init.d/realm && ! -e /etc/runlevels/default/realm ]]
    [[ ! -e /var/log/realm.log && ! -e /run/realm.pid ]]
else
    [[ ! -e /etc/systemd/system/realm.service ]]
fi
python3 "$repo/tests/realm/verify.py" stopped
echo "PASS: uninstall and complete cleanup ($init / $(uname -m))"
