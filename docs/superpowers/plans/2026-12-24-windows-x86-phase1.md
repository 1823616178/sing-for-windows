# Windows 32 位（x86）第一阶段：可运行性与系统代理客户端 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 按 `docs/09-windows-x86.md` 决策步骤 1，完成 32 位 Windows 后端与助手的 i686 编译、官方 `windows/386` 内核支持、原生 Win32 精简客户端（仅系统代理）、WoW64 真内核冒烟测试与独立云端验证流水线。

**Architecture:** 复用纯 Rust `chengliu-app`（`AppService`）与 `WindowsKernelRuntime` + `chengliu-helper.exe`，新增独立 crate `crates/win32_client`（`chengliu-win32.exe`），通过 Win32 消息循环 + 托盘菜单 + `windows` crate 内置控件直接驱动 `AppService`，不依赖 Flutter。内核侧在 `core_dist` 清单与选择逻辑中显式加入 `386`，与 `amd64`/`arm64` 严格隔离。冒烟测试用本机 `vless` 上游 sing-box + 标记 HTTP 代理，通过 `AppService` 全链路验证系统代理启停、规则/全局/直连实时切换、节点切换、正常退出与强杀崩溃恢复。

**Tech Stack:** Rust 1.x（`i686-pc-windows-msvc`）、`windows` 0.61（现有特性）、tokio、sing-box v1.14.11（`windows-386.zip`）、PowerShell 7、GitHub Actions（`windows-latest` WoW64）。

**约束（来自 `docs/09-windows-x86.md`）：**
- 第一阶段只做系统代理（`ProxyMode::LocalProxy`），TUN 在 x86 端禁用并明确标识。
- 未验证前不在正式发布中生成 x86 资产，也不让实验任务影响 x64 发版（不改 `release.yml`，不发 `v*` 标签，不升版本号；仅上传 GitHub Actions workflow artifact 供测试）。
- 沿用未签名发行规则。

---

## 已核实的基线事实

- 本机已安装 Rust 工具链于 `C:\Users\lx182\.cargo\bin`（Git Bash 需 `export PATH="/c/Users/lx182/.cargo/bin:$PATH"`），`i686-pc-windows-msvc` target 已安装。
- `chengliu-windows-helper`、`chengliu-windows-runtime`、`chengliu-app`、`chengliu-core-dist` 的 `--all-targets` 在 i686 下原本仅 3 处 `E0793`（packed 结构体字段引用未对齐）：
  - `crates/windows_helper/src/win_net/repair.rs`（`device.ClassGuid`、`params.Flags`）——已用 `addr_of!/addr_of_mut!` + `read_unaligned/write_unaligned` 修复。
  - `crates/windows_runtime/src/elevation.rs`（`sei.hProcess`）——已修复并去掉多余嵌套 `unsafe`。
- `cargo build --target i686-pc-windows-msvc -p chengliu-windows-helper` 已成功产出 `machine=0x014c` 的 `chengliu-helper.exe`。
- 官方 `sing-box-1.14.11-windows-386.zip` 元数据（GitHub Release digest 与本地下载核对一致）：
  - `zip_name`: `sing-box-1.14.11-windows-386.zip`
  - `download_url`: `https://github.com/SagerNet/sing-box/releases/download/v1.14.11/sing-box-1.14.11-windows-386.zip`
  - `zip_size_bytes`: `25082196`
  - `zip_sha256`: `03a2353b29911a04cc2bfcc2c929cd8fa8e9ff0c8e66dbed2cdc09fae98d83d1`
  - `exe_sha256`: `6064816b11055a38cb65042e19ad7e64c64272eff01bc9d4b415f810f3e538a2`
  - ZIP 内仅 `LICENSE` 和 `sing-box.exe`（均已在 `allowed_files` / `required_files` 内，无需改文件白名单）。
  - `version` 输出 `Environment: go1.26.12 windows/386`，`Tags` 含 `with_quic`、`with_clash_api`，本机 WoW64 下 `version` 和 `check` 实测通过。

---

### Task 1: i686 编译基线与 CI 检查固化

**Files:**
- 已修改：`crates/windows_helper/src/win_net/repair.rs`、`crates/windows_runtime/src/elevation.rs`

