# Android 与 macOS 平台状态

## 当前可交付范围

Flutter 工程已经生成 Android 和 macOS runner，移动端界面使用窄屏导航、底部导航栏、安全区和侧滑节点抽屉。Android Studio 位于 `C:\Program Files\Android\Android Studio`，SDK、NDK、JDK 和 command-line tools 已配置完成。Android 原生层已经包含 `VpnService`、VPN 权限请求、前台服务声明和 Dart 状态桥接。

Android sing-box 核心不直接从未校验的网络地址加载。打包前使用脚本从 SagerNet 官方 release 下载 arm64-v8a、x86_64、armeabi-v7a 和 x86 核心，校验 GitHub SHA-256 后放入 `jniLibs`。

```powershell
pwsh -NoProfile -File packaging/Sync-AndroidSingBoxCore.ps1
cd apps/client
flutter pub get
flutter build apk --release --split-per-abi --no-pub
```

如果只需要检查界面和安装流程，可以跳过核心同步脚本，生成的 APK 会保持移动端预览能力，不会启动代理服务。

macOS runner 已生成，但 Flutter 只会在 macOS 主机上提供 macOS 构建命令。需要在 macOS 上安装 Xcode、CocoaPods 和 Rust 工具链后执行：

```bash
cd apps/client
flutter pub get
flutter build macos --release
```

## 运行能力边界

当前 Rust bridge 依赖 Windows helper、Wintun、Windows 服务和 DPAPI。Android/macOS 使用 `MobileClientBackend` 作为安全预览后端，能启动 UI、保存界面偏好并显示移动端能力提示。Android 原生服务会先检查 VPN 权限、配置文件和核心文件，缺少 sing-box 原生 FD 桥接时会拒绝启动，避免建立黑洞隧道。

要完成 Android 真正代理还需要继续接入以下组件：

- Android `VpnService` 与 sing-box 原生 FD 桥接
- macOS Network Extension 与签名 entitlement
- 非 Windows 平台的 Rust storage、进程生命周期和网络恢复实现

当前 Android APK 可以验证界面、权限弹窗、服务生命周期和核心文件装载路径，但在 FD 桥接完成前应标注为预览版本，不能宣称已经提供完整 VPN 代理能力。
