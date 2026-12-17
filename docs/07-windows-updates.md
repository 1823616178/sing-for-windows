# 07　签名、Windows 多格式打包与应用更新

[返回索引](./README.md)　·　[产品范围](./01-product.md)　·　[实施顺序](./05-delivery.md)

## 应用内更新检测

澄流 Windows 客户端内置基于 **GitHub Releases**（`https://github.com/1823616178/sing-for-windows/releases`）的版本检测与 MSI 升级能力：

1. **查询方式**：通过 HTTPS 请求 `https://api.github.com/repos/1823616178/sing-for-windows/releases/latest`（仓库暂无发布时自动回退至 `/releases` 判定为已是最新），跳过草稿与预发布版本，按语义化版本号与当前客户端版本比对。
2. **隐私边界**：在「设置 → 应用更新」提供**启动时自动检查更新**开关；仅请求公开发布元数据，不上传配置、节点、日志或设备标识；离线时静默跳过。
3. **完整性校验**：下载 MSI 时限制最大体积（256 MiB）、校验 Windows MSI OLE 文件头（`D0 CF 11 E0 A1 B1 1A E1`），并强制核对 GitHub 附件自带的 SHA-256 摘要（或同版本 `SHA256SUMS.txt`）。发布元数据缺少有效摘要时，缓存、下载和安装均拒绝标记为已校验；下载摘要不一致时自动删除临时文件。
4. **安全升级交接**：点击「立即安装更新」时，如当前隧道正在连接，客户端先安全断开并恢复 Windows 系统代理，随后重新复核缓存目录内 MSI 文件与摘要，最后启动系统 `msiexec.exe /i` 向导并退出当前进程，避免文件占用冲突。

## Windows 安装包与 GitHub 发布

默认的 `-Formats Desktop` 在 Windows 上生成下列四个安装包。三个 EXE 都内嵌同一份 MSI，共用按需 TUN 服务、升级和卸载逻辑。每台电脑只需选择一种安装方式。客户端自动更新始终使用 MSI。

| 格式 | dist 中的文件 | 用途 |
| --- | --- | --- |
| MSI | `Chengliu-<version>-x64.msi` | 直接安装、系统部署及应用内更新 |
| WiX Burn | `Chengliu-<version>-Setup.exe` | 使用 MSI 安装界面的 EXE 引导程序 |
| Inno Setup | `Chengliu-<version>-Inno.exe` | Inno 启动器，支持 `/SILENT` |
| NSIS | `Chengliu-<version>-NSIS.exe` | NSIS 启动器，支持 `/S` |

`-Formats 'Burn,NSIS'` 可选定启动器，脚本始终包含 MSI。只需要 MSI 时使用 `-Formats MSI`。本地一键发布和标签钩子会自动准备缺失的编译工具。手动构建时使用 `-InstallWix -InstallTools`。

可选的 `-Formats All` 还会生成 `Chengliu-<version>-x64.msix`，要求 Windows SDK 和证书链受信任、带私钥的代码签名证书。MSIX 面向 Windows 10 构建 17763 及以上版本，使用独立安装源。设置 `-FeedRoot` 指向 HTTPS 分发目录时还会生成 `Chengliu.appinstaller`，需确保该目录实际提供这两个文件。仅验证结构时使用 `Build-AppInstaller.ps1 -ValidateOnly`，其未签名产物不可发布。

### 方式一　双击「build.cmd」（推荐）

先提交本次要发布的改动，确保 `git status --short` 没有输出。在 Windows 上双击项目根目录的 [build.cmd](../build.cmd)，默认递增修订号，并将当前分支和新标签推送到 `github`，上传到 GitHub Releases。需要 PowerShell 7。新克隆的仓库若将 GitHub 远端命名为 `origin`，请传入 `-Remote origin`。双击运行会在结束时保留窗口，方便查看结果。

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

脚本会同步更新 `Cargo.toml`、`Cargo.lock` 与 `apps/client/pubspec.yaml`，运行 Rust 和 Flutter 检查，生成所选安装包与 `dist/SHA256SUMS.txt`。提交版本号前，脚本会从 MSI 解包核对主程序、助手和桥接库，并检查主程序内置的助手 SHA-256。通过后推送分支与标签，复用 Windows Git 凭据管理器中已保存的 GitHub 令牌，先创建草稿并上传文件，确认各附件摘要一致后公开发布。

上传后脚本会通过客户端使用的 `latest` 接口检查标签、全部安装文件和校验清单的 SHA-256。如果只有最后的核验失败，请保留本地 `dist`，用实际发布的标签单独重试核验，避免再次升版。

```powershell
pwsh -NoProfile -File packaging/Publish-GitHubRelease.ps1 -Tag v0.3.1 -VerifyOnly
```

### 方式二：推版本标签时由 Git `pre-push` Hook 自动打包并上传

首次克隆仓库后执行一次开启 Hook（本工作区已启用）：

```powershell
pwsh -NoProfile -File packaging/Install-GitHooks.ps1
```

开启后：
- 日常 `git push github main`：**直接秒推，零额外耗时**。
- 推送版本标签时，`.githooks/pre-push` 先在本地构建并校验四种桌面安装包，失败时阻止推送。通过后推送标签，上传清单中列出的全部安装文件和清单，并核对正式版的 `latest`。
- 如需临时跳过自动打包，使用 `git push --no-verify` 或设置 `SKIP_AUTO_MSI=1`。

## GitHub Actions 验证

推送代码、提交 PR 或手动运行 [Windows checks](../.github/workflows/windows.yml) 时，Windows Runner 会核对 Rust 和 Flutter 版本，运行静态检查、单元测试、真实内核的无 TUN 集成测试，并验证客户端内嵌的助手 SHA-256。

推送 `vX.Y.Z` 标签时，标签必须与项目版本一致。版本标签和手动运行还会生成未签名的 x64 MSI 和三个 EXE，核对校验清单后上传到该次工作流的 Artifacts。GitHub 不持有本机签名私钥。正式安装包由本机签名并发布到 GitHub，客户端更新仍以 GitHub Releases 为准。

## 单独手动打包 / 发布命令

如需代码签名，向 `Build-MsiInstaller.ps1` 或 `Release-Version.ps1` 传入 `-CertificateThumbprint`。默认从 `Cert:\CurrentUser\My` 读取证书。使用计算机证书库时，再传入 `-CertificateStore LocalMachine`。构建会先签名主程序、TUN 助手和 Rust 桥接库的打包副本，再签名 MSI 和所选 EXE，最后生成 SHA-256 校验清单。

可用 `git config --local chengliu.signingThumbprint <40位证书指纹>` 为本机仓库指定当前用户的代码签名证书。手动打包、一键发版和推送标签时共用该配置，显式传入的指纹优先。主程序嵌入同一安装包内助手的 SHA-256，启动助手前核验文件并在握手前核对进程身份。

自签证书适合本机或已配置该证书信任的测试环境。签名工具会校验文件和签名者，Windows 在默认信任配置下仍会将该发布者视为不受信任。

```powershell
# 手动同步版本后，在本地构建四种桌面安装包和校验清单
pwsh -NoProfile -File packaging/Build-MsiInstaller.ps1 -InstallWix -InstallTools

# 仅发布已打包产物到 GitHub Releases（自动读取 Git 凭据管理器，或通过 $env:GH_TOKEN 指定）
pwsh -NoProfile -File packaging/Publish-GitHubRelease.ps1 -Tag v0.3.1
```