- [x] **Step 1: 修复 3 处 E0793（已完成）**
  - `let class_guid = unsafe { std::ptr::addr_of!(device.ClassGuid).read_unaligned() };`
  - `params.Flags` 用 `addr_of!` 读出到局部 `install_flags`、`|= DI_QUIETINSTALL` 后 `addr_of_mut!` 写回。
  - `let process = std::ptr::addr_of!(sei.hProcess).read_unaligned();`（外层已有 `unsafe`，不嵌套）。

- [ ] **Step 2: 运行 i686 check 与 x64 回归确认无回归**
  - `cargo check --locked --target i686-pc-windows-msvc -p chengliu-core-dist -p chengliu-windows-helper -p chengliu-windows-runtime -p chengliu-app --all-targets` → Finished，0 warning。
  - `cargo clippy --locked --workspace --all-targets -- -D warnings`（x64）→ 通过。

---

### Task 2: `core_dist` 支持 `windows/386` 与内核同步脚本

**Files:**
- Modify: `crates/core_dist/core-manifest.json`
- Modify: `crates/core_dist/build.rs`
- Modify: `crates/core_dist/src/lib.rs`
- Modify: `crates/windows_helper/src/session/startup.rs:439-444`
- Modify: `packaging/Sync-SingBoxCore.ps1`
- Test: `crates/core_dist/src/lib.rs`（单元测试）

- [ ] **Step 1: 先写失败测试（`core_dist`）**
  - 在 `crates/core_dist/src/lib.rs` `mod tests` 增加：
    ```rust
    #[test]
    fn windows_386_manifest_and_version_parsing() {
        let m = &CURRENT_WINDOWS_386;
        assert_eq!(m.os, "windows");
        assert_eq!(m.arch, "386");
        assert_eq!(m.zip_name, format!("sing-box-{}-windows-386.zip", m.version));
        assert_eq!(manifest_for(m.version, "386").unwrap().arch, "386");
        assert_eq!(
            manifest_for(m.version, "amd64").unwrap_err().code,
            ErrorCode::CoreArchMismatch
        );
        let sample = format!(
            "sing-box version {}\n\nEnvironment: go1.26.12 windows/386\nTags: with_gvisor,with_quic,with_clash_api\n",
            m.version
        );
        let info = parse_and_verify_version_output(m, &sample, "sha".into()).unwrap();
        assert_eq!(info.arch, "386");
        let wrong = sample.replace("windows/386", "windows/amd64");
        assert_eq!(
            parse_and_verify_version_output(m, &wrong, "sha".into()).unwrap_err().code,
            ErrorCode::CoreArchMismatch
        );
    }
    ```
  - 运行 `cargo test -p chengliu-core-dist windows_386_manifest_and_version_parsing` → 失败（`CURRENT_WINDOWS_386` 未定义）。

- [ ] **Step 2: 修改 `core-manifest.json` 与 `build.rs`**
  - `core-manifest.json` 增加 `"windows_386": { "arch": "386", "zip_name": "sing-box-1.14.11-windows-386.zip", "download_url": "https://github.com/SagerNet/sing-box/releases/download/v1.14.11/sing-box-1.14.11-windows-386.zip", "zip_size_bytes": 25082196, "zip_sha256": "03a2353b29911a04cc2bfcc2c929cd8fa8e9ff0c8e66dbed2cdc09fae98d83d1", "exe_sha256": "6064816b11055a38cb65042e19ad7e64c64272eff01bc9d4b415f810f3e538a2" }`（放在 `amd64` 之后）。
  - `build.rs` `ManifestFile` 增加 `windows_386: ArchRelease`（字段名用 `#[serde(rename = "windows_386")]` 或直接 `windows_386`，Rust 标识符合法）。
  - `validate_arch(&parsed.version, "windows", "zip", "386", &parsed.windows_386);` 并 `emit_release("CURRENT_WINDOWS_386", ..., "386" 对应的 arch 字段由 r.arch 输出)`。

- [ ] **Step 3: 更新 `core_dist/src/lib.rs` 的 `current_manifest` 与 `manifest_for`**
  - `current_manifest()`：
    - Linux：`aarch64` → `CURRENT_LINUX_ARM64`，否则 `CURRENT_LINUX_AMD64`。
    - Windows：`aarch64` → `CURRENT_WINDOWS_ARM64`；`x86` → `CURRENT_WINDOWS_386`；否则 `CURRENT_WINDOWS_AMD64`。
  - `manifest_for(version, arch)` 支持 `"386"`（匹配 `CURRENT_WINDOWS_386.version`），`"386"` 版本不符返回 `CoreVersionMismatch`，其它未知 arch 返回 `CoreArchMismatch`。
  - 单元测试中原本用 `current_manifest()` 默认值的用例注意区分显式传入 manifest。

