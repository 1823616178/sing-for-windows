# 08　Linux 无头与 WSL2 终端版（TUI）设计

[返回索引](./README.md)　·　[架构与选型](./02-architecture.md)　·　[实施任务计划](./superpowers/plans/2026-12-23-linux-tui.md)

## 目标与定位

面向 **无头 Linux 服务器（SSH / tmux）** 与 **WSL2 终端环境**，提供纯 Rust 单二进制终端客户端 `chengliu-tui`：

- 复用现有 Rust 核心层（`contract`、`domain`、`core_dist`、`app`）与 SBM 门户协议，不引入 Flutter、Electron 或桌面图形依赖。
- Linux 交互式 TUI 启动**要求 `root` 权限**（`sudo chengliu-tui`），采用 **后台常驻守护服务（`chengliu-tui daemon`）+ 可分离全屏 TUI 客户端** 架构（Unix Domain Socket `0600` 通信，支持随包 `chengliu-tui.service` 开机自启）：
  - 首次运行默认采用 **Linux TUN 模式**，支持按需切回 **本地代理模式（LocalProxy）**；不再依赖 `setcap`、`nftables`/`iptables` 或桌面环境。
  - 在 TUI 中按 `q` / `Ctrl+C` 仅**分离界面**，连接与 `sing-box` 保持在后台运行；按 `Q`（`Shift+Q`）或执行 `sudo chengliu-tui stop` / `systemctl stop chengliu-tui` 才断开连接并回收 `chengliu-tun`。
  - `doctor` / `core` / `import` / `status` 等辅助 CLI 子命令仍支持非 root 巡检。
- 与既有 Windows 桌面客户端（`chengliu.exe` + `chengliu-helper.exe` + MSI/Setup/Portable）完全隔离，零破坏现有 Windows 构建、测试与发版流程。

## 实测目标环境基线

规划前已对两类真实目标环境完成只读基线核查，所有网络与运行时设计均以此为准：

| 维度 | 无头 Linux（SSH 服务器基线） | WSL2（本地开发与调试基线） |
| --- | --- | --- |
| 系统与架构 | Ubuntu 26.04.1 LTS (`x86_64`)，Linux 7.0，glibc 2.43 | Ubuntu 26.04.1 LTS (`x86_64`)，Linux 6.6.87-WSL2，glibc 2.43 |
| 初始化与工具链 | `systemd`、`gcc`/`ip`/`ss`/`nft`/`iptables`/`setcap`/`tmux` | `systemd`（PID 1）、`cargo`/`rustc` 1.93.1、`gcc`/`ip`/`ss`/`setcap`/`tmux`；**无 `nft`、`无 iptables`** |
| TUN 设备 | `/dev/net/tun` 可用（`0666`） | `/dev/net/tun` 可用（`0666`） |
| 网络拓扑特征 | 物理网卡管理网段（SSH 依赖）+ 多组 Docker 网桥（`172.17–172.27/16`）+ 无公网 IPv6 默认路由 + 宿主机可能已有独立 `sing-box` 服务与 `sing-tun` | NAT 模式虚拟网卡（`172.28.32.0/20`）+ 无公网 IPv6 默认路由；Mirrored 模式下可能与 Windows 主机共享 `127.0.0.1` 端口 |
| DNS 形态 | `/etc/resolv.conf -> ../run/systemd/resolve/stub-resolv.conf`（`127.0.0.53`，`systemd-resolved`） | `/etc/resolv.conf -> /mnt/wsl/resolv.conf`（`10.255.255.254`，WSL DNS 隧道绑定在 `lo`） |
| 终端特性 | SSH + `tmux` / 窄终端（最低适配 `80×24`），无图形浏览器与 D-Bus 桌面密钥环 | Windows Terminal / 256 色与 UTF-8，项目源码挂载于 `/mnt/*`（9P 性能较低，运行时数据与 Cargo target 必须位于 Linux 原生文件系统） |

