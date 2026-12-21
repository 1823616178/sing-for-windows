# Android 与 macOS 平台状态

## 当前可交付范围

Flutter 工程已经生成 Android 和 macOS runner，移动端界面使用窄屏导航、底部导航栏、安全区、侧滑节点抽屉、系统返回键分层收起和暗色黑曜金启动页。Android Studio 位于 `C:\Program Files\Android\Android Studio`，SDK、NDK、JDK 和 command-line tools 已配置完成。Android 原生层已经包含 `VpnService`、VPN 与通知权限请求、后台线程隔离的 `libbox` 生命周期、带实时速率与断开按钮的前台通知、`EventChannel` 实时遥测桥接、SAF 日志导出和 `FileProvider` APK 更新安装器。

Android CLI 核心和 `libbox` 运行时分开处理。CLI 二进制只用于离线核心检查，Android TUN 不能把 `VpnService` 的文件描述符安全地传给 CLI。真正的 TUN 服务使用官方 `experimental/libbox` 生成的 AAR，由 Kotlin `VpnService.Builder` 创建 TUN，再通过 `PlatformInterface.openTun()` 将文件描述符交给 Go 运行时。

先生成并合并四个 ABI 的 `libbox.aar`。生成过程需要 Go、JDK 17 和 Android NDK，JDK 21+ 只用于 Flutter/Gradle 构建。

```powershell
pwsh -NoProfile -File packaging/Build-AndroidLibbox.ps1
```

脚本会把 AAR 放到 `apps/client/android/app/libs/`，同时写入 `libbox-manifest.json`。该目录属于生成物，不提交到 Git。没有 AAR 时 Android 原生服务不会编译，避免把没有真实 TUN 后端的 APK 当成完整客户端。

CLI 核心仍然可以按需同步，用于诊断和离线检查。打包前使用脚本从 SagerNet 官方 release 下载 arm64-v8a、x86_64、armeabi-v7a 和 x86 核心，校验 GitHub SHA-256 后放入 `jniLibs`。

```powershell
pwsh -NoProfile -File packaging/Sync-AndroidSingBoxCore.ps1
pwsh -NoProfile -File packaging/Build-AndroidLibbox.ps1
cd apps/client
flutter pub get
flutter build apk --release --split-per-abi --no-pub
```

## Android 已接入完整能力

Android 端使用同一套 Flutter UI 加上完整的本地移动端后端（`MobileClientBackend` + `MobilePortalClient` + `MobileConfigMaterializer` + `MobileUpdater`）与原生 `ChengliuVpnService`：

- **SBM 账号门户完整接入**：支持服务器健康检查、公开公告、邀请码领取与账号注册、账号登录与节点下发等待/恢复、Token 自动续期、账号概览与额度/到期自动断开、节点备注与入站标识映射、分流模式/单地区切换、个人直连白名单、公告中心与已读回执、流量历史与统计、设备管理与下线、密钥重置、订阅链接管理、修改昵称/密码及退出登录。
- **配置管理与多版本回滚**：支持账号订阅、本地 sing-box JSON 导入和 HTTPS/经确认的 HTTP 订阅导入（含逐跳 SSRF 与 IP 固定校验）、远程分流规则（`.srs`/`.json`）本地缓存、`Libbox.checkConfig()` 保存前校验、远程订阅与账号配置一键刷新，以及历史版本真实回滚。
- **实时隧道控制与遥测**：启动时动态生成隔离的 Android 运行副本（自动剥离桌面/Linux 专用 TUN 字段、补齐 IPv6 与排除路由、DNS 劫持、自定义 IP 分流规则、沙盒 `cache.db` 与带随机 Bearer 密钥的回环 Clash API）；通过 `libbox` `CommandClient` 实时推送每秒上下行流量曲线、内核运行日志和节点选中状态，支持连接中**实时切换节点**和**节点延迟测速 / 一键优选**。
- **前台通知与异常回收**：所有 `libbox` 启停操作均在独立后台线程执行，避免主线程 ANR；重写 `onRevoke()` 及时清理资源并同步界面状态；前台通知展示当前节点与实时速率，并提供快捷「断开连接」操作；配置变更与启动故障记录支持通过 Android SAF 另存为 TXT。
- **应用内更新**：通过 GitHub Releases 检查新版本，自动匹配设备 ABI 对应的 Android APK，验证 `SHA256SUMS` 与 ZIP 文件头后通过 `FileProvider` 拉起系统安装器。

### Android 发布签名

Android Gradle 会读取 `apps/client/android/key.properties`。该文件可以指向 `apps/client/android/app/release.keystore`，格式参考 `apps/client/android/key.properties.example`。文件和 keystore 已加入 Git 忽略规则，不应提交私钥。没有签名文件时，本地 release 构建仍会回退到 debug keystore，便于验证界面和运行时。

GitHub Android 工作流使用以下 Secrets 注入同一份签名：`ANDROID_KEYSTORE_BASE64`、`ANDROID_KEYSTORE_PASSWORD`、`ANDROID_KEY_ALIAS` 和 `ANDROID_KEY_PASSWORD`。tag 构建会要求这些 Secrets，手动运行工作流可以在没有 Secrets 时继续生成测试包。

macOS runner 已生成，但 Flutter 只会在 macOS 主机上提供 macOS 构建命令。需要在 macOS 上安装 Xcode、CocoaPods 和 Rust 工具链后执行：

```bash
cd apps/client
flutter pub get
flutter build macos --release
```

## 剩余平台边界

- Android 仅使用系统 `VpnService` 全局网卡（TUN）模式，不提供 Windows 桌面端的本地代理端口监听、Windows 系统代理修改和系统托盘
- macOS Network Extension 与签名 entitlement
- 非 Windows 平台的 Rust storage、进程生命周期和网络恢复实现