- [ ] **Step 4: 修改助手 `startup.rs` 架构映射**
  - 替换为：
    ```rust
    let arch = if cfg!(target_arch = "aarch64") {
        "arm64"
    } else if cfg!(target_arch = "x86") {
        "386"
    } else {
        "amd64"
    };
    ```

- [ ] **Step 5: 更新 `packaging/Sync-SingBoxCore.ps1` 同步并校验 386 条目，支持 `-CoreArch` 指定暂存架构**
  - 新增参数 `[ValidateSet('amd64','arm64','386')] [string]$CoreArch = 'amd64'`。
  - 升级 sing-box 版本（`[version]$latestVer -gt [version]$currentVer`）时：同时要求 `windows-386.zip` 资产存在、具备 GitHub `digest` sha256；在 `-UpdateManifest` 时下载校验 `amd64` 与 `386`（记录各自 `exe_sha256`，`arm64`/Linux 的 `exe_sha256` 仍为 `$null`），写入 `$nextManifest.windows_386`。
  - 非升级分支：根据 `-CoreArch` 选择 `$manifest.amd64` / `$manifest.arm64` / `$manifest.windows_386`，校验 ZIP 时传入对应 `-ExpectedArch`（`'amd64'` / `'arm64'` / `'386'`），并运行对应架构 `sing-box.exe version`（本机 WoW64 可跑 386；arm64 包不能跑 `version`，脚本只在 `CoreArch -eq 'arm64'` 时跳过本机执行 `version`/`check`、仅校验 ZIP 内文件名/SHA256——现有脚本本身只校验 amd64，本次将执行校验保留给 `amd64` 与 `386`，`arm64` 仅做摘要与条目校验）。
  - `-StageDirectory` 写入所选 `$CoreArch` 的 ZIP 与 `THIRD_PARTY_SING_BOX_LICENSE.txt`（notice 中标注对应 `windows/<arch>`），保证 x64 默认行为完全不变。

- [ ] **Step 6: 测试**
  - `cargo test -p chengliu-core-dist` 全过。
  - `pwsh -NoProfile -File packaging/Sync-SingBoxCore.ps1 -SkipUpdateCheck -CoreArch 386 -CheckOnly` → 下载（或命中缓存）并校验 386 ZIP，`Environment: windows/386`、tags、`check docs/examples/structure-only.json` 全过。
  - 在临时目录测试 `-StageDirectory` 暂存出 `bundled/sing-box-1.14.11-windows-386.zip`（测试后清理临时目录）。

---

### Task 3: 更新器按位数严格匹配 MSI

**Files:**
- Modify: `crates/app/src/service/update.rs:160-174` 与 `select_msi_asset`（223-253）及单测
- Modify: `crates/app/tests/update.rs:131-135,256-260`

- [ ] **Step 1: 先写失败单测（架构标记与文件选择）**
  - 把 `current_arch_markers` / `other_arch_markers` 拆为可传参纯函数 `arch_markers_for(target_arch: &str) -> (&'static [&'static str], &'static [&'static str])`：
    - `x86` → preferred `&["x86", "i686", "ia32"]`，excluded `&["x64", "amd64", "x86_64", "arm64", "aarch64"]`
    - `aarch64` → preferred `&["arm64", "aarch64"]`，excluded `&["x64", "amd64", "x86_64", "x86"]`
    - 其它（x64）→ preferred `&["x64", "amd64", "x86_64"]`，excluded `&["arm64", "aarch64", "x86", "i686"]`
  - 匹配方式改为“文件名分隔符 token 精确匹配”：把文件名小写后按非字母数字字符切分成 token（`split(|c: char| !c.is_ascii_alphanumeric()).filter(|s| !s.is_empty())`），preferred/excluded 也按 token 比较——`"x86"` 不会误命中 `"x86_64"`，`"x64"` 也不会误命中。
  - 单测覆盖：给定 `[Chengliu-1.0.0-x64.msi, Chengliu-1.0.0-x86.msi, Chengliu-1.0.0-arm64.msi]`，`select_msi_asset_for_arch(assets, "x86")` 只选 `-x86.msi`，`"x86_64"` 只选 `-x64.msi`，`"aarch64"` 只选 `-arm64.msi`；只有 `-x64.msi` 时 `"x86"` 返回 `None`（不会回退去下载 x64 安装包）。
  - 保留无架构后缀的 neutral `.msi` 回退规则（既不命中 preferred 也不命中 excluded 的 `.msi`）。
  - 运行 `cargo test -p chengliu-app --lib picks_matching_arch_msi` → 先失败。

