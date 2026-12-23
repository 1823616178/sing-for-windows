# sing-box Windows 客户端设计

**设计基线 · 2026-12-14 · Windows 10/11 x64，Android / iOS 预留**

先把一份完整的 sing-box JSON 安全地变成一个可启动、能换节点、出错可恢复的桌面连接。Flutter 负责交互，Rust 负责配置和进程管理，网络协议由 SagerNet 官方内核处理。应用暂用名 **澄流**，仅用于原型识别。

**[打开交互原型](./prototype.html)**　沿用《剑来》（Graphite Orbit）的黑曜金工作台。可在左侧搜索节点、拖动侧栏边缘调宽，在设置页切换高对比度，或在右上角切到手机视图。用浏览器直接打开本地 HTML 即可，全部为离线演示。

| 想了解 | 阅读 |
| --- | --- |
| 节点延迟、优选与意外退出重连 | [06 · 节点操作](./06-sbm-portal.md#节点测速优选与重连) |
| 构建可自动更新的 Windows 安装包 | [07 · 打包与更新](./07-windows-updates.md) |
| Linux 无头与 WSL2 终端版（TUI）设计与任务规划 | [08 · Linux TUI 设计](./08-linux-tui.md) · [实施计划](./superpowers/plans/2026-12-23-linux-tui.md) |
| 注册和登录 SBM、查看公告与流量、管理设备、同步节点 | [06 · 用户门户接入](./06-sbm-portal.md) |
| 用户能做什么、首版做到哪里 | [01 · 产品和功能](./01-product.md) |
| Flutter、Rust、Windows 提权进程如何配合，手机怎么接 | [02 · 架构与技术选型](./02-architecture.md) |
| 参考 JSON、官方内核地址、规则集和更新处理 | [03 · 内核与配置](./03-core-config.md) |
| 桌面、托盘、手机、空状态和错误交互 | [04 · 界面规范](./04-ui.md) |
| Android 构建、VPN Service 和 macOS runner 状态 | [05 · 移动端平台](./05-mobile-platform.md) |
| 开发顺序、验证方法与发布条件 | [05 · 实施与验收](./05-delivery.md) |
| 复现字段结构、做兼容性测试 | [合成 JSON 样例](./examples/structure-only.json)（只供 check，不可用于连接） |

## 原型预览

| Windows 概览 | 手机概览 |
| --- | --- |
| [![Windows 原型](./assets/overview-windows.png)](./assets/overview-windows.png) | [![手机原型](./assets/overview-mobile.png)](./assets/overview-mobile.png) |

更多界面可查看[节点选择](./assets/nodes-windows.png)、[手机节点抽屉](./assets/nodes-mobile.png)和[切换确认](./assets/switch-mobile.png)。

## 三个影响首版的决定

1. **以完整配置为单位。** 实测参考文件含 1 个 TUN、1 个选择组、4 个代理节点和 1 个直连出口。按组列出节点，保留 DNS 与路由顺序。文件路径里的 hysteria 不能作为协议判断依据。
2. **先解决 Windows TUN。** 参考文件没有 mixed 入站，不提供虚假的系统代理或全局模式开关。普通权限 GUI 配合按需提权的短生命周期助手。正式支持系统代理前必须单独验证代理设置恢复。
3. **固定可验证的内核和配置版本。** 首个测试基线取 [官方 v1.14.9](https://github.com/SagerNet/sing-box/releases/tag/v1.14.9)。参考源及其 12 条规则集地址均为 HTTP，导入时明确提示并冻结快照，变更后重新确认。参考源不内置到应用。

## 当前验证范围

Windows x64 客户端已实现 Flutter 桌面界面、Rust 配置管理和按需启动的 Windows 助手。[Windows 检查流程](../.github/workflows/windows.yml)包含 Clippy、Rust 与 Flutter 测试、Debug 构建和原生文件摘要比对。上面的 HTML 和图片仍为设计原型。

本地已用合成配置和官方 sing-box v1.14.9 验证命名管道通信、节点切换、连接中重新核查、正常断开与客户端异常退出。提权回归使用独立临时目录和真实 Wintun，覆盖 IPv4/IPv6 网卡、路由、DNS、测速请求、正常拆除和控制管道崩溃回收。真实节点和其他 Windows 10 版本仍需按[验收矩阵](./05-delivery.md)在隔离环境中测试。

## 复现检查

在 Windows x64 的项目根目录执行以下 PowerShell 命令。真实内核测试首次运行会下载并核验指定版本的官方 ZIP，后续复用本地缓存。第二项真实内核测试依赖第一项准备的 ZIP。

```powershell
cargo clippy --workspace --locked --all-targets -- -D warnings
cargo test --workspace --lib --locked
cargo test --locked --test m1_acceptance --test session_regression
cargo build --locked -p chengliu-windows-helper -p chengliu-bridge
cargo test --locked --test m0_real_singbox
cargo test --locked --test real_recovery live_recheck_keeps_real_kernel_controllable -- --ignored --exact
Set-Location apps/client
flutter pub get --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
flutter build windows --debug --no-pub
```

以下真实 Wintun 测试需在管理员终端显式执行，会使用临时网卡、双栈路由和 DNS，结束后自动核查清理：

```powershell
cargo test --locked --test real_recovery real_tun_start_probe_and_cleanup -- --ignored --exact --nocapture
cargo test --locked --test m0_real_singbox real_wintun_crash_cleans_adapter_routes_dns_and_process -- --ignored --exact --nocapture
```

## 会话与配置

- 启动、断开和恢复检查串行执行。取消期间若助手已开始启动，下一次连接会等待旧会话停止并核查清理结果。
- 更新配置时，运行中的会话继续使用原修订和原节点列表。配置页显示已保存的版本，断开后下次连接使用新版本。回退后再次更新会分配新的修订号。
- 快照复用内存中的摘要。启动时仍从加密文件读取原文，由助手复核摘要并独立检查。日志记录固定消息、计数、修订号、错误类型及经脱敏的内核输出；URL、凭据、地址和节点标签不会以原文进入导出摘要。
