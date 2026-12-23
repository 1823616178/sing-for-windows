# 09　32 位 Windows 移植评估

## 结论

本次的 Setup、Portable 和 MSI 都是 x86-64（x64）。32 位 Windows 需要独立的 x86 客户端。建议先验证 **Rust 后端 + Win32 托盘小程序 + 386 内核**，第一阶段只做系统代理，随后独立验证 TUN。若必须完全保留现有 Flutter 界面，暂缓 32 位发行，继续维护 x64 版。

## 哪些部分可以复用

| 层 | 已核对的约束 | 需要验证或改造的内容 |
| --- | --- | --- |
| 桌面界面 | [Flutter 支持平台](https://docs.flutter.dev/reference/supported-platforms)列出的 Windows 目标为 x64、Arm64。当前 Flutter 工具没有 Win32 x86 目标。 | 新增原生 Win32 入口和托盘菜单，直接调用 Rust 应用服务，先覆盖导入、选节点、模式、连接和退出。自维护 32 位 Flutter 引擎还涉及 Dart 运行时、插件和持续升级，成本最高。 |
| 后端与助手 | 现有 Rust 服务、配置生成和恢复逻辑有复用价值。尚未验证完整依赖树能否编译为 32 位。 | 在单独的 GitHub Actions 验证任务中面向 `i686-pc-windows-msvc` 检查依赖和助手。检查句柄、指针宽度、IPC、DLL、注册表视图和 VC 运行库。若保留动态桥接，调用双方位数必须一致。 |
| 代理内核 | [sing-box v1.14.11](https://github.com/SagerNet/sing-box/releases/tag/v1.14.11) 提供 `sing-box-1.14.11-windows-386.zip`。当前 [core_dist](../crates/core_dist/src/lib.rs) 将非 ARM64 Windows 默认映射为 amd64。 | 在清单、生成器和选择逻辑显式支持 386，固定上游摘要，识别错误位数并拒绝运行。实测版本、配置校验、启动和流量。单有 386 压缩包不能证明驱动可用。 |
| 分发和更新 | [打包脚本](../packaging/Build-MsiInstaller.ps1) 使用 x64 输出和 WiX x64。[更新逻辑](../crates/app/src/service/update.rs) 匹配 x64 文件。 | 新增独立 x86 文件名、安装目录、MSI 升级标识和更新过滤。分架构检查运行库、助手摘要、升级、回滚及卸载清理。沿用 Windows 未签名发行规则。 |

## 决策步骤

1. **可运行性**。在 GitHub 托管 Windows runner 上交叉检查 i686 后端及助手，使用 WoW64 冒烟测试。阻塞项按依赖列出。先验证系统代理启停、三种路由模式、退出与崩溃后还原。
2. **真实系统**。用隔离的 Windows 10 32 位虚拟机验证同一套功能和低内存条件。单独核对 TUN 驱动、权限及 DNS 恢复。WoW64 测试不能替代这一步。若 TUN 不通过，应在 x86 端禁用并明确标识。
3. **投入决策**。系统代理通过且接受精简界面后，再投入托盘设置、更新与三种发行格式。若底层依赖无法支持，先评估替换依赖的成本。未验证前不在正式发布中生成 x86 资产，也不让实验任务影响 x64 发版。
