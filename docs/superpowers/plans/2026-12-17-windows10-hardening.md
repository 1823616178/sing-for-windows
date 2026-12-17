# Windows 10 Hardening Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** 修复已核实的 Windows 权限、日志、更新、TUN 与隐私问题，并以 Windows 10 x64 及以上版本作为唯一桌面基线。

**Architecture:** 保持 Flutter → Rust App → 受限 Helper/Service → sing-box 的现有边界。新增行为使用有界结构化状态，网络修改只针对会话基线证明归属的对象；显式 TUN 选择保留，缺省配置采用安全双栈默认值。

**Tech Stack:** Rust 2021、windows 0.61、Tokio、Serde、Flutter/Dart、WiX 5.0.2、Windows 10+ Win32/IPHLPAPI/CFGCMGR。

---

## Decisions

- Windows 10 及 Windows 11 受支持；Windows 8/7/XP 在应用入口和 MSI 安装条件中拒绝。
- 服务进程绑定首个已认证客户端的用户 SID，直到服务空闲退出；其他用户不能接管同一会话。
- DPAPI 新数据使用应用域分隔 entropy；解密兼容旧的无 entropy 数据。
- handoff 文件以唯一名称创建，保留允许读取但禁止删除/写入的句柄，启动时仅清扫已解锁的约定文件。
- 缺省 TUN 使用 gVisor、IPv4/IPv6 双地址及 strict_route；auto_route 的显式 IPv4-only TUN 在运行副本中补 IPv6，用户显式 strict_route 保持不变。
- 清理采用“停内核 → 删除所属路由/DNS/NRPT → 卸载所属网卡 → 复核”的顺序。归属不确定或外部已修改的对象继续报告恢复项。
- 不创建提交、标签或安装包，除非用户另行要求。

## Task 1: Windows 10 基线与确定性缺陷

**Files:** `crates/windows_helper/src/win_service.rs`, `crates/windows_helper/src/win_sec.rs`, `crates/windows_helper/src/main.rs`, `crates/windows_runtime/src/lib.rs`, `crates/bridge/src/api.rs`, `apps/client/windows/CMakeLists.txt`, `apps/client/windows/installer/Chengliu.wxs`, `Cargo.toml`, `packaging/Test-MsiPayload.ps1`

- [x] 写失败测试：`registry_override_uses_documented_hklm_path` 断言 `CHENGLIU_REGISTRY_KEY == r"SOFTWARE\Chengliu"`；`windows_10_version_gate_accepts_supported_hosts` 验证当前主机通过 Windows 10 门槛。
- [x] 分别运行 `cargo test -p chengliu-windows-helper registry_override_uses_documented_hklm_path` 和 `cargo test -p chengliu-windows-helper windows_10_version_gate_accepts_supported_hosts`，确认注册表断言先失败。
- [x] 修正注册表键。通过 `RtlGetVersion` 检查 Windows 主版本，bridge 初始化和 helper 入口均执行版本校验。
- [x] CMake 定义 WINVER 和 _WIN32_WINNT 为 0x0A00。WiX Launch 读取 64 位 CurrentBuildNumber，首次安装要求构建号至少为 10240。单独校验 WiX 定义、模拟安装条件和维护场景。
- [x] 运行 helper/bridge 测试与 `flutter build windows --debug --no-pub`，确认通过。

## Task 2: 更新完整性与日志可靠性

**Files:** `crates/app/src/service/update.rs`, `crates/app/tests/update.rs`, `crates/domain/src/config/materialize.rs`, `crates/domain/src/config.rs`, `crates/windows_helper/src/win_job.rs`, `crates/app/src/service/logs.rs`, `crates/app/src/service/monitor.rs`, `crates/app/src/service/core.rs`, `crates/app/src/service/portal/sync.rs`, `crates/contract/src/lib.rs`

- [x] 增加失败测试：缺少发布端 SHA-256 时缓存、下载、安装均拒绝；`log.disabled=true` 在运行副本中改为 false 且原文不变；201 行日志产生一个丢弃计数；小写 panic 为 Error；下载和门户同步错误写入日志。
- [x] 分别运行对应测试并确认失败，再逐项最小实现。
- [x] 下载和安装强制要求发布端摘要，缓存缺摘要时不得标记 `Downloaded`；保留 MSI 文件头检查作为格式检查。
- [x] 日志环增加 `dropped_log_lines`，状态与启动报告透传，UI 明确提示丢弃数量。
- [x] 优先使用 helper 返回的日志级别，缺失级别时识别 `panic:`、`fatal error:`、`runtime error:`。
- [x] 用结构化 `CoreFailure` / `PortalSyncFailure` 记录错误码，不写 URL、凭据或响应正文。
- [x] 运行 `cargo test -p chengliu-app -p chengliu-windows-helper -p chengliu-domain`，确认通过。

## Task 3: 脱敏、明文交接与权限边界

**Files:** `crates/domain/src/sanitize.rs`, `crates/windows_helper/src/win_job.rs`, `crates/windows_helper/src/session/startup.rs`, `crates/windows_runtime/src/storage.rs`, `crates/windows_runtime/src/elevation.rs`, `crates/windows_runtime/src/dpapi.rs`, `crates/app/src/service/connect.rs`, `crates/windows_helper/src/win_sec.rs`, `crates/windows_helper/src/win_service.rs`

