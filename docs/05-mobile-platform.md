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

如果只需要检查界面和安装流程，可以跳过两个核心脚本，改用移动端预览后端。需要验证真实 Android VPN 生命周期时，必须生成 `libbox.aar` 并安装包含它的 APK。

macOS runner 已生成，但 Flutter 只会在 macOS 主机上提供 macOS 构建命令。需要在 macOS 上安装 Xcode、CocoaPods 和 Rust 工具链后执行：

```bash
cd apps/client
flutter pub get
flutter build macos --release
```

## 运行能力边界

当前 Rust bridge 仍依赖 Windows helper、Wintun、Windows 服务和 DPAPI。Android/macOS 使用 `MobileClientBackend` 作为安全预览后端，能启动 UI、保存界面偏好并显示移动端能力提示。Android 原生服务已经具备真实的 libbox 生命周期，启动顺序是检查 AAR、检查 VPN 权限、解析配置、确认存在 tun 入站、建立前台服务、启动命令服务、建立 TUN，任一步失败都会关闭命令服务和 `ParcelFileDescriptor`。

要完成 Android 真正代理还需要继续接入以下组件：

- Android Rust 配置存储、配置导入和 `MobileClientBackend` 到 `start(configPath)` 的接线
- macOS Network Extension 与签名 entitlement
- 非 Windows 平台的 Rust storage、进程生命周期和网络恢复实现

当前 Android APK 可以验证界面、首屏运行时卡片、权限弹窗、前台服务、libbox 版本探测和 TUN FD 生命周期。由于移动端 Rust profile/storage 尚未完成，Flutter 的连接按钮仍保持安全拒绝策略，不能宣称已经提供完整 VPN 代理能力。