## 架构与 Crate 边界

```mermaid
flowchart TB
  TUI["crates/tui (chengliu-tui) · ratatui / crossterm / clap"] --> APP["crates/app · AppService / 状态机 / SBM 门户 / 规则"]
  GUI["apps/client (Flutter) + crates/bridge"] --> APP
  APP --> DOM["crates/domain · 校验 / 白名单 / 物化 / 脱敏"]
  APP --> DIST["crates/core_dist · Windows ZIP & Linux tar.gz 清单"]
  APP --> ST["crates/storage · ProfileStore（Win DPAPI / Linux 0600）"]
  APP -->|"#[cfg(windows)]"| WR["crates/windows_runtime + windows_helper"]
  APP -->|"#[cfg(target_os = linux)]"| LR["crates/linux_runtime · 子进程 / TUN / 恢复"]
  WR --> CA["crates/clash_api · Clash API / 流量流 / 测速 / 日志分类"]
  LR --> CA
  LR -->|"PR_SET_PDEATHSIG / SIGTERM"| SB["受控官方 sing-box (linux)"]
```

### 关键设计原则

1. **共享无平台依赖的内核控制代码**：将 [clash_api.rs](../crates/windows_helper/src/clash_api.rs) 及内核日志有界 UTF-8 脱敏/错误分类抽离为平台无关 crate，避免 Windows Helper 与 Linux Runtime 维护两套 Clash API 逻辑。
2. **数据目录与权限（替代 DPAPI）**：
   - 遵循 XDG 规范（`$XDG_DATA_HOME/chengliu`，回退 `~/.local/share/chengliu`），支持 `--data-dir` 显式指定；在 WSL2 中默认写入 Linux 原生 ext4 目录，避免 9P 挂载权限与锁失效。
   - 目录权限固定 `0700`，敏感文件（配置原文、来源 URL、SBM Token、IP/应用规则）固定 `0600`，拒绝符号链接（`O_NOFOLLOW`），使用同目录 `NamedTempFile` + `fsync` + `rename` 原子提交。
3. **无头与 WSL2 安全的网络策略**：
   - **不碰 `/etc/resolv.conf`**：依赖配置物化自动注入的 `protocol: dns -> action: hijack-dns`，同时兼容 `systemd-resolved`（`127.0.0.53`）与 WSL2 DNS 隧道（`10.255.255.254`）。
   - **SSH 与 Docker/WSL2 防失联**：启动 TUN 前自动扫描宿主机在链子网（物理 LAN/SSH 管理网段、Docker 网桥、WSL2 NAT 网段）注入 `route_exclude_address`，并避开已被占用的 TUN 网段。
   - **不依赖 `nft`/`iptables`**：Linux TUN 合成配置保持 `auto_route: true` + `stack: gvisor`（或显式配置），不强制启用 `auto_redirect`，确保 WSL2 默认内核开箱可用。
   - **正确的 Linux TUN 状态判定**：Linux TUN 设备的 `/sys/class/net/<iface>/operstate` 常显示为 `unknown`；就绪校验以接口 `IFF_UP` 标志、已分配 IP 与路由表/策略规则为准，不以 `operstate == "up"` 误判超时。
   - **零误杀宿主机代理**：默认接口名使用独立名称 `chengliu-tun`（12 字节，满足 Linux `IFNAMSIZ` 15 字节上限），进程管理仅操作本次会话记录的 PID/进程组，绝不按进程名 `sing-box` 终止宿主机既有服务。
   - **IPv4-only 自动收敛**：检测宿主机无全局 IPv6 默认路由时，自动将 `enable_tun_ipv6` 设为 `false` 并收敛 DNS 策略为 `ipv4_only`，复用与 Windows 一致的防黑洞逻辑。
