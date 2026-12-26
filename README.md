# Toolbox

来源：AI 和互联网，仅用于服务器测试与自托管运维。

> **安全建议**：请统一采用「先下载、审阅脚本、再执行」的方式运行，避免直接通过管道（`curl ... | bash`）执行远程脚本。

## 脚本总览

| 脚本 | 用途 | 支持系统 / 环境 | 权限要求 |
|---|---|---|---|
| `bbr-smart.sh` | 按内存自动分级调优 BBR 与 TCP 缓冲区 | Alpine（BusyBox/OpenRC）、Debian 11–13、Ubuntu 20.04–24.04、OpenWrt / ImmortalWrt / iStoreOS（POSIX `sh`） | `root` |
| `realm.sh` | Realm TCP/UDP 端口转发安装、规则管理与在线升级（含失败自动回滚） | systemd Linux、Alpine Linux（OpenRC + musl；`x86_64` / `aarch64` / `armv7l`） | `root` |
| `ss-rust.sh` | Shadowsocks-Rust（SS2022 / SS128 / 双节点）安装、订阅生成与管理 | systemd Linux（`apt`/`dnf`/`yum`）、Alpine Linux（OpenRC + musl） | `root` |
| `vless.sh` | Xray VLESS Encryption（ML-KEM-768 / X25519）+ 可选 REALITY/Vision 一体化管理 | Debian / Ubuntu / RHEL 系（`apt`/`dnf`/`yum` + systemd） | `root` |
| `vps_init.sh` | VPS 通用初始化（基础包、主机名、时区/NTP、BBR、Swap、DNS、SSH、Fail2ban） | Debian 10–13、Ubuntu 20.04–24.04 LTS（systemd） | `root` |
| `nft-manager.sh` | Nftables IPv4 端口转发管理（SNAT / Masquerade、按 Handle 精准删除） | 安装了 `nftables` 的 Linux（systemd 可选） | `root` |
| `cf-ddns.sh` | Cloudflare 单域名 IPv4 (`A`) 记录动态 DNS 更新 | 任意安装 Bash、`curl`、`jq` 的 Linux | 普通用户或 `root` |
| `restore_ssh_password.sh` | 修改 root 密码并启用 SSH 密码登录（含 `sshd_config.d` 覆盖与失败回滚） | systemd / OpenRC / SysVinit Linux（`openssh-server`） | `root` |
| `ipv6pre.sh` | 在本机 `/64` 内批量生成临时 IPv6 并并发 Ping 筛选低延迟地址 | Bash 4.3+ Linux（需 `ip`、`ping`/`ping6` 与 `NET_ADMIN` 能力） | `root` 或 `sudo` |

---

### Nftables 端口转发管理（`nft-manager.sh`）

先下载并检查脚本，再以 `root` 运行：

```bash
wget -O nft-manager.sh https://raw.githubusercontent.com/jeklau/toolbox/main/nft-manager.sh
bash nft-manager.sh
```

```text
=====================================================
            Nftables 端口转发管理菜单            
=====================================================
  1) 重置本工具转发并添加 (仅清空 ip nat / inet port_forward)
  2) 在原有规则上增加转发 (追加模式，不影响现有业务)
  3) 一键清空本工具转发规则 (保留其他系统防火墙表)
  4) 查看当前生效的完整转发规则
  5) 批量删除单条/多条规则 (按 Handle 编号精准删除)
  0) 退出脚本
=====================================================
```

脚本会对 IPv4 地址、端口/端口范围和 Handle 编号做严格校验，先使用 `nft -c -f` 预检再应用，并仅管理 `ip nat` 与 `inet port_forward` 两张表，不误伤主机其他防火墙规则（如 Docker、Fail2ban）。

---

### SS-Rust（`ss-rust.sh`）

支持 systemd Linux（`apt` / `dnf` / `yum`）和 Alpine Linux（OpenRC + musl）的 `x86_64`、`aarch64` 和 `armv7l`。
以 `root` 用户先下载脚本，再运行；Alpine 未安装 Bash 时会自动通过 `apk` 安装。

```sh
wget -O ss-rust.sh https://raw.githubusercontent.com/jeklau/toolbox/main/ss-rust.sh
sh ss-rust.sh install
```