- [ ] **Step 2: 实现并让 `select_msi_asset` 调用 `current_arch_markers()`（基于 `std::env::consts::ARCH`：`x86`/`aarch64`/`x86_64`）**
- [ ] **Step 3: 更新 `crates/app/tests/update.rs` 的 `arch_suffix`：`match std::env::consts::ARCH { "aarch64" => "arm64", "x86" => "x86", _ => "x64" }`（两处）**
- [ ] **Step 4: 运行 `cargo test -p chengliu-app --test update` 与 `--lib` 相关测试全过**

---

### Task 4: WoW64 / x64 真内核系统代理端到端冒烟测试（TDD 先落地测试）

**Files:**
- Create: `crates/app/tests/system_proxy_smoke.rs`（`#![cfg(windows)]`）

测试设计（已在 386 `sing-box.exe` 上验证协议与路由结果）：
- 辅助函数起两个**本地 VLESS 上游 sing-box 进程**（使用 `current_manifest()` 对应的官方 sing-box 二进制，版本/摘要已由 `prepare_core_offline` 或 `verify_and_extract_zip` 校验）：
  - 每个上游配置：`inbounds: [{"type":"vless","tag":"in","listen":"127.0.0.1","listen_port":vport,"users":[{"name":"u","uuid":UUID}]}]`，`outbounds: [{"type":"http","tag":"marker","server":"127.0.0.1","server_port":marker_port}]`，`route: {"final":"marker"}`，`log: {"level":"warn"}`。
  - 每个 marker 监听 `127.0.0.1:marker_port`（Rust `std::net::TcpListener` 非阻塞/循环 accept 线程）：读到 `\r\n\r\n`；若以 `CONNECT ` 开头，先回 `HTTP/1.1 200 Connection established\r\n\r\n`，继续读到 `\r\n\r\n`；记录对应上游计数并回 `HTTP/1.1 200 OK\r\nContent-Length: N\r\nConnection: close\r\n\r\nUP1`（或 `UP2`）。
  - 另起一个本地直连目标监听 `target_port`：按同样方式回 body `DIRECT_TARGET`。
- 客户端原始配置（满足白名单：`selector` + `vless`（无 TLS）+ `direct` + `hosts` DNS + loopback `mixed` 入站）：
  ```json
  {
    "log": {"level": "warn"},
    "dns": {"servers": [{"type": "hosts", "tag": "hosts", "predefined": {"probe.test": ["127.0.0.1"], "rule-only.test": ["127.0.0.1"]}}], "final": "hosts"},
    "inbounds": [{"type": "mixed", "tag": "in", "listen": "127.0.0.1", "listen_port": 0}],
    "outbounds": [
      {"type": "selector", "tag": "节点选择", "outbounds": ["节点一", "节点二"], "default": "节点一"},
      {"type": "vless", "tag": "节点一", "server": "127.0.0.1", "server_port": VPORT1, "uuid": "00000000-0000-4000-8000-000000000001"},
      {"type": "vless", "tag": "节点二", "server": "127.0.0.1", "server_port": VPORT2, "uuid": "00000000-0000-4000-8000-000000000001"},
      {"type": "direct", "tag": "direct"}
    ],
    "route": {
      "rules": [
        {"action": "sniff"},
        {"domain": ["rule-only.test"], "outbound": "direct"}
      ],
      "final": "节点选择"
    }
  }
  ```
  - 通过 `TcpStream` 直接连 `127.0.0.1:<local_proxy_port>` 发送 `GET http://<host>:<target_port>/ HTTP/1.1\r\nHost: <host>\r\nConnection: close\r\n\r\n` 并读完整响应体（带读超时 10s，重试若干次等待上游就绪）。预期矩阵：
    - `Rule`：`probe.test` → `UP1`（选节点二后 `UP2`），`rule-only.test` → `DIRECT_TARGET`
    - `Global`：`probe.test` → `UPx`，`rule-only.test` → `UPx`
    - `Direct`：两者均 → `DIRECT_TARGET`，且 marker 计数不增长