4. **生命周期与终端恢复**：
   - 子进程采用独立进程组 + `PR_SET_PDEATHSIG(SIGTERM)`，主进程崩溃时内核不会孤儿残留；正常退出先恢复终端 raw mode / alternate screen，再优雅 `SIGTERM` 停止 `sing-box`（超时 `SIGKILL`）并清理临时运行副本与恢复账本。
   - 通过 `flock` 独占锁阻止同一数据目录并发启动多个 `chengliu-tui` 实例。
5. **跨发行版分发策略**：
   - 本地调试可直接用 WSL2（Ubuntu 26.04.1）编译并部署至同版本无头 Ubuntu 主机；对外发布建议在 Linux CI 构建 `x86_64-unknown-linux-musl` / `aarch64-unknown-linux-musl` 静态二进制，避免受限于高版本 glibc（如 2.43）。
6. **兼容既有 Windows CI 约束**：
   - 新增 crate 统一继承 `version.workspace = true`。
   - 所有新增 crate 必须在 Windows 上通过 `cargo clippy --workspace --locked --all-targets -- -D warnings` 与 `cargo test --workspace --lib --locked`（Linux 专属系统调用均由 `#[cfg(target_os = "linux")]` 隔离）。

## TUI 界面与快捷键

支持 `80×24` 终端与 `tmux`。用 `1–5` 或 `Tab` 切页，`j/k` 或方向键移动，`?` 查看帮助。主界面按 `q` 或 `Ctrl+C` 分离，后台继续运行。按大写 `Q` 断开并停止后台服务。

| 页面 | 核心能力 |
| --- | --- |
| `1` 概览（Overview） | 连接阶段、当前配置与修订、接入模式（LocalProxy / TUN）、分流模式（Rule / Global / Direct）、当前节点、运行时长、60s Sparkline 实时收发速率、本机代理地址与 `export http_proxy/https_proxy/all_proxy` 提示、快捷键连接/断开/取消/重同步 |
| `2` 节点（Nodes） | 组成员列表（名称、协议、地区、延迟）、搜索筛选、单节点测速、全量分批测速（每批 6 个，可取消）与一键优选最低延迟、切换节点并回读验证 |
| `3` 配置与账号（Profiles & Portal） | 本地 JSON 文件 / 远程 URL 导入（风险预览、规则暂存、`sing-box check` 校验）、切换启用、回滚与删除；SBM 门户登录（掩码输入、等待节点下发轮询）、配额/到期/公告与未读标记、同步配置、设备列表与撤销、退出登录 |
| `4` 日志与诊断（Logs） | 实时脱敏日志流、级别筛选、暂停滚动、清空、导出脱敏日志到文件、启动诊断列表、恢复残留项查看与重新核查 |
| `5` 设置与内核（Settings） | 代理模式与监听端口、自定义 IP/进程分流规则、官方 `sing-box` 内核状态（在线下载 / 离线 `.tar.gz` 导入）、环境自检结果（`/dev/net/tun`、`CAP_NET_ADMIN`、WSL2/Docker 子网）、GitHub Release 更新检测 |

### 操作说明

- **概览**　`c` 连接或断开，`m` 选择下次连接的接入模式。仅本地代理支持 `r` 热切换分流模式。Linux TUN 自动排除探测到的宿主机在链子网。累计流量按本次会话的每秒速率样本估算，分离后仍由后台统计。
- **节点**　`/` 搜索，`f` 按协议筛选，`t` 按延迟排序，`p` 单测，`P` 全测，`b` 测速优选。测速时按 `Esc` 停止后续批次，迟到的结果不参与下一次优选。
- **配置与账号**　`i` 导入文件，`u` 导入订阅，`y` 刷新选中的配置。预览中按 `F2` 授权明文 HTTP 规则，`Enter` 检查和提交，检查失败后可再次按 `Enter`。按 `F3` 仅保存。连接期间保存的修订可能尚未应用，请以概览的运行中修订为准。
- **SBM**　`l` 登录，等待节点时每 10 秒自动检查一次，也可按 `r` 手动检查。`A` 查看公告，`M` 标已读，`D` 查看设备并用 `d` 撤销其他设备，`L` 退出账号。
- **日志**　`/` 搜索，`f` 筛选级别，空格冻结当前视图，再按一次追踪最新日志。`d` 查看诊断，`e` 导出脱敏日志。
- **设置**　`O` 从本地归档安装内核。选中 IP 或进程规则行后，用 `Enter` 新增，`←/→` 选择单条规则，`e` 编辑，`d` 删除，`X` 清空该类规则。已连接时修改端口或规则需要重连生效。

