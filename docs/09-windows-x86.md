# 09　32 位 Windows 移植评估与第一阶段验证

## 结论与当前状态

现有正式版的 Setup、Portable 和 MSI 仍是 **x86-64（x64）**，正式发版流程（`release.yml`）没有生成或上传任何 x86 资产。

32 位 Windows 采用独立客户端路线：**Rust 后端 + 原生 Win32 精简客户端 + 386 内核**，第一阶段只做系统代理。第一阶段的可运行性验证代码已经实现，并在 64 位 Windows 的 WoW64 兼容层上通过本机真内核测试；尚未在真实 32 位 Windows 系统或虚拟机中验证，因此**暂不发布正式 x86 安装包**。

若必须完全保留现有 Flutter 界面，仍需暂缓 32 位发行并继续维护 x64 版，因为 Flutter 官方桌面目标只有 x64 和 Arm64。

## 各层复用与 32 位改造结果

| 层 | 原约束 | 当前实现状态 |
| --- | --- | --- |
| 桌面界面 | Flutter 官方不支持 Windows x86 目标。 | 新增 `crates/win32_client`（二进制 `chengliu-win32.exe`），直接用 `windows` crate 的 Win32 窗口、经典控件和托盘菜单调用 `AppService`，不依赖 Flutter，也未引入新 UI 框架依赖。 |
| 后端与助手 | Rust 依赖与 Win32 句柄、packed 结构体引用、IPC、VC 运行库需验证。 | `chengliu-app`、`chengliu-windows-helper`、`chengliu-windows-runtime`、`chengliu-core-dist` 已全目标通过 `i686-pc-windows-msvc` 编译与 clippy。修复了 3 处 x86 下 `E0793` 未对齐 packed 字段引用（`win_net/repair.rs` 的 `ClassGuid`/`Flags` 和 `elevation.rs` 的 `hProcess`）。LocalProxy 助手默认非提权启动，不需要 UAC。 |
| 代理内核 | 官方提供 `windows-386.zip`，原代码把非 ARM64 Windows 映射为 `amd64`。 | 官方 `sing-box-1.14.11-windows-386.zip` 已固定大小、ZIP SHA-256 和解压后 `sing-box.exe` SHA-256，写入 `core-manifest.json` 的 `windows_386` 条目与 `CURRENT_WINDOWS_386` 常量。`current_manifest()`、`manifest_for("386")` 和助手启动校验支持 `386`，严格拒绝架构不符的内核；`Sync-SingBoxCore.ps1` 支持 `-CoreArch 386` 并在升版时同步固定 386 摘要；`Copy-VcRuntime.ps1` 支持 `-Arch x86` 拷贝签名校验过的 32 位 `vcruntime140.dll`。 |
| 分发和更新 | 原更新过滤在非 ARM64 下默认匹配 x64，且子串匹配会混淆 `x86` 与 `x86_64`。 | 更新器 `select_msi_asset` 改为分隔符边界上的架构 token 精确匹配：`x86` 只匹配 `-x86.msi` 等 `x86` 标记，绝不回退下载 `x64` 或 `x86_64` 安装包；x64/arm64 行为保持不变。`Set-HelperDigest.ps1` 新增可选 `-RunnerFileName`（默认仍为 `chengliu.exe`），可为 Win32 客户端嵌入并核验助手 SHA-256 资源。 |
| TUN | 32 位 TUN 驱动、权限和 DNS 恢复未验证。 | 第一阶段客户端强制使用 `ProxyMode::LocalProxy`（若旧偏好为 TUN 会自动改回 LocalProxy），界面明确标注 TUN 未验证并禁用，不发起 TUN 连接或 TUN 提权。 |

## 第一阶段客户端功能（`chengliu-win32.exe`）

