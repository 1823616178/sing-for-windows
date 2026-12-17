# 07　Windows 三种发行格式与应用更新

[返回索引](./README.md)　·　[产品范围](./01-product.md)　·　[实施顺序](./05-delivery.md)

## 应用内更新检测

澄流 Windows 客户端内置基于 **GitHub Releases**（`https://github.com/1823616178/sing-for-windows/releases`）的版本检测与 MSI 升级能力：

1. **查询方式**：通过 HTTPS 请求 `https://api.github.com/repos/1823616178/sing-for-windows/releases/latest`（仓库暂无发布时自动回退至 `/releases` 判定为已是最新），跳过草稿与预发布版本，按语义化版本号与当前客户端版本比对。
2. **隐私边界**：在「设置 → 应用更新」提供**启动时自动检查更新**开关；仅请求公开发布元数据，不上传配置、节点、日志或设备标识；离线时静默跳过。
3. **完整性校验**：下载 MSI 时限制最大体积（256 MiB）、校验 Windows MSI OLE 文件头（`D0 CF 11 E0 A1 B1 1A E1`），并强制核对 GitHub 附件自带的 SHA-256 摘要（或同版本 `SHA256SUMS.txt`）。发布元数据缺少有效摘要时，缓存、下载和安装均拒绝标记为已校验；下载摘要不一致时自动删除临时文件。
4. **安全升级交接**：点击「立即安装更新」时，如当前隧道正在连接，客户端先安全断开并恢复 Windows 系统代理，随后重新复核缓存目录内 MSI 文件与摘要，最后启动系统 `msiexec.exe /i` 向导并退出当前进程，避免文件占用冲突。

## Windows 安装包与 GitHub 发布

每个版本发布以下三个 Windows x64 文件和一份 `SHA256SUMS.txt`。一台电脑选择一种格式即可。各版本均通过 GitHub Releases 查询更新。

| 格式 | dist 中的文件 | 安装与升级 |
| --- | --- | --- |
| 独立安装版 | `Chengliu-<version>-x64-Setup.exe` | Inno Setup 直接安装程序文件，提供快捷方式和卸载入口。退出后运行新版 Setup 升级 |
| ZIP 绿色版 | `Chengliu-<version>-x64-Portable.zip` | 完整解压到当前用户可写的目录，双击 `Chengliu\chengliu.exe`。升级时退出程序，解压新版并保留原有 `ChengliuData` |
| MSI 安装版 | `Chengliu-<version>-x64.msi` | 直接安装、系统部署、按需 TUN 服务和应用内 MSI 升级 |

绿色版以程序旁的 `chengliu.portable` 文件为标记，配置和内核存放在同级的 `ChengliuData`。不要将该目录打包分享。敏感数据由 Windows DPAPI 保护，换账号或电脑时通常需要重新导入配置。绿色版免安装，使用 TUN 仍可能请求管理员权限。

Setup 使用单独的程序目录和 `chengliu.setup` 标记。Setup 和 MSI 沿用当前用户的配置目录。Setup 与绿色版使用「手动更新」下载相同格式的文件，均不注册系统服务。v0.3.1 的三个 EXE 均通过 MSI 安装，已有用户可继续使用 MSI 更新。

本项目不再使用代码签名证书或读取本机签名配置。Windows 可能提示未知发布者。发布前校验主程序内嵌的助手 SHA-256、微软 VC++ 运行库来源、MSI 内容和 ZIP 中每个文件的摘要。ZIP 与独立 Setup 共用已校验的应用目录，均不包含 MSI。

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

脚本会同步更新 `Cargo.toml`、`Cargo.lock` 与 `apps/client/pubspec.yaml`，运行 Rust 和 Flutter 检查，生成三个发行文件与 `dist/SHA256SUMS.txt`。提交版本号前，脚本会从 MSI 解包核对主程序、助手和桥接库，并检查主程序内置的助手 SHA-256。通过后推送分支与标签，复用 Windows Git 凭据管理器中已保存的 GitHub 令牌，先创建草稿并上传文件，确认各附件摘要一致后公开发布。

上传后脚本会通过客户端使用的 `latest` 接口检查标签、全部安装文件和校验清单的 SHA-256。如果只有最后的核验失败，请保留本地 `dist`，用实际发布的标签单独重试核验，避免再次升版。

```powershell
pwsh -NoProfile -File packaging/Publish-GitHubRelease.ps1 -Tag vX.Y.Z -VerifyOnly
```

### 方式二：推版本标签时由 Git `pre-push` Hook 自动打包并上传

首次克隆仓库后执行一次开启 Hook（本工作区已启用）：

```powershell
pwsh -NoProfile -File packaging/Install-GitHooks.ps1
```

开启后：
- 日常 `git push github main`：**直接秒推，零额外耗时**。
- 推送版本标签时，`.githooks/pre-push` 先在本地构建并校验三种桌面发行文件，失败时阻止推送。通过后推送标签，上传清单中列出的全部安装文件和清单，并核对正式版的 `latest`。
- 如需临时跳过自动打包，使用 `git push --no-verify` 或设置 `SKIP_AUTO_MSI=1`。

## GitHub Actions 验证

推送代码、提交 PR 或手动运行 [Windows checks](../.github/workflows/windows.yml) 时，Windows Runner 会核对 Rust 和 Flutter 版本，运行静态检查、单元测试、真实内核的无 TUN 集成测试，并验证客户端内嵌的助手 SHA-256。

推送 `vX.Y.Z` 标签时，标签必须与项目版本一致。版本标签和手动运行会构建未签名的 Setup、Portable ZIP 和 MSI，核对校验清单后上传到该次工作流的 Artifacts。客户端更新以 GitHub Releases 为准。

## 单独手动打包 / 发布命令

```powershell
# 手动同步版本后，在本地构建三种桌面发行文件和校验清单
pwsh -NoProfile -File packaging/Build-MsiInstaller.ps1 -InstallWix -InstallTools

# 仅发布已打包产物到 GitHub Releases（自动读取 Git 凭据管理器，或通过 $env:GH_TOKEN 指定）
pwsh -NoProfile -File packaging/Publish-GitHubRelease.ps1 -Tag vX.Y.Z
```