### 命令行

- `chengliu-tui` 默认进入全屏界面，支持 `--data-dir`、`--mode local|tun` 和 `--port 1024–65535`。自定义 `--socket` 时请使用专用目录，后续命令沿用相同用户和路径。服务保留已有父目录权限，遇到同名普通文件会拒绝启动。
- `chengliu-tui status [--json]` 只读取状态。后台不可达且数据目录被占用时会提示检查运行用户和 Socket。离线查询不会安装内核或执行恢复清理。
- `chengliu-tui import --file ./config.json` 按调用方当前目录解析文件路径。`import --url <URL>` 导入订阅。明文 HTTP 订阅或规则需要显式传入 `--allow-http`。已有活动配置时可用 `--activate false` 保留原选择。
- `chengliu-tui connect --profile <ID>` 在断开状态下启用指定配置并连接。`disconnect` 仅断开，`stop` 同时停止后台服务。
- `chengliu-tui doctor`（输出 OS/WSL2、`/dev/net/tun`、权限能力、宿主机排除子网、DNS 与端口冲突诊断）
- `chengliu-tui core inspect | install [--offline <tar.gz>]`（脚本化准备官方内核）

## Linux 回归记录（2026-12-24，基于 v1.0.12 的工作区）

通过 SSH 在独立网络、挂载和 PID 命名空间中运行调试版 TUI，使用临时数据目录、`tmux` 和已校验的 sing-box 1.14.11。VLESS、HTTP、订阅和 SBM 测试服务都在隔离环境内运行。未测试公网节点、生产账号、在线下载或开机启动。

| 场景 | 验证结果 |
| --- | --- |
| 后台与恢复 | 空闲时连续执行 25 次 `status`，后台文件描述符保持 11 个。传错 Socket 不影响现有代理。强制结束测试进程后，`status` 和 `doctor` 保留恢复账本，重启可连接。 |
| 代理与分流 | HTTP、SOCKS5 和 TUN 经 VLESS 传输的 512 KiB 文件与原件逐字节一致。TUN 进程规则阻止 curl，清空规则并重连后恢复。 |
| 导入与授权 | 未授权的 HTTP 订阅和规则均未发出请求。规则检查失败后可原地重试。保留原配置、切换指定配置、相对路径导入和离线内核安装通过。 |
| 终端交互 | `80×24` 可见分离和停止提示。`q` 和 `Ctrl+C` 后可重新接入，`Q` 停止后台。8 个节点首批发出 6 次请求后取消，8 秒后仍为 6 次。日志暂停时保持原视图，导出文件权限为 `0600`。 |
| 模拟 SBM | 正确显示用户组及 50% 配额用量。节点下发中自动复查并进入预览，配置变更确认后由 r1 升至 r2。设备撤销和公告已读请求通过。 |

## 实测验收结果（v1.0.9）