安装后可运行 `sh ss-rust.sh` 打开管理菜单，或使用以下子命令：
`install`、`start`、`stop`、`restart`、`show`（别名 `config`/`info`）、`logs`（别名 `log`）、`reset`、`bbr`、`uninstall`（别名 `remove`）、`--help`。

- 下载官方 Release 时强制 HTTPS（TLS 1.2+）、校验官方 `.sha256` 摘要并检查压缩包路径安全；公网 IP 查询默认走 HTTPS 并做 IPv4 校验。
- 配置与订阅目录 `/etc/shadowsocks-rust/` 权限为 `0700`，`config.json` 与 `subscribe/` 下各订阅文件均为 `0600`。
- OpenRC 服务名为 `ss-rust`，加入 `default` 运行级别，日志位于 `/var/log/ss-rust.log`（`0600`）；Debian/Ubuntu 等系统继续使用 systemd。
- 内置 `bbr` 选项与 `bbr-smart.sh` 对齐：支持 `fq` → `fq_codel` 自动回退、逐条 `sysctl -w`、模块持久化、Alpine OpenRC boot 服务注册与 Debian 13 `/etc/sysctl.d/99-bbr-smart.conf` 持久化。

---

### BBR Smart（`bbr-smart.sh`）

`bbr-smart.sh` 支持 Alpine、Debian 11–13、Ubuntu 20.04–24.04，以及 OpenWrt / ImmortalWrt（含 iStoreOS）。
使用 BusyBox `sh` 即可，无需 Bash。以 `root` 运行：

```sh
wget -O bbr-smart.sh https://raw.githubusercontent.com/jeklau/toolbox/main/bbr-smart.sh
sh bbr-smart.sh
```

- 优先使用 `fq`：脚本会加载 `sch_fq`，试写 `net.core.default_qdisc` 后恢复原值；写不进去时改用 `fq_codel`；两者都不行则保留当前还能写入的排队规则。
- OpenWrt/ImmortalWrt 上 `sch_fq.ko` 在软件包 `kmod-sched` 里（`package/kernel/linux/modules/netsupport.mk`），脚本只提示，不自动安装。
- 参数按条 `sysctl -w` 写入，跳过 `/proc/sys` 中不存在的键，失败项汇总后再退出，不受 `/etc/sysctl.d` 中无关存量文件错误影响。
- 配置写入 `/etc/sysctl.conf` 的独立区块并生成唯一备份；在缺少 `/etc/sysctl.d/99-sysctl.conf` 的 Debian 13+ 系统上会同步写入 `/etc/sysctl.d/99-bbr-smart.conf` 以保证重启生效。
- OpenWrt 将模块写入 `/etc/modules.d/bbr`，其他系统写入 `/etc/modules-load.d/bbr.conf`（非 OpenWrt 使用 `fq_codel` 时同步写入 `sch_fq_codel`）。
- Alpine 需要 OpenRC（最小化系统可先执行 `apk add openrc`），开机通过 OpenRC 的 `modules`、`sysctl` boot 服务加载；`kmod-tcp-bbr` 安装逻辑仅用于 OpenWrt。

---

### Realm（`realm.sh`）

`realm.sh` 支持 systemd Linux 和 Alpine Linux（OpenRC + musl），支持 `x86_64`、`aarch64` 和 `armv7l`（Alpine 自动选用 `musl` 构建）。
以 `root` 用户先下载脚本，再运行；Alpine 未安装 Bash 时会自动通过 `apk` 安装，安装或升级 Realm 时也会自动补齐缺少的 `curl`、`ca-certificates`、`tar`、`openrc` 等依赖。

```sh
wget -O realm.sh https://raw.githubusercontent.com/jeklau/toolbox/main/realm.sh
sh realm.sh
```

运行 `sh realm.sh --help` 可查看简要说明。

