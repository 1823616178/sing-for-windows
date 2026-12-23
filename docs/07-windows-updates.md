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

### 用 GitHub Actions 发布

在干净工作区双击 [build.cmd](../build.cmd) 递增修订号，或选用下列命令。发起发布只需要 Git、PowerShell 7 和已缓存工作区依赖索引的 Cargo。默认远端为 `github`，使用同仓库的 `origin` 时加 `-Remote origin`。

```powershell
# 只预览版本和推送目标
pwsh -NoProfile -File packaging/Release-Version.ps1 -DryRun
# 递增修订号并发布
pwsh -NoProfile -File packaging/Release-Version.ps1 -Bump patch -Notes "本次更新说明"
```

1. 本机同步 Cargo.toml、Cargo.lock 和 Flutter 版本及构建号，提交后将分支和带说明的版本标签一次推送。可选的 pre-push 钩子只核对标签与工作区版本。脚本退出成功表示推送成功，最终结果看 [Chengliu release](https://github.com/1823616178/sing-for-windows/actions/workflows/release.yml)。
2. [标签工作流](../.github/workflows/release.yml) 并行运行 Windows、Linux 和 Android 构建。Windows runner 执行 Rust、Flutter 测试及安装验证。Android 需要仓库的四个签名 Secrets。手动运行工作流仅生成 Actions 工件。
3. 三个平台全部成功后，发布任务下载同一次运行的工件，按平台检查文件名和摘要，上传至同一个 GitHub Release 草稿。全部附件匹配后公开，随后从匿名 latest 接口核验版本、大小与 SHA-256。
4. 遇到临时网络错误，在原工作流中重跑失败任务，避免重建已上传文件。草稿同名文件若摘要不同会中止发布。代码变更另发新版本，不移动已有标签。

当前 Windows 三种格式均面向 x86-64。32 位 Windows 的依赖和验证步骤见 [x86 移植评估](09-windows-x86.md)。