| 编号 | 场景 | 实测状态 | 实测要点 |
| --- | --- | --- | --- |
| L01 | Windows 回归检查 | 已通过 | Windows 全工作区 `cargo clippy --workspace --locked --all-targets -- -D warnings`、全部单测与 7 组 `chengliu-app` 集成测试、`chengliu-windows-helper` / `chengliu-bridge` 构建及单一版本号校验全绿 |
| L02 | Linux 官方内核校验 | 已通过 | `core-manifest.json` 固定 `sing-box v1.14.10` 的 Linux `amd64`/`arm64` 归档与二进制 SHA-256 及 `libcronet.so` 白名单；随包内置归档在首次运行时自动校验解压为 `0755` 并通过 `sing-box version` 核验 |
| L03 | WSL2 LocalProxy 闭环 | 已通过 | 免 root 启动 `127.0.0.1:13067` mixed 入站，热切 `rule/global/direct`、节点切换回读、脱敏日志导出与 `q` 安全退出零残留 |
| L04 | 无头 Linux SSH + `tmux` | 已通过 | `80×24` `tmux` 会话完整展示全部 5 个标签页（`1概览`–`5设置`）、中文宽度无错位、LocalProxy 与脱敏日志导出（`0600`）正常退出 |
| L05 | WSL2 TUN（无 `nft`/`iptables`） | 已通过 | 在 `ext4` 数据目录授予 `sing-box` 最小能力位 `cap_net_admin,cap_net_bind_service+ep` 后，非 root 用户启动 `chengliu-tun`（`operstate=unknown` / `IFF_UP=0x1091`），`table 2022` 自动排除 `10.255.255.254/32` 与 `172.28.32.0/20`，`/mnt/wsl/resolv.conf` 未被改写，退出后零残留；同时在 `doctor` 中补充了 `/tmp` 等 `nosuid` 挂载点检测提示 |
| L06 | 无头 Linux TUN（含 Docker 与既有 `sing-box`） | 已通过 | `chengliu-tun` 自动避开已有 `sing-tun`（`172.19.0.1/30`）与全部 9 组 Docker 网桥，选用 `172.19.254.1/30`；启停全程 SSH 路由（`enp8s0`）、Docker 网桥路由、宿主机既有 `sing-box` 进程与 `sing-tun`、`systemd-resolved` 及 `ip rule` 均未受影响，退出后完整回收 |
| L07 | 异常崩溃与锁互斥 | 已通过 | `SIGKILL` 主进程后 `PR_SET_PDEATHSIG(SIGTERM)` 立即结束受控 `sing-box`，重开自动核查并清理 `recovery.json`；同数据目录双开被 `flock` 拦截并提示已运行 PID |
| L08 | 脱敏与权限 | 已通过 | 数据目录与配置目录为 `0700`，配置原文/门户凭据/导出日志为 `0600`，内核二进制为 `0755`；导出摘要与运行日志均按 `<redacted-ip>` / `<redacted-tag>` 脱敏 |

## 打包与发布流水线

- **Linux 原生打包**：
  ```bash
  ./packaging/Build-LinuxTui.sh --arch amd64
  # 跨发行版静态二进制（需安装 musl-tools 与 rustup target x86_64-unknown-linux-musl）：
  ./packaging/Build-LinuxTui.sh --arch amd64 --target x86_64-unknown-linux-musl
  ```
- **Windows 通过 WSL2 打包 Linux TUI**：
  ```powershell
  pwsh -NoProfile -File packaging/Build-LinuxTui.ps1 -Arch amd64 -WslDistro Ubuntu-26.04
  ```
- **产物输出**：`dist/Chengliu-TUI-<version>-linux-<arch>.tar.gz`（含 `chengliu-tui`、随包官方已校验 `sing-box-<core>-linux-<arch>.tar.gz`、`THIRD_PARTY_SING_BOX_LICENSE.txt` 与 `README.txt`）以及独立校验清单 `dist/SHA256SUMS-linux.txt`（与 Windows `dist/SHA256SUMS.txt` 互不冲突）。
- **CI 流水线**：[`.github/workflows/linux.yml`](../.github/workflows/linux.yml) 在每次 Push / PR 上运行全量 Linux `clippy`、单测、7 组跨平台集成测试与 `x86_64-unknown-linux-musl` 静态打包冒烟验证。
