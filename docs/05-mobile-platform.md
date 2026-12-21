# Android 与 macOS 平台状态

## 当前可交付范围

Flutter 工程已经生成 Android 和 macOS runner，移动端界面使用窄屏导航、底部导航栏、安全区和侧滑节点抽屉。Android Studio 位于 `C:\Program Files\Android\Android Studio`，SDK、NDK、JDK 和 command-line tools 已配置完成。Android 原生层已经包含 `VpnService`、VPN 权限请求、前台服务声明和 Dart 状态桥接。

Android CLI 核心和 `libbox` 运行时分开处理。CLI 二进制只用于离线核心检查，Android TUN 不能把 `VpnService` 的文件描述符安全地传给 CLI。真正的 TUN 服务使用官方 `experimental/libbox` 生成的 AAR，由 Kotlin `VpnService.Builder` 创建 TUN，再通过 `PlatformInterface.openTun()` 将文件描述符交给 Go 运行时。

先生成并合并四个 ABI 的 `libbox.aar`。生成过程需要 Go、JDK 17 和 Android NDK，JDK 21 只用于 Flutter/Gradle 构建。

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

Android 端现在使用同一套 Flutter UI 加上本地移动端后端。配置文件和偏好会保存在应用沙盒，支持导入本地 sing-box JSON、导入 HTTPS/经确认的 HTTP 订阅、预览、保存、切换、删除和 TUN 连接。远程导入会逐跳校验协议、用户信息、域名解析结果和重定向，拒绝本机、内网、链路本地、元数据及保留地址，并固定连接到已校验的 IP。导入配置没有 tun 入站时，应用会补充 `chengliu-tun`、自动路由和严格路由默认值，启动时仍由 `Libbox.checkConfig()` 做最终校验。

如果只需要检查界面和安装流程，可以跳过两个核心脚本。需要验证真实 Android VPN 生命周期时，必须生成 `libbox.aar` 并安装包含它的 APK。

### Android 发布签名

Android Gradle 会读取 `apps/client/android/key.properties`。该文件可以指向 `apps/client/android/app/release.keystore`，格式参考 `apps/client/android/key.properties.example`。文件和 keystore 已加入 Git 忽略规则，不应提交私钥。没有签名文件时，本地 release 构建仍会回退到 debug keystore，便于验证界面和运行时。

GitHub Android 工作流使用以下 Secrets 注入同一份签名：`ANDROID_KEYSTORE_BASE64`、`ANDROID_KEYSTORE_PASSWORD`、`ANDROID_KEY_ALIAS` 和 `ANDROID_KEY_PASSWORD`。tag 构建会要求这些 Secrets，手动运行工作流可以在没有 Secrets 时继续生成测试包。

macOS runner 已生成，但 Flutter 只会在 macOS 主机上提供 macOS 构建命令。需要在 macOS 上安装 Xcode、CocoaPods 和 Rust 工具链后执行：

```bash
cd apps/client
flutter pub get
flutter build macos --release
```

## 运行能力边界

当前 Rust bridge 仍依赖 Windows helper、Wintun、Windows 服务和 DPAPI。Android 使用 `MobileClientBackend` 作为本地配置仓库，Android 原生服务负责真实的 libbox 生命周期。启动顺序是检查 AAR、检查 VPN 权限、解析配置、确认存在 tun 入站、建立前台服务、启动命令服务、建立 TUN，任一步失败都会关闭命令服务和 `ParcelFileDescriptor`。

仍有平台差异的功能边界：

- Android 账号登录、账号管理和服务器侧门户 API 仍由 Windows Rust bridge 提供，移动端请导入门户生成的 sing-box JSON
- Android 暂不提供 Windows 的本地代理监听、系统代理修改、流量统计和实时节点测速，节点选择会保存到配置并在下次连接生效
- macOS Network Extension 与签名 entitlement
- 非 Windows 平台的 Rust storage、进程生命周期和网络恢复实现

当前 Android APK 可以验证界面、本地配置导入、首屏运行时卡片、权限弹窗、前台服务、libbox 版本探测、TUN FD 生命周期和真实连接状态回传。连接前会拒绝缺失配置或缺失运行时，连接失败时会关闭所有已创建的 TUN 资源，避免产生系统网络黑洞。