- 运行时参数：`AppService` + `WindowsKernelRuntime::new(HelperLaunchMode::DirectForTests { helper_exe, protected_root }, store.clone())`，`AppConfig { allow_loopback_urls_for_tests: true, test_no_tun: false, .. }`，`preferences` 设置 `proxy_mode = LocalProxy`, `auto_set_system_proxy = true`, `local_proxy_port = free_port()`, `local_proxy_routing_mode = Rule`。
- 测试前用 `prepare_core_offline(zip_path)` 安装 `current_manifest()`（zip 从 `Sync-SingBoxCore.ps1 -CoreArch <manifest.arch>` 或 `download_official_zip(current_manifest(), ...)` 获得并命中 `target/core-cache` / temp 缓存）。
- 流程与断言：
  1. 若编译目标为 `target_arch = "x86"`，断言 `current_manifest().arch == "386"`，`verified.arch == "386"`，`current_manifest().zip_name` 含 `-windows-386`；否则匹配 `current_manifest().arch`。
  2. `preview_import_file` → `stage_rules`（断言 `kernel_check_passed == true`，证明 386 `sing-box check` 对 LocalProxy + Tun 生成配置都通过）→ `commit_profile(..., activate: true)`。
  3. 从注册表 `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings` 读取基线 `ProxyEnable`/`ProxyServer`（测试内直接用 `windows::Win32::System::Registry` API）。
  4. `connect` → 等待 `phase == Connected`（超时 45s，失败时打印 `last_error` / `startup_diagnostics` / `logs`）。断言 `system_proxy_active == true`、注册表 `ProxyEnable == 1` 且 `ProxyServer` 指向本端口，并用 `reg.exe query`（64 位系统进程）交叉验证非 WOW64 视图同样可见。
  5. 按上面矩阵验证三种 `set_routing_mode` + `select_node` 的真实 HTTP 代理响应体。
  6. `disconnect(None)` → `Disconnected`、`!system_proxy_active`、注册表 `ProxyEnable`/`ProxyServer` 恢复基线、`!protected_root.join("recovery.json").exists()`。
  7. 再次 `connect` 至 `Connected`；用 `OpenProcess(PROCESS_TERMINATE)` + `TerminateProcess` 强杀命令行包含当前 `session_id` 的 `chengliu-helper.exe`（通过 `CreateToolhelp32Snapshot` 找 PID 或用 PowerShell CIM 查命令行取 PID，优先 `powershell -NoProfile -Command` 简单可靠，拿到 PID 后用 `TerminateProcess` 杀）。轮询确认 `kernel_pid`（sing-box）也被 Job Object 连带结束，而注册表 `ProxyEnable` 仍为 `1`（残留现场）。用同一 `store` 与 `protected_root` 新建 `AppService` → `recheck_recovery()` → 断言恢复无残留（`!recovery_pending` / `recovery_items.is_empty()`、`!root.join("recovery.json").exists()`），且注册表 `ProxyEnable`/`ProxyServer` 已还原基线。
  8. 外层 `CleanupGuard`（`Drop` 中用独立 `std::thread` + `new_current_thread` runtime + 超时执行 `disconnect`/`stop_session`/`recheck_recovery`）保证断言失败时也不把 CI runner 留在开代理状态。

- [ ] **Step 1: 编写测试文件**
- [ ] **Step 2: 本机 x64 先跑通（确认测试逻辑正确）**
  - 构建 helper：`cargo build --locked -p chengliu-windows-helper`
  - 缓存官方 x64 zip 到 `target/core-cache/`（仓库已有 `sing-box-1.14.11-windows-amd64.zip`）
  - `cargo test --locked -p chengliu-app --test system_proxy_smoke -- --ignored --nocapture`（测试标记 `#[ignore = "requires real sing-box and local system proxy changes"]`，与 `real_recovery.rs` 一致，CI 显式 `--ignored` 调用，避免普通单测改系统代理）
- [ ] **Step 3: 本机 i686 跑通（WoW64 实测 32 位后端 + 32 位助手 + 386 内核）**
  - `cargo build --locked --target i686-pc-windows-msvc -p chengliu-windows-helper`
  - 运行 386 内核离线缓存脚本准备 zip
  - `cargo test --locked --target i686-pc-windows-msvc -p chengliu-app --test system_proxy_smoke -- --ignored --nocapture` → 全链路断言通过

---

### Task 5: 原生 Win32 精简客户端 `chengliu-win32.exe`