- **导入配置**：订阅 URL 导入、本地 JSON 路径导入、把 `.json` 文件拖入窗口自动导入。完整走 `preview_import_*` → `stage_rules`（含真实 `sing-box check`）→ `commit_profile` 白名单与安全校验流程。
- **内核准备**：程序目录存在 `bundled/` 官方 386 压缩包时由 `AppService` 启动自动校验安装，也可点「安装/更新内核」重新校验安装或在线下载官方 386 内核。
- **节点选择与分流**：配置下拉框切换当前配置、节点列表选择节点（在线时实时切换，未连接时记为首选节点），「规则 / 全局 / 直连」三个单选按钮支持在线实时切换与离线预选。
- **连接与系统代理**：一键连接 / 断开，界面显示连接阶段、系统代理开关与端口、分流模式、当前节点和内核版本架构。内置「重新检查网络」按钮处理异常退出后的恢复检查。
- **托盘与退出**：托盘菜单提供「显示窗口 / 连接或断开 / 退出」，左键点击显示主窗口。点击主窗口右上角 X 隐藏到托盘；托盘「退出」会先异步执行断开并恢复 Windows 系统代理（带超时兜底），完成后删除托盘图标并退出。同一数据目录有单实例互斥保护。
- **防助手篡改**：预览包通过 `Set-HelperDigest.ps1 -RunnerFileName chengliu-win32.exe` 把 32 位助手 SHA-256 嵌入客户端 RCDATA，供提权路径严格核对。

## 已完成的本机 WoW64 验证

在 x64 Windows 主机上，后端测试程序、`chengliu-helper.exe`、`chengliu-win32.exe` 均为 32 位 PE（Machine `0x014c` I386），由官方 `windows/386` 1.14.11 内核配合运行：

1. **编译与静态检查**
   - 相关 5 个 crate `--all-targets` 在 `i686-pc-windows-msvc` 下 `cargo check` 和 `cargo clippy -D warnings` 全部零警告通过。
   - `chengliu-core-dist` 5 项 32 位单测全部通过；`m0_real_singbox` 改为按 `current_manifest()` 自适应架构后，3 项 32 位真内核 IPC / Job Object / Clash API / LocalProxy 测试通过（1 项需提权的 TUN 用例保持忽略）。
2. **AppService 级系统代理与崩溃恢复冒烟（`crates/app/tests/system_proxy_smoke.rs`）**
   - 测试在本地回环启动两个独立的上游 sing-box 进程（VLESS 入站 → 本地标记 HTTP 上游代理），外加本地直连标记目标，客户端配置完全满足现有白名单（`selector` + `vless` + `direct` + `hosts` DNS）。
   - 32 位和 x64 构建下均通过：
     - 核心安装与 `windows/386`（或 x64 `amd64`）架构校验、导入预览、`stage_rules` 双模式 `sing-box check`、配置提交。
     - LocalProxy 连接后 HKCU `Internet Settings` 与外部 `reg.exe` 均确认系统代理已开启并指向本进程端口。
     - 真实 HTTP 代理流量验证：规则模式下普通域名走当前上游、`rule-only.test` 走直连；在线 `select_node` 后请求从上游 1 切换到上游 2；全局模式下 `rule-only.test` 也改走上游；直连模式下两个域名都直连本地目标且上游标记计数不再增长；切回规则后恢复分流。
     - 正常断开退出后注册表 `ProxyEnable` 与 `ProxyServer` 恢复基线，`recovery.json` 清除。
     - **仅强杀助手（看门狗子进程存活）**：sing-box 随 Job Object `KILL_ON_JOB_CLOSE` 退出，看门狗自动把系统代理还原到基线，账本保留给正常恢复流程；新建 `AppService` 调 `recheck_recovery()` 后账本清除且注册表保持基线。
     - **先杀看门狗再杀助手（模拟掉电/进程树全灭）**：内核被 Job Object 终止，注册表系统代理保持 `ProxyEnable=1` 孤儿残留、账本保留；新建 `AppService` 调 `recheck_recovery()` 后系统代理完整还原基线、账本清除、会话端口关闭。
