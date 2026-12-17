---
description: 澄流项目打包与发版规则：每次打包前先更新版本号，随后打包为 Windows MSI 和三种 EXE 并上传至 GitHub Releases。
---

# 项目打包与发版规则（强制遵守）

每当用户要求对本项目（澄流 `singbox-for-windows`）进行**打包、构建安装包或发布新版本**时，必须按以下顺序执行：

## 1. 必须先更新版本号
- 同步更新以下文件并保持版本号一致（不得复用已发布版本号）：
  - `Cargo.toml`：`[workspace.package] version = "X.Y.Z"`
  - `Cargo.lock`：执行 `cargo update --workspace --offline` 同步工作区版本号（保证 `--locked` 检查通过）
  - `apps/client/pubspec.yaml`：`version: X.Y.Z+N`（`N` 同步递增）
- 对应的 Git Tag 格式必须为 `vX.Y.Z`。

## 2. 必须打包为 Windows MSI 和三种 EXE 并上传至 GitHub Releases
- 交付产物为 Windows x64 MSI 安装包（`dist/Chengliu-X.Y.Z-x64.msi`）、WiX Burn、Inno Setup 和 NSIS 三个 EXE 及校验清单（`dist/SHA256SUMS.txt`）。
- 打包完成后必须上传发布到 GitHub Releases：`https://github.com/1823616178/sing-for-windows/releases`。
- **优先使用内置一键发版脚本**（自动完成版本递增、Rust/Flutter 测试、多格式构建与头/摘要校验、提交与打 Tag、推送及自动复用 Git 凭据上传 GitHub Releases）：
  ```powershell
  pwsh -NoProfile -File packaging/Release-Version.ps1 -Bump patch
  # 或指定版本号与更新说明：
  pwsh -NoProfile -File packaging/Release-Version.ps1 -Version X.Y.Z -Notes "本版更新内容"
  ```
- 如需分步执行：
  1. `pwsh -NoProfile -File packaging/Build-MsiInstaller.ps1 -Version X.Y.Z -InstallWix -InstallTools`
  2. 提交版本变更并向 GitHub 远端（本机名为 `github`）推送分支与 `vX.Y.Z` 标签（已启用 `.githooks/pre-push` 时推送 `v*` 标签也会自动打包并上传）
  3. `pwsh -NoProfile -File packaging/Publish-GitHubRelease.ps1 -Tag vX.Y.Z`
- 发布后核验 `https://api.github.com/repos/1823616178/sing-for-windows/releases/latest`（`Accept: application/json`）已包含新版 `tag_name`、全部安装包与校验清单及各自的 SHA-256，确保客户端内置更新检测正常工作。