**Files:**
- Modify: `Cargo.toml`（`members` 增加 `"crates/win32_client"`）
- Create: `crates/win32_client/Cargo.toml`
- Create: `crates/win32_client/src/main.rs`
- Create: `crates/win32_client/src/app.rs`（后台服务与导入/动作封装，便于非 UI 单元测试）
- Create: `crates/win32_client/src/ui.rs`（Win32 窗口、控件、托盘菜单与消息循环，仅 `cfg(windows)`）
- Create: `crates/win32_client/src/service.rs`（初始化 `AppService`：强制 `ProxyMode::LocalProxy`、数据目录与单实例保护，核心逻辑可测）
- Modify: `packaging/Set-HelperDigest.ps1`（增加可选 `-RunnerFileName`，默认 `'chengliu.exe'` 不变）

**界面与行为要求（第一阶段只做系统代理，依据 `docs/09`）：**
- 窗口标题：`澄流 32 位预览（系统代理）`，大小约 680×600，经典内置控件类（`STATIC`, `BUTTON`, `EDIT`, `LISTBOX`, `COMBOBOX`），无需 COM 或 `InitCommonControlsEx`。
- 控件：
  - 状态标签 `STATIC`（连接阶段、系统代理是否开启、当前节点、当前路由模式、内核版本/架构 `windows/386`）。
  - 路由模式单选按钮 `规则` / `全局` / `直连`（点击调用 `svc.set_routing_mode(...)`，离线记住、在线实时切）。
  - 连接/断开主按钮（连接中禁用重复点击；未连接有活动配置时可点连接；连接中可断开）。
  - 配置下拉框 `COMBOBOX`（列出 `snap.profiles` 名称，切换调 `svc.activate_profile(id, false)`；当前活动项选中）。
  - 节点列表 `LISTBOX`（列出活动配置的 `profile.nodes` `tag`，显示当前选中项；点击调 `svc.select_node(session_id_if_connected, selector_tag, tag)`，未连接时 `select_node(None, ...)` 记为首选节点）。
  - 订阅导入：`EDIT`（URL）+ `BUTTON` `导入订阅`（后台任务执行 `preview_import_url(url, false, None)` → `stage_rules` → `commit_profile`，结果写回状态提示）。
  - 文件导入：`EDIT`（本地 JSON 路径，支持把 `.json` 文件拖到窗口自动填入——`DragAcceptFiles` + `WM_DROPFILES`）+ `BUTTON` `导入文件`（`preview_import_file` → `stage_rules` → `commit_profile`）。
  - 内核按钮：`安装/更新内核`（未就绪时后台调用 `prepare_core_online()` 下载官方 386 包，验证 SHA-256、版本、`windows/386` 架构后安装）。
  - 提示标签：注明“32 位第一阶段仅支持系统代理模式，TUN 暂不可用”。
- 后台与线程模型：
  - `main` 启动一个 multi-thread tokio runtime（或 2 个 worker 线程的 runtime），在服务线程里 `AppService::new` 并强制 `prefs.proxy_mode = ProxyMode::LocalProxy`，若存储偏好里为 `Tun` 则自动改回 `LocalProxy`（防止 32 位上误启 TUN/UAC）；`inspect_recovery().await`。
  - 后台任务循环：`tokio::select!` 监听 `svc.subscribe_events()` 或每 500ms tick，把 `svc.get_snapshot()` 存入 `Arc<Mutex<SnapCache>>`（含 `busy: bool`、导入/操作提示 `notice: Option<String>`），并 `PostMessageW(hwnd_raw, WM_APP_REFRESH, 0, 0)`。`hwnd_raw` 以 `isize` 传递（避免 `HWND` 非 Send 问题）。
  - UI 线程收到 `WM_APP_REFRESH`（或点击动作前）只读取 `Mutex` 缓存刷新控件文本/列表选中项（用 `CB_SETCURSEL` / `LB_SETCURSEL` 更新选中索引，避免每次清空列表导致闪烁）。
  - UI 按钮回调通过 `tokio::runtime::Handle::spawn`（`Handle` 可 `Send`/`Clone`）发起异步调用，置 `busy = true`，结束后写 `notice` 并 `PostMessageW` 通知刷新；任何错误只更新 UI 状态标签，绝不 `unwrap`/`panic` 到窗口过程。