- [x] 增加失败测试：IPv4-mapped/独立 IPv6、裸域名、括号外节点名脱敏且文件名保留；陈旧 handoff 被清理而活动 handoff 不被第二实例删除；旧 DPAPI 数据可解密；不同 SID 不能接管服务。
- [x] 运行新增测试确认失败后实现，保持所有匹配有界，避免 catastrophic regex。
- [x] `EphemeralHandoffFile` 使用 `create_new + FILE_SHARE_READ` 和 Drop 删除；`ProfileStore::new` 只清理已解锁的 `raw-*.json` / `nonce-*.txt`，拒绝重解析点。
- [x] DPAPI 使用固定应用域分隔 entropy，解密失败后回退旧格式。
- [x] 通过 `ImpersonateNamedPipeClient + OpenThreadToken` 获取客户端 SID，服务生命周期内绑定首个 SID；验证后必须 `RevertToSelf`。
- [x] 运行 runtime/helper/app 测试及现有管道认证测试，确认通过。

## Task 4: TUN 参数、双栈与运行期健康检查

**Files:** `crates/domain/src/config.rs`, `crates/domain/src/config/materialize.rs`, `crates/windows_helper/src/session/startup.rs`, `crates/windows_helper/src/session.rs`, `crates/windows_helper/src/win_net.rs`, `crates/app/src/runtime_trait.rs`, `crates/app/src/service/monitor.rs`, `crates/app/src/service/session.rs`, `crates/contract/src/lib.rs`

- [x] 增加失败测试：非法 MTU/CIDR/stack/布尔类型被域层拒绝；缺省和 auto_route IPv4-only 配置获得 IPv6；合成 TUN 默认 strict_route；运行中网卡/路由/DNS 异常进入降级，恢复后回到 Connected。
- [x] 验证地址族、前缀、MTU 范围、stack 枚举与字段类型，错误带准确 field path。
- [x] `TunReadinessExpectation` 改为可存储的拥有型配置并包含预期 LUID；每 5 秒和显式查询时复查，状态用 `network_healthy` 传递。
- [x] 只将健康检查用于状态降级与恢复，不覆盖外部网络改动；测速和节点切换仍要求健康会话。
- [ ] 在隔离 Windows 10 x64 上验证新版双栈 TUN 就绪和运行时健康状态。

## Task 5: 所属残留修复与拆除等待

**Files:** `crates/windows_helper/src/win_net.rs`, `crates/windows_helper/src/session/recovery.rs`, `crates/windows_helper/src/session/startup.rs`, `crates/windows_helper/src/session.rs`, `Cargo.toml`

- [x] 增加失败测试：DNS 修复只删除会话注入地址并保留外部新增地址；基线已有网卡不能卸载；无 LUID 时只接受唯一的新虚拟网卡匹配；路由删除跳过基线网卡和自动直连路由。
- [x] 用 `DeleteIpForwardEntry2` 删除所属 LUID 的非自动路由；API 失败返回明确错误，最终由 restoration 复核。
- [x] 从系统目录定位 netsh.exe，分协议族逐条恢复 DNS，按原始 DNS 来源区分静态和自动配置，未知来源只报告。
- [x] 核实接口 GUID、PnpInstanceID、网络设备节点及驱动 NetCfgInstanceId。改用桌面 SetupAPI 的 `DIF_REMOVE`，只处理基线不存在的会话网卡。
- [x] 将清理改为幂等 `repair_owned_network_residuals`，在正常断开、启动回滚和恢复中调用；网络复核等待上限改为 5 秒。
- [ ] 在 Windows 10 虚拟机中确认新版真实 TUN 正常断开后无残留。

## Task 6: 真实崩溃覆盖、文档和最终验证

**Files:** `crates/app/tests/real_recovery.rs`, `crates/windows_runtime/tests/m0_real_singbox.rs`, `docs/01-product.md`, `docs/02-architecture.md`, `docs/03-core-config.md`, `docs/04-ui.md`, `docs/05-delivery.md`, `docs/README.md`

- [x] 增加需显式提权运行的真实 Wintun 测试：启动双栈 TUN，查询健康状态，断开控制管道使 helper 回收，再核查内核 PID、网卡、IPv4/IPv6 路由、DNS、临时目录和账本。
- [x] 增加外部删除/恢复测试或受控故障注入，覆盖运行期健康降级与恢复，避免触碰用户的真实订阅和物理网卡。
- [x] 更新支持范围、双栈默认值、多用户服务绑定、DPAPI 迁移、handoff 清理、日志丢弃提示和恢复行为文档。
- [ ] 完成新版全量回归及 Windows 10 图形界面、UAC、服务和实际 MSI 安装、升级、卸载验证。参见[验收步骤](../../05-delivery.md#windows10-vm)。
- [ ] 在 Windows 10 x64 内运行新版提权测试并保存构建号、助手摘要和两项测试结果。当前主机为 Windows 11 构建 26300，不能据此确认 Windows 10 已通过。
