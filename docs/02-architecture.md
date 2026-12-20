# 02　架构与技术选型

[返回索引](./README.md)　·　[配置处理](./03-core-config.md)　·　[验证计划](./05-delivery.md)

## 组件边界

```mermaid
flowchart TB
  UI["Flutter / Dart · 页面、托盘、系统事件"] <-->|"flutter_rust_bridge v2"| R["Rust 应用层 · 命令、状态、脱敏事件"]
  R --> D["领域层 · 配置分析、版本决策、运行计划"]
  R --> S["用户存储 · DPAPI、版本和规则"]
  R --> W["WindowsRuntime · 普通用户"]
  W <-->|"受限命名管道"| H["按需提权的 Rust 助手"]
  H -->|"Job Object / 子进程"| B["固定版本 sing-box.exe"]
  H <-->|"仅回环、随机密钥"| C["内核 Clash API"]
  B --- C
  UI -.->|"未来 · 平台通道"| M["Android VPN 服务 / iOS 隧道扩展"]
```

桌面基线为 Windows 10/11 x64，应用入口读取真实系统版本，MSI 通过 64 位注册表查询 CurrentBuildNumber，首次安装要求构建号至少为 10240，维护和卸载不受此条件影响，Windows 8/7/XP 拒绝启动或安装。Flutter 窗口保持普通权限。Flutter 和 Rust 动态库同进程，不把 FFI 当作权限边界。提权助手是另一可执行文件，负责重新验证输入、运行官方内核、停止和清理。每机 MSI 安装包会注册按需启动、空闲 45 秒自动退出的受限 Windows 服务 `ChengliuTunService`（仅限 TUN 模式，服务 DACL 仅授予交互用户查询与启动权限，禁止停止或篡改配置），用于避免每次连接 TUN 重复弹出 UAC；开发态、便携运行或服务未安装/摘要不匹配时自动回退至按需 UAC 提权。本地代理模式始终在当前用户下无特权运行。