- 托盘与退出：
  - 启动时 `Shell_NotifyIconW(NIM_ADD)` 添加托盘图标（`LoadIconW(None, IDI_APPLICATION)`），回调消息 `WM_APP_TRAY`。
  - 左键双击/单击显示主窗口并置前；右键弹出菜单：`显示窗口`、`连接`/`断开`、`退出`（`CreatePopupMenu`/`AppendMenuW`/`SetForegroundWindow`/`TrackPopupMenu`/`DestroyMenu`）。
  - 关闭主窗口（`WM_CLOSE`）默认最小化隐藏到托盘（不退出），菜单“退出”或托盘退出才执行退出流程：禁用控件，后台任务执行 `svc.disconnect(None).await`（若已连接，最多等待 15s）→ 回到 UI 线程 `Shell_NotifyIconW(NIM_DELETE)`、`DestroyWindow`、`PostQuitMessage(0)`。`WM_DESTROY` 也保证 `PostQuitMessage(0)`。
  - 单实例：`CreateMutexW(None, false, "Local\\ChengliuWin32Preview")`，若 `GetLastError() == ERROR_ALREADY_EXISTS` 弹 `MessageBoxW` 提示并直接退出（不连接后端）。
- 非 Windows 平台 `main.rs` 仅编译一个打印不支持提示的空 `main`（所有依赖放 `[target.'cfg(windows)'.dependencies]`），保证跨平台 `cargo check` 不炸。
- `Set-HelperDigest.ps1` 加 `[string]$RunnerFileName = 'chengliu.exe'`，`$runner = (Get-Item -LiteralPath (Join-Path $BundleDirectory $RunnerFileName)).FullName`。打包预览目录时以 `-RunnerFileName 'chengliu-win32.exe'` 嵌入 32 位助手 SHA-256 RCDATA（有摘要后 `ElevatedUac` 路径也可安全校验助手，且便于将来扩展）。

**测试：**
- `crates/win32_client/src/service.rs` 与 `app.rs` 中非 Win32 消息循环的纯逻辑写单元测试（如：`ensure_local_proxy_prefs` 把 Tun 偏好改成 LocalProxy、节点选择 ID 映射、错误消息提取、`runner` 资源写入脚本参数测试 `Test-ReleaseAssets.ps1` 若涉及则不破坏现有断言）。
- `cargo test -p chengliu-win32-client`（x64）与 `cargo build --target i686-pc-windows-msvc -p chengliu-win32-client -p chengliu-windows-helper` 通过，确认生成 I386 `chengliu-win32.exe`。
- 本机 WoW64 启动冒烟：用脚本校验 PE Machine == `0x014c`，后台拉起程序确认进程存活且主窗口可创建（启动后通过托盘/WM_CLOSE/命令行 `--self-test-exit` 自动退出模式优雅退出——提供隐藏参数 `--smoke-exit-after-ms N` 仅供自动化自检，连接内核未启动时不触碰系统代理，仅验证 UI 与 `AppService` 初始化不崩溃）。

---

### Task 6: 独立 GitHub Actions 验证工作流（不进入正式发布）

**Files:**
- Create: `.github/workflows/windows-x86.yml`