- 下载官方 GitHub Release 时强制 HTTPS（TLS 1.2+）、校验版本标签格式与压缩包路径安全，并自动通过 GitHub Release API 资产摘要（或环境变量 `REALM_EXPECTED_SHA256`）校验 SHA-256。
- Alpine 下 OpenRC 服务脚本位于 `/etc/init.d/realm`，加入 `default` 运行级别，采用 `supervise-daemon` 托管（异常退出 3 秒后自动重启，30 秒内最多 5 次）并按当前系统硬限制自适应 `nofile` 上限，日志位于 `/var/log/realm.log`（`0600`，卸载时一并清理）；配置文件保存在 `/etc/realm/config.toml`。

---

### Xray VLESS Encryption / REALITY（`vless.sh`）

面向 `apt`/`dnf`/`yum` + systemd Linux 的 Xray VLESS Encryption（`mlkem768` / `x25519`）与可选 REALITY + Vision 管理脚本。脚本固定了上游 `XTLS/Xray-install` 的提交哈希与 SHA-256 校验和，并支持修改/更新失败自动回滚。

```bash
wget -O vless.sh https://raw.githubusercontent.com/jeklau/toolbox/main/vless.sh
bash vless.sh --help
bash vless.sh                 # 交互菜单
bash vless.sh install --port 12345 --sni www.sega.com   # 非交互安装
```

---

### VPS 通用初始化（`vps_init.sh`）

面向 Debian 10–13 / Ubuntu 20.04–24.04 LTS 的初始化脚本，支持交互式与 `--non-interactive` 自动化执行（含 `--help` 查看所有参数、`--no-upgrade` 跳过 `full-upgrade`、`--ssh-password-file` / 环境变量 `VPS_INIT_SSH_PASSWORD` 安全传入密码）。

```bash
wget -O vps_init.sh https://raw.githubusercontent.com/jeklau/toolbox/main/vps_init.sh
bash vps_init.sh --help
bash vps_init.sh --bbr-optimized --ssh-port 2222
```

- 修改 SSH 端口时自动兼容 `ssh`/`sshd` 服务名与 Ubuntu 24.04 `ssh.socket`，失败自动回滚。
- Fail2ban 默认封禁时长 `1h`、重试上限 `5` 次，并自动将当前 SSH 会话客户端 IP 加入 `ignoreip` 白名单以降低误封失联风险。

---

### Cloudflare IPv4 DDNS（`cf-ddns.sh`）

推荐将凭据写入权限为 `0600` 的 `/etc/cf-ddns.conf`（或通过环境变量 `CF_TOKEN`、`ZONE_ID`、`RECORD_NAME` 传入），避免把真实 API Token 提交进代码仓库：

```bash
cat <<'EOF' > /etc/cf-ddns.conf
CF_TOKEN="your_cloudflare_api_token"
ZONE_ID="your_zone_id"
RECORD_NAME="nat.yourdomain.com"
EOF
chmod 600 /etc/cf-ddns.conf

wget -O cf-ddns.sh https://raw.githubusercontent.com/jeklau/toolbox/main/cf-ddns.sh
bash cf-ddns.sh
```

脚本通过 `curl -K -` 经标准输入传递 `Authorization` 头，避免 Token 暴露在系统进程列表中。

---

### 恢复 SSH Root 密码登录（`restore_ssh_password.sh`）

> **安全警告**：该脚本会启用 `PasswordAuthentication yes` 与 `PermitRootLogin yes`，仅建议在受控环境或临时排障时使用。

```bash
wget -O restore_ssh_password.sh https://raw.githubusercontent.com/jeklau/toolbox/main/restore_ssh_password.sh
bash restore_ssh_password.sh
```

脚本会拒绝空密码、写入 `/etc/ssh/sshd_config.d/00-restore-ssh-password.conf` 覆盖云镜像默认 `50-cloud-init.conf` 限制，并在 `sshd -t` 校验或重启失败时自动回滚原配置。

---

### IPv6 `/64` 优选（`ipv6pre.sh`）

在当前默认 IPv6 网卡的 `/64` 前缀中随机生成临时 IPv6 地址并并发 Ping 对端，输出平均延迟最低的前 10 个地址（退出或中断时自动清理临时 IPv6 与后台任务）：

```bash
wget -O ipv6pre.sh https://raw.githubusercontent.com/jeklau/toolbox/main/ipv6pre.sh
bash ipv6pre.sh
```
