# 07　签名、MSI 打包与应用更新

[返回索引](./README.md)　·　[产品范围](./01-product.md)　·　[实施顺序](./05-delivery.md)

## 应用内更新检测

澄流 Windows 客户端内置基于 **CNB Releases**（`https://cnb.cool/kakusun/sing-box-windows/-/releases`）的版本检测与 MSI 升级能力：

1. **查询方式**：通过 HTTPS 请求 `/-/releases/latest`（仓库暂无发布时自动回退至 `/-/releases` 判定为已是最新），跳过草稿与预发布版本，按语义化版本号与当前客户端版本比对。
2. **隐私边界**：默认在「设置 → 应用更新」提供**启动时自动检查更新**开关；仅请求公开发布元数据，不上传配置、节点、日志或设备标识；离线时静默跳过。
3. **完整性校验**：下载 MSI 时限制最大体积（256 MiB）、校验 Windows MSI OLE 文件头（`D0 CF 11 E0 A1 B1 1A E1`），并强制核对 CNB 附件自带的 SHA-256 摘要（或同版本 `SHA256SUMS.txt`）。校验不通过自动删除临时文件。
4. **安全升级交接**：点击「立即安装更新」时，如当前隧道正在连接，客户端先安全断开并恢复 Windows 系统代理，随后重新复核缓存目录内 MSI 文件与摘要，最后启动系统 `msiexec.exe /i` 向导并退出当前进程，避免文件占用冲突。

## 本地打包 Windows MSI 安装包

前置依赖：Windows x64、Visual Studio C++ / Windows SDK、Rust MSVC、Flutter stable、.NET SDK（用于安装 WiX Toolset v5）。

在仓库根目录执行：

```powershell
pwsh -NoProfile -File packaging/Build-MsiInstaller.ps1 -InstallWix
```

脚本会自动完成：

1. `cargo build --release --locked -p chengliu-windows-helper -p chengliu-bridge`
2. `flutter build windows --release --no-pub`
3. 核对 `chengliu-helper.exe` 与 `chengliu_bridge.dll` 的 SHA-256 与构建产物一致
4. 自动安装 WiX Toolset v5 及 `WixToolset.UI.wixext`（传入 `-InstallWix` 时）
5. 基于 `apps/client/windows/installer/Chengliu.wxs` 生成 `dist/Chengliu-<version>-x64.msi` 与 `dist/SHA256SUMS.txt`

如需使用本机代码签名证书签名，追加 `-CertificateThumbprint <40位SHA1指纹>` 即可。

## CNB CI 自动化打包与发布（`.cnb.yml`）

由于 Flutter Windows 桌面端、MSVC 原生组件与 WiX MSI 必须在 Windows 环境编译，而 CNB 官方云节点目前仅提供 Linux 架构，`.cnb.yml` 使用**组织自托管 Windows Runner**（`runner.namespace: group`，`tags: [windows]`）：

### 1. 注册 Windows 构建节点

1. 打开 CNB 根组织 `kakusun` → **组织设置 → 构建节点**，点击 **+ 新增 Runner**。
2. 为构建机添加标签 `windows` 并保存。
3. 点击该节点行尾的 **连接指引**，在装有 Rust、Flutter、Visual Studio C++ 与 .NET SDK 的 Windows 构建机上执行接入脚本，待状态变为「在线」。

### 2. 触发自动打包与发布

- **推送版本标签（推荐）**：
  ```powershell
  git tag v0.2.0
  git push origin v0.2.0
  ```
  `tag_push` 流水线将自动执行 Clippy、Rust 测试、Flutter 分析与测试、MSI 打包，并调用 `packaging/Publish-CnbRelease.ps1` 自动创建对应 Tag 的 CNB Release，永久上传 `Chengliu-<version>-x64.msi` 与 `SHA256SUMS.txt`。
- **推送 `main` 分支或 PR**：自动执行完整测试与 MSI 打包验证（不发布 Release）。
- **网页手动触发（`web_trigger`）**：在 CNB 仓库页面手动触发打包；若传入环境变量 `RELEASE_TAG`（如 `v0.2.1`），打包完成后同步发布 Release。

### 3. 本地手动发布到 CNB Releases（可选）

若暂未接入 Windows Runner，可在本地打包后直接使用个人访问令牌（需具备 `repo-release:rw` 权限）上传至 CNB Releases：

```powershell
$env:CNB_TOKEN = "<your-cnb-token>"
pwsh -NoProfile -File packaging/Publish-CnbRelease.ps1 -Tag v0.2.0
```