| 责任 | 建议选型 | 理由和约束 |
| --- | --- | --- |
| 界面 | Flutter stable、Dart、Material 3、Riverpod | 参考《剑来》用 ThemeExtension 管理黑曜金与高对比度。LayoutBuilder 在 760 处切换图标栏与移动底栏，详见[界面规范](./04-ui.md)。Riverpod 订阅快照，不在 Widget 启动内核 |
| 桌面集成 | tray_manager、window_manager，必要处用 Windows runner | 仅在 Windows 构建引入。先验证托盘重建、DPI、关闭与唤醒 |
| 语言桥 | [flutter_rust_bridge v2](https://cjycode.com/flutter_rust_bridge/) | 异步命令和事件流。锁定生成器、Rust crate 和 Dart 包的兼容版本，生成文件由 CI 检查 |
| 可移植逻辑 | Rust stable、serde_json、thiserror、sha2 | 保存原始字节并用树做投影。强类型只覆盖需要解释的字段，显式检测重复键 |
| I/O | Tokio、reqwest + rustls、zip、tracing | 限流、取消、超时、归档检查，内核日志限长并脱敏 |
| Windows | MSVC 工具链、windows crate | UAC、命名管道、DPAPI、Job Object、网络状态查询集中在平台模块 |
| 持久化 | 版本化目录 + 原子索引，凭据由 DPAPI 当前用户保护 | 首版配置数量少，避免长事务和数据库迁移；规则缓存与配置分离 |
| 数据面 | 官方 Windows ZIP 中的 sing-box.exe 和随包依赖 | 独立升级、崩溃隔离。Rust 无需实现 TUIC、VLESS、TLS 或 TUN 协议 |

本机 Flutter 缓存记录 3.50.1 / Dart 3.14.0，可作为试编译起点。当前终端未找到 cargo，M0 核实 rustup、MSVC、Windows SDK 和 Flutter desktop 诊断。以上为候选依赖，待最小工程编译后提交 pubspec.lock 和 Cargo.lock。

## 建议工程布局

```text
apps/client/                 Flutter 项目，按 overview / nodes / profiles / logs / settings 分区
crates/domain/               纯 Rust 模型、策略、差异摘要、错误码
crates/app/                  用例、会话状态机、单写入队列和存储接口
crates/bridge/               供 Dart 调用的薄接口
crates/core_dist/            版本清单、获取、归档与校验
crates/windows_runtime/      普通权限端、受限 IPC、系统状态快照
crates/windows_helper/       提权进程，独立校验和内核生命周期
crates/contract/             版本化消息，固定枚举和大小上限
tests/fixtures/              人工样例、恶意输入与预期快照
docs/                        设计与演示
```

依赖方向从 UI 到 bridge、app、domain。domain 不引用 Flutter、Win32、磁盘或网络。平台实现由组合入口注入，测试可使用假内核和模拟时钟。

## 命令契约草案

| Dart 调用 | Rust 返回 | 约束 |
| --- | --- | --- |
| inspectCore() / prepareCore(source) | CoreInfo / Progress | source 只能选官方清单或待核验 ZIP |
| previewImport(source) | PreviewId、摘要、风险项 | 文件选择与 URL 输入是短暂参数，前端状态不存原文 |
| stageRules(previewId, consent) | StagedId、变更、检查结果 | 同意绑定来源和摘要，内容再次变化即失效 |
| commit(stagedId, expectedRevision) | ProfileSummary | 修订冲突退回预览。提交只更新存储，客户端按自动重连偏好处理已校验的当前配置 |
| connect(profileId, revision) | OperationId | 只启动已批准版本。调用成功仅表示已受理 |
| select(sessionId, groupId, memberId) | Selection | 只允许组内成员，回读成功再更新界面 |
| disconnect(sessionId) / cancel(operationId) | OperationId | 幂等。旧会话请求不能停止新会话 |
| snapshot() / events(afterSeq) | Snapshot / Stream<Event> | 事件带 seq、sessionId 和观测时间，序号断档重取快照 |

Snapshot 含核心版本、修订号、连接阶段、实际节点、意向节点、控制接口健康度和独立探测结果。速率每秒最多推送一次，日志批量推送并限长，状态变更立即送达。丢弃旧会话迟到结果。错误传 code、stage、fieldPath、retryable 和脱敏提示。内核输出去除 ANSI 转义，对 URL、凭据、地址和标签脱敏后才进入界面，不传递未经处理的原始日志。

## Windows 生命周期和权限

1. **建立边界。** 由安装包把助手和受信清单放在普通用户不可写的位置，并注册按需启动的受限服务 `ChengliuTunService`（`chengliu-helper.exe --service`）。仅 TUN 模式需要系统特权，本地代理助手始终在当前用户下运行且受限服务拒绝处理本地代理请求。按需服务模式下使用单实例受限命名管道，严格校验对端位于非零交互会话、完整性级别达到 Medium 及以上、进程镜像为同目录 `chengliu.exe` 且内嵌 `CHENGLIU_HELPER_SHA256` 与自身摘要一致，客户端亦通过 SCM 验证服务镜像路径与服务端 PID；管道模拟客户端令牌取得用户 SID，首个认证用户绑定服务直至其空闲退出，其他 Windows 用户不能接管同一会话。回退至按需 UAC 模式时仍沿用本机单用户 DACL、PID、同会话与一次性 32 字节随机数握手。拒绝远程连接、未知协议和超长消息，不能仅凭管道名授权。
2. **限制可执行内容。** 助手只接受有限命令和有界数据。禁止任意程序路径、任意参数、脚本、目标路径或通用 HTTP 转发。对来自普通进程的包、配置及规则重新计算摘要，按受信清单和字段白名单独立校验。先复制到受保护目录再复核，防止检查与使用间被替换。路径拒绝重解析点，固定 DLL 搜索范围、环境和工作目录。
3. **准备会话。** 保存网卡、IPv4/IPv6 DNS、默认/拆分路由与现有 NRPT 策略基线并持久化至最小恢复记录，按本次会话生成私有目录、密钥和运行副本。用同一内核对最终副本执行 check。Session 0 服务或隐藏控制台下为子进程建立独立进程组并挂入 [Job Object](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects) 后才恢复执行。
4. **确认就绪。** 两种模式均要求进程存活、已认证 API 响应且组可读。TUN 开启 `auto_route` 时要求目标虚拟网卡启用、检测到真实接管路由（过滤掉系统自动生成的直连网段/主机/组播/广播路由，检查 IPv4/IPv6 默认或成对 `/1` 拆分路由）且隧道接口 DNS 生效。本地代理还需确认 mixed 端口归属并回读分流模式。校验控制端口归属后再发送密钥。默认等待 20 秒，不含用户授权和规则准备时间。若内核仍存活、报告 TUN 接口启用缓慢、本次会话的网卡已启用且仍在等待控制端口，则仅延长一次，累计等待上限为 35 秒。所有就绪检查仍须通过。任何中途失败路径均执行统一回滚（停内核、等待输出管道排空分类错误、轮询网络卸载、删除临时目录与账本）；若任一步骤未干净落盘或网络残留未清，返回真实的 `RecoveryPending` 与具体残留项，不再把“无活动助手”伪报为清理成功。
5. **停止。** 助手请求正常退出（Ctrl+Break），最多等待 5 秒，超时仅终止所属 Job。断开后先清理能证明归属本次会话的路由、DNS、NRPT 与网卡，再以有界轮询（上限 5 秒）核查虚拟网卡、IPv4/IPv6 路由、会话注入 DNS 与 NRPT 策略清理及临时文件移除，全部干净后才删除恢复记录。助手与 UI 管道断开、服务收到 SCM 停止/关机通知或空闲超时时均执行相同清理，助手异常退出由 Job 的关闭策略兜底。托盘隐藏不会断开管道。
6. **恢复。** 在受保护位置保存最小恢复记录与网络基线，按会话跟踪创建的接口、TUN DNS 与变更。启动时先处理未完成记录（已安装受信按需 TUN 服务时可免 UAC 自动核查清理）。不按进程名杀进程，不全量重写路由和 DNS。路由必须匹配启动时记录的接口和路由条目。卸载前核对接口 GUID、网卡名和 PnpInstanceID，再从网络设备的驱动注册表键读取 `NetCfgInstanceId`，反向确认设备节点与接口。通过 SetupAPI 的 `DIF_REMOVE` 请求网络类安装程序移除单个设备，保留驱动包。系统拒绝或要求重启时保留恢复项。DNS 仅处理启动时已观察到的隧道地址，分 IPv4 和 IPv6 恢复自动或静态来源，保留外部新增项。缺少原始网络基线的旧记录只做网络核查。归属不清或修复失败的对象继续保留恢复项，不把用户切网或 DHCP 合法变化误判为残留。

本地代理助手先将系统代理原始设置和预期写入值保存到用户目录的恢复记录，再写入代理地址、例外列表，最后启用并回读。写入失败后尝试回滚。回滚或验证失败时保留记录供重试。旧版缺少接入模式的记录按 TUN 处理。

后台每秒检查进程和收发速率，正常情况下每 3 秒刷新节点，每 5 秒核查本地分流、系统代理及 TUN 网卡/路由/DNS。隧道异常时降级并暂停测速和切换，恢复后自动回到已连接。手动同步与命令失败后的状态查询跳过缓存。

### 存储分区

| 位置（建议） | 数据 | 生命周期 |
| --- | --- | --- |
| %LOCALAPPDATA% 下的应用目录 | 索引、无敏感偏好、[DPAPI 当前用户](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata) 保护的原文、URL、节点偏好 | 当前版与上一成功版，删除时一起清理 |
| 用户私有暂存区 | 已验证下载包、规则快照和候选版本 | 按摘要寻址，禁止直接从此处提权执行 |
| %ProgramData% 下受限目录 | 受保护的版本目录、会话配置、规则、隔离的 cache.db、恢复记录 | 会话明文尽快移除，异常退出下次回收，缓存按配置和修订隔离 |
| 内存环形队列 | 最近 500 条脱敏事件与 60 秒速率 | 退出释放 |
| 本机启动诊断 | 最近 20 次启动失败，写入 %LOCALAPPDATA%\Chengliu\startup-failures.json | 只保留时间、模式、错误枚举、检查阶段、耗时和计数。重启后恢复，清空日志时删除。禁止写入原始内核输出、配置、地址、节点名或凭据 |

连接操作开始后，准备配置或规则失败、助手启动失败和就绪检查失败均写入启动诊断。用户取消授权不计入失败。快照中的 `startup_diagnostics` 独立保留最近 20 次失败，普通事件超过 500 条后仍可查询。清空时先删除本机诊断文件，删除失败则保留两份列表并提示重试。

助手通过 Windows TCP 监听表只读检查端口归属，等待期间不会尝试绑定内核端口。若就绪检查停在 `control_port`，说明助手尚未确认内核监听，未请求控制接口。sing-box 1.14.9 在 [启动流程](https://github.com/SagerNet/sing-box/blob/v1.14.9/box.go#L601-L645) 的最后阶段才[监听控制端口](https://github.com/SagerNet/sing-box/blob/v1.14.9/experimental/clashapi/server.go#L142-L164)，此时 Windows 可能已显示 TUN 网卡。助手从[耗时警告](https://github.com/SagerNet/sing-box/blob/v1.14.9/common/taskmonitor/monitor.go#L21-L25)提取闭集枚举 `slow_task`，并从内核 `ERROR`/`FATAL`/Go panic 输出及进程退出码提取闭集错误分类枚举 `error_kinds`（如权限不足、Wintun 网卡初始化、路由/DNS 配置、端口占用、规则集加载、上游/TLS、缺少依赖 DLL 等），进程退出后限时等待管道读线程排空再汇总。完整内核输出经 ANSI 清理和 URL、凭据、地址、标签脱敏后进入运行日志；启动失败时随本次错误传递，不写入本机启动诊断文件。

DPAPI 当前用户保护叠加应用域分隔 entropy，旧版无 entropy 数据仍可解密。它无法防范已在同一用户上下文运行的恶意进程。交接目录使用唯一文件名和共享读锁，正常结束立即删除，启动时仅清扫已解锁的约定文件，避免第二实例误删活动交接。故障报告不能打包会话配置目录。

## 移动端适配

复用 Flutter 展示、Rust 导入分析和计划模型。定义平台能力 supportsTun、supportsLiveSelect、supportsTraffic、canInstallCore。手机不展示下载 EXE、UAC 和托盘。界面通过 [Flutter 平台通道](https://docs.flutter.dev/platform-integration/platform-channels) 与系统宿主协作，生命周期由系统 VPN 组件掌管，Flutter 重新打开后重读状态。

| 平台 | 原生责任 | 验证重点 |
| --- | --- | --- |
| Android | Kotlin，[VpnService](https://developer.android.com/develop/connectivity/vpn) 授权、前台服务、建立 TUN、保护上游连接 | 授权撤销、切网、锁屏、进程重建、ABI 与包体 |
| iOS | Swift，Network Extension 的 [NEPacketTunnelProvider](https://developer.apple.com/documentation/networkextension/nepackettunnelprovider)、隧道配置和共享数据 | 能力签名、扩展内存、App Group、Keychain、主应用退出后重连 |

优先做 Android 技术验证。评估固定版本的 [上游 libbox](https://github.com/SagerNet/sing-box/tree/v1.14.9/experimental/libbox) 绑定，按平台构建并随应用交付。验证系统 TUN 交接、DNS 映射、状态回报及授权条款后再承诺移动端支持。避免两个组件重复创建隧道，避免依赖移动后台常驻 Dart 或桌面回环控制端口。