- 触发器：`push`（所有分支）、`pull_request`、`workflow_dispatch`（与 `windows.yml`/`linux.yml` 风格一致，但**不被 `release.yml` 调用**，也无 `contents: write` 权限，只 `contents: read`）。
- `runs-on: windows-latest`（x64 runner，通过 WoW64 运行 32 位产物），`timeout-minutes: 45`，`permissions: contents: read`。
- 步骤：
  1. checkout、`dtolnay/rust-toolchain@stable`（`targets: i686-pc-windows-msvc`, `components: clippy`）。
  2. `cargo check --locked --target i686-pc-windows-msvc -p chengliu-core-dist -p chengliu-windows-helper -p chengliu-windows-runtime -p chengliu-app -p chengliu-win32-client --all-targets`
  3. `cargo clippy --locked --target i686-pc-windows-msvc -p chengliu-core-dist -p chengliu-windows-helper -p chengliu-windows-runtime -p chengliu-app -p chengliu-win32-client --all-targets -- -D warnings`
  4. `cargo test --locked --target i686-pc-windows-msvc -p chengliu-core-dist --lib`（32 位二进制在 WoW64 下真实执行单测）
  5. 构建 32 位助手与客户端：`cargo build --locked --target i686-pc-windows-msvc -p chengliu-windows-helper -p chengliu-win32-client`
  6. 下载并校验官方 386 内核：`./packaging/Sync-SingBoxCore.ps1 -SkipUpdateCheck -CoreArch 386 -CheckOnly`（同时写缓存到 `target/core-cache`，供 `download_official_zip` 之外的测试缓存读取）。
  7. 运行 i686 `m0_real_singbox` 非忽略测试（若已改为 `current_manifest()` 架构自适应，断言其用 386 内核完成真实 helper IPC、Job Object、节点选择、Clash API、LocalProxy 系统代理开关与断开清理）：
     `cargo test --locked --target i686-pc-windows-msvc -p chengliu-windows-runtime --test m0_real_singbox -- --nocapture`
  8. 运行 i686 `AppService` 级系统代理冒烟（三模式真实 HTTP 流量、节点切换、退出恢复、强杀助手崩溃恢复）：
     `cargo test --locked --target i686-pc-windows-msvc -p chengliu-app --test system_proxy_smoke -- --ignored --nocapture`
  9. 客户端 GUI/服务 WoW64 自检：`target/i686-pc-windows-msvc/debug/chengliu-win32.exe --smoke-exit-after-ms 5000`（带隔离 `--data-dir` 临时目录），退出码必须为 0。
  10. 生成**未签名预览便携包（仅上传 workflow artifact，绝不发 Release）**：
      - 组装目录 `target/x86-preview/chengliu-x86-preview/`：`chengliu-win32.exe`、`chengliu-helper.exe`（均来自 i686 release 构建或 debug 构建，CI 里用 `--release` 体积更小）、`chengliu.portable` 标记文件（标记便携数据目录，注意 `uses_msi_channel` 和 `ProfileStore` 默认目录逻辑——`chengliu-win32` 默认用 `ProfileStore::default_root`，预览包支持 `--data-dir` 即可，不必写 `chengliu.portable` 干扰 MSI 逻辑）、`bundled/` 386 官方 zip 与许可证（`Sync-SingBoxCore.ps1 -SkipUpdateCheck -CoreArch 386 -StageDirectory ...`）。
      - `./packaging/Set-HelperDigest.ps1 -BundleDirectory ... -RunnerFileName 'chengliu-win32.exe'` 写入并核验助手摘要。
      - 生成 `SHA256SUMS-x86-preview.txt` 并压缩为 zip，用 `actions/upload-artifact@v4` 上传名为 `chengliu-x86-wow64-preview-unsigned` 的构建产物（`if-no-files-found: error`）。说明清楚：这不是正式发行资产，未经 32 位真机/虚拟机验证。

---

### Task 7: 文档更新与回归验证

**Files:**
- Modify: `docs/09-windows-x86.md`（更新“结论/进度”：记录第一阶段 i686 编译阻塞已解决、386 内核受信清单与架构过滤已支持、原生 Win32 精简客户端 `chengliu-win32.exe` 已覆盖导入/选节点/三种路由模式/连接/托盘退出、WoW64 云端冒烟测试入口与产物位置，明确 Step 2 仍需隔离 Windows 10 32 位真机/虚拟机验证 TUN 与低内存后才能决定正式发行）

- 回归命令：
  - `cargo test --locked -p chengliu-core-dist -p chengliu-app -p chengliu-windows-helper -p chengliu-windows-runtime`
  - `cargo test --locked --test m1_acceptance --test session_regression --test proxy_modes --test update --test bundled_core`（在 `windows.yml` 相同命令下跑）
  - `cargo clippy --locked --workspace --all-targets -- -D warnings`
  - `pwsh -NoProfile -File packaging/Test-ReleaseAssets.ps1` 与 `./packaging/Test-WindowsBaseline.ps1`（确认未影响 x64 安装包与校验逻辑）
  - 本机 i686 相关 check / test 重跑通过。

- 分支推送与云端核验：
  - 推送到新分支 `feat/windows-x86-phase1`（不打 `v*` 标签、不合并 main 前先在分支上把 Actions 跑绿，绝不触发 `release.yml`）。
  - 通过 GitHub Actions API（用 `git credential fill` 获取 token 调 `https://api.github.com/repos/1823616178/sing-for-windows/actions/...`，或用 git push 触发 `windows-x86.yml` 的 `push`）跟踪 `Windows x86 verification` 工作流至完成；若失败，下载日志定位并修复，直到云端通过。
  - 向用户汇报本机 WoW64 实测结果、GitHub Actions 运行链接、未发布正式 x86 安装包的原因（待 Step 2 32 位真系统验证）以及后续选项。