3. **原生 Win32 GUI 端到端驱动验证**
   - 在 32 位 `chengliu-win32.exe`（含内置 `bundled/` 386 内核包、`x86` `vcruntime140.dll`、已嵌入助手 SHA-256 资源）上通过 Win32 控件消息实测：
     - 窗口正常创建、中文渲染与排版无重叠；内置 386 内核启动自动校验就绪。
     - 点「导入文件」成功导入测试 JSON（识别 2 个节点）。
     - 点「连接」进入已连接并开启系统代理（注册表 `ProxyEnable=1`）。
     - 依次点击「全局 / 直连 / 规则」单选按钮，在线状态与分流模式全部实时切换成功。
     - 点按钮断开恢复未连接与系统代理关闭；再次连接后走完整退出流程，进程退出码 `0` 且系统代理恢复关闭。
   - 另验证了隐藏自检参数 `--smoke-exit-after-ms <毫秒>`（配合 `--data-dir` 指定目录）：窗口与服务初始化完成后写出 `smoke-result.json` 并走优雅退出流程，退出码 `0`，供 CI 自动化使用。

## 云端验证与预览产物

- 独立工作流：[`.github/workflows/windows-x86.yml`](../.github/workflows/windows-x86.yml)（`Windows x86 verification`）。
- 只具有 `contents: read` 权限，不被 `release.yml` 引用，不上传任何 GitHub Release 附件，不触发标签或版本号变更。
- 在 GitHub 托管 `windows-latest`（x64）runner 上执行：i686 全目标编译检查、clippy `-D warnings`、32 位单测（含 `chengliu-app` 库单测）、官方 386 内核同步校验、`m0_real_singbox` 和 `system_proxy_smoke` 真内核 WoW64 测试、Release 32 位二进制构建与 PE Machine 校验、预览目录组装与助手摘要嵌入核验、最终暂存 EXE 的 GUI 自检。
- 产物仅作为临时构建产物上传：`chengliu-x86-wow64-preview-unsigned`（14 天保留，内含未签名的 `chengliu-win32.exe`、32 位 `chengliu-helper.exe`、x86 VC 运行库、`bundled/` 官方 386 内核包与许可证、使用说明和 `SHA256SUMS-x86-preview.txt`）。它不是正式发布安装包，也没有 MSI 升级标识或安装器。
- 云端实测结果：该工作流已在 GitHub `windows-latest` runner 上完整跑通（构建记录：[Windows x86 verification](https://github.com/1823616178/sing-for-windows/actions/workflows/windows-x86.yml)）。Release 预览压缩包下载到本地复核通过：包含上述 7 个文件，`chengliu-win32.exe` 与 `chengliu-helper.exe` 均为 PE `0x014c`（I386），包内 `SHA256SUMS-x86-preview.txt` 的 6 项哈希与实际文件全部一致，最终暂存 EXE 的 8 秒 GUI 自检退出码为 0 且 `core_target_arch` 为 `windows/386`。

## 剩余决策步骤（未执行部分）

1. **真实 32 位系统验证（下一步必做，WoW64 不能替代）**
   - 在隔离的 **Windows 10 32 位（x86）虚拟机** 中安装/解压同一预览包，验证系统代理启停、三种分流模式真实上网、导入订阅、节点选择、正常退出和异常退出恢复。
   - 单独验证低内存条件下的稳定性、分应用绕过（`bypass_local_addresses` / 系统代理例外列表）在 32 位 IE/系统组件下的表现，以及重启系统后无残留代理。
   - 如用户要求 32 位 TUN，必须在该 32 位系统上单独验证 wintun 驱动位数、管理员权限、路由/DNS 配置和异常退出恢复；未通过前保持 32 位端 TUN 禁用。
2. **投入决策**
   - 只有在真实 32 位系统验证通过、且接受当前 Win32 精简界面（非 Flutter 原界面）后，才进入下一步：x86 专属安装目录、独立 MSI UpgradeCode 与 x86 MSI 升级过滤、独立文件名（`-x86-Setup.exe` / `-x86-Portable.zip` / `-x86.msi`）及独立 `SHA256SUMS` 分发格式。
   - 在此之前不修改 `release.yml` 发布 x86 资产，也不把实验任务加入正式发版依赖链。
