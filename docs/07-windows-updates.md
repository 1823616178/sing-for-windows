# 07　签名、MSI 打包与应用更新

[返回索引](./README.md)　·　[产品范围](./01-product.md)　·　[实施顺序](./05-delivery.md)

## 应用内更新检测

澄流 Windows 客户端内置基于 **CNB Releases**（`https://cnb.cool/kakusun/sing-box-windows/-/releases`）的版本检测与 MSI 升级能力：

1. **查询方式**：通过 HTTPS 请求 `/-/releases/latest`（仓库暂无发布时自动回退至 `/-/releases` 判定为已是最新），跳过草稿与预发布版本，按语义化版本号与当前客户端版本比对。
2. **隐私边界**：在「设置 → 应用更新」提供**启动时自动检查更新**开关；仅请求公开发布元数据，不上传配置、节点、日志或设备标识；离线时静默跳过。
3. **完整性校验**：下载 MSI 时限制最大体积（256 MiB）、校验 Windows MSI OLE 文件头（`D0 CF 11 E0 A1 B1 1A E1`），并强制核对 CNB 附件自带的 SHA-256 摘要（或同版本 `SHA256SUMS.txt`）。校验不通过自动删除临时文件。
4. **安全升级交接**：点击「立即安装更新」时，如当前隧道正在连接，客户端先安全断开并恢复 Windows 系统代理，随后重新复核缓存目录内 MSI 文件与摘要，最后启动系统 `msiexec.exe /i` 向导并退出当前进程，避免文件占用冲突。

## 每次发布新版全自动打包 MSI 并上传 CNB

由于 CNB 官方云端节点仅提供 Linux 容器，而 Flutter Windows 桌面端与 WiX MSI 需在 Windows 环境编译，项目采用**云端官方 Linux CI 自动校验 + 本地提交/推送新版全自动打包上传 MSI** 的免运维方案（无需自建常驻 Runner）：

### 方式一　双击「build.cmd」（推荐）

先提交本次要发布的改动，确保 `git status --short` 没有输出。在 Windows 上双击项目根目录的 [build.cmd](../build.cmd)，默认递增修订号，并将当前分支和新标签推送到 `origin`，上传到 CNB Releases。需要 PowerShell 7。双击运行会在结束时保留窗口，方便查看结果。

也可以在项目根目录用 PowerShell 运行以下命令。预演允许工作区有改动，只显示计划，不构建、不推送、不上传。

```powershell
.\build.cmd -DryRun
.\build.cmd -Version 0.3.0 -Notes "新增脱敏日志导出"
```

正式发布使用下方同一套 PowerShell 脚本。

```powershell
# 自动递增修订号（如 0.2.0 -> 0.2.1）并全自动完成测试、打包与发布
pwsh -NoProfile -File packaging/Release-Version.ps1 -Bump patch

# 或指定目标版本号与更新说明
pwsh -NoProfile -File packaging/Release-Version.ps1 -Version 0.3.0 -Notes "新增某某功能"
```

脚本会同步更新 `Cargo.toml`、`Cargo.lock` 与 `apps/client/pubspec.yaml`，运行 Rust 和 Flutter 检查，生成 `dist/Chengliu-<version>-x64.msi` 与 `dist/SHA256SUMS.txt`。提交版本号前，脚本会从 MSI 解包核对主程序、助手和桥接库，并检查主程序内置的助手 SHA-256。通过后推送分支与标签，复用 Windows Git 凭据管理器中已保存的 CNB 令牌发布。

上传后脚本会通过客户端使用的 `latest` 接口检查标签和两个附件的 SHA-256。如果只有最后的核验失败，请保留本地 `dist`，用实际发布的标签单独重试核验，避免再次升版。

```powershell
pwsh -NoProfile -File packaging/Test-CnbRelease.ps1 -Tag v0.3.0
```

### 方式二：推版本标签时由 Git `pre-push` Hook 自动打包并上传

首次克隆仓库后执行一次开启 Hook（本工作区已启用）：

```powershell
pwsh -NoProfile -File packaging/Install-GitHooks.ps1
```

开启后：
- 日常 `git push origin main`：**直接秒推，零额外耗时**。
- 推送版本标签（如 `git tag v0.2.1 && git push origin v0.2.1`）：`.githooks/pre-push` 自动拦截，先在本地打包并校验 MSI（失败则阻止推送），再推送标签并自动上传 `Chengliu-<version>-x64.msi` 与 `SHA256SUMS.txt` 到 CNB Releases。
- 如需临时跳过自动打包，使用 `git push --no-verify` 或设置 `SKIP_AUTO_MSI=1`。

## CNB 云端 CI 流水线（`.cnb.yml`）

- **`main` 分支 `push` / `pull_request`**：在 CNB 官方 Linux 云节点自动运行跨平台 Rust crate（`chengliu-contract` / `chengliu-domain` / `chengliu-core-dist`）的 `clippy` 与单测，以及 `flutter analyze` 与全部 Widget 测试。
- **`v*` 标签 `tag_push`**：在 CNB 官方云节点校验标签版本号与 `Cargo.toml` / `pubspec.yaml` 一致，并复核核心单测。
- **`web_trigger_windows_msi`（可选）**：若日后在 `kakusun` 组织下接入带 `windows` 标签的自托管 Windows Runner，也可直接通过 CNB 网页手动触发云端 Windows 打包。

## GitHub Actions 验证

推送代码、提交 PR 或手动运行 [Windows checks](../.github/workflows/windows.yml) 时，Windows Runner 会核对 Rust 和 Flutter 版本，运行静态检查、单元测试、真实内核的无 TUN 集成测试，并验证客户端内嵌的助手 SHA-256。

推送 `vX.Y.Z` 标签时，标签必须与项目版本一致。版本标签和手动运行还会生成未签名的 x64 MSI，核对校验清单后上传到该次工作流的 Artifacts。GitHub 不持有本机签名私钥。正式安装包由本机签名并发布到 CNB，客户端更新仍以 CNB Releases 为准。

## 单独手动打包 / 发布命令

如需代码签名，向 `Build-MsiInstaller.ps1` 或 `Release-Version.ps1` 传入 `-CertificateThumbprint`。默认从 `Cert:\CurrentUser\My` 读取证书。使用计算机证书库时，再传入 `-CertificateStore LocalMachine`。构建会先签名主程序、TUN 助手和 Rust 桥接库的打包副本，再签名最终 MSI，最后生成 SHA-256 校验清单。

可用 `git config --local chengliu.signingThumbprint <40位证书指纹>` 为本机仓库指定当前用户的代码签名证书。手动打包、一键发版和推送标签时共用该配置，显式传入的指纹优先。主程序嵌入同一安装包内助手的 SHA-256，启动助手前核验文件并在握手前核对进程身份。

自签证书适合本机或已配置该证书信任的测试环境。签名工具会校验文件和签名者，Windows 在默认信任配置下仍会将该发布者视为不受信任。

```powershell
# 仅本地打包 MSI（生成 dist/Chengliu-<version>-x64.msi 与 dist/SHA256SUMS.txt）
pwsh -NoProfile -File packaging/Build-MsiInstaller.ps1 -InstallWix

# 仅发布已打包产物到 CNB Releases（自动读取 Git 凭据管理器，或通过 $env:CNB_TOKEN 指定）
pwsh -NoProfile -File packaging/Publish-CnbRelease.ps1 -Tag v0.2.0
```
