---
description: 澄流每次打包前先更新版本号，随后生成未签名的独立 Setup.exe、Portable.zip 和 MSI，并上传至 GitHub Releases。
---

# 项目打包与发版规则（强制遵守）

每当用户要求对本项目（澄流 `singbox-for-windows`）进行**打包、构建安装包或发布新版本**时，必须按以下顺序执行：

## 1. 必须先更新版本号
- 同步更新以下文件并保持版本号一致（不得复用已发布版本号）：
  - `Cargo.toml`：`[workspace.package] version = "X.Y.Z"`
  - `Cargo.lock`：执行 `cargo update --workspace --offline` 同步工作区版本号（保证 `--locked` 检查通过）
  - `apps/client/pubspec.yaml`：`version: X.Y.Z+N`（`N` 同步递增）
- 对应的 Git Tag 格式必须为 `vX.Y.Z`。

## 2. 由 GitHub Actions 打包并发布

提交业务改动，确认工作区干净，再运行以下任一命令。脚本完成升版、离线同步锁文件、版本提交和带说明的标签，并原子推送到 `github`。本机和 pre-push 钩子均不执行打包或上传。

```powershell
pwsh -NoProfile -File packaging/Release-Version.ps1 -Bump patch
pwsh -NoProfile -File packaging/Release-Version.ps1 -Version X.Y.Z -Notes "本版更新内容"
```

跟踪 [Chengliu release](https://github.com/1823616178/sing-for-windows/actions/workflows/release.yml) 至完成。只在 GitHub Actions 构建并校验以下文件。

- Windows x64 交付 `dist/Chengliu-X.Y.Z-x64-Setup.exe`、`dist/Chengliu-X.Y.Z-x64-Portable.zip`、`dist/Chengliu-X.Y.Z-x64.msi` 和 `dist/SHA256SUMS.txt`。独立 Setup 和绿色 ZIP 均直接使用应用文件。禁止使用证书对澄流 Windows 程序或安装包签名。保留助手摘要、运行库来源及所有发布文件的 SHA-256 校验。
- Linux x86-64 交付静态 TUI 压缩包及 `SHA256SUMS-linux.txt`。Android 交付四个签名 APK、AAB 及独立校验清单。

全部通过后由标签工作流统一上传到 [GitHub Releases](https://github.com/1823616178/sing-for-windows/releases)。发布后核验 `https://api.github.com/repos/1823616178/sing-for-windows/releases/latest`（`Accept: application/json`）已包含新版 `tag_name`、全部安装包与校验清单及各自的 SHA-256，确保客户端内置更新检测正常工作。
