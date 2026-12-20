# 03　内核来源与配置适配

[返回索引](./README.md)　·　[合成样例](./examples/structure-only.json)

## 1. 官方内核

2026-12-14 查询 [SagerNet/sing-box Releases](https://github.com/SagerNet/sing-box/releases) 和 [最新稳定版 API](https://api.github.com/repos/SagerNet/sing-box/releases/latest)，选择 **v1.14.9**。上游还有预发布版，首版不跟随预发布渠道。以下为此次查询的静态记录，未来升级应重新核验。

| 架构 | 官方资产直链 | ZIP SHA-256 |
| --- | --- | --- |
| x64 首发 | [sing-box-1.14.9-windows-amd64.zip](https://github.com/SagerNet/sing-box/releases/download/v1.14.9/sing-box-1.14.9-windows-amd64.zip) | `51fe912f6b357aca1863a747e9e521603c922fdc1557eecbef5f1271186c76f1` |
| ARM64 候选 | [sing-box-1.14.9-windows-arm64.zip](https://github.com/SagerNet/sing-box/releases/download/v1.14.9/sing-box-1.14.9-windows-arm64.zip) | `6b7e7f617d02b80d62ea6c8feac940cfa476fd6c3006d75365caa38014a07d2d` |

**已验证 x64。** 下载的 ZIP 为 33,253,213 字节，摘要与官方 API 匹配。包内有 sing-box.exe、libcronet.dll 和 LICENSE。单独提取的 exe 摘要为 `3b05bed4dcbfcaf2cea3de786486d8bcc0354582b104a31db67c3a7c27ff9b2c`。version 返回 1.14.9、windows/amd64，构建含 with_quic 和 with_clash_api。ARM64 仅核对资产元数据。

### 获取与回退

1. 发版流程从 [固定 tag 元数据](https://api.github.com/repos/SagerNet/sing-box/releases/tags/v1.14.9) 读 assets，按操作系统和架构精确匹配文件名，不模糊匹配 legacy。记录版本、长度、下载 URL、ZIP 和允许文件的摘要。将清单置入受信任的签名安装包。latest 只用于发现更新。
2. 普通用户端使用 HTTPS 下载到 .part，限制跳转、大小、时长和解压总量。离线导入走同一流程。校验失败立即终止。拒绝绝对路径、路径穿越、符号链接、重复及非清单文件。按清单保留依赖和许可证。
3. 助手独立复核完整包和解压结果，在受保护目录按版本安装。执行 version 核实架构、版本和必需构建标签。单纯从同一网络响应取哈希不能替代受信清单。验证失败禁止以管理员身份运行。
4. 新版本先对候选运行配置执行 check，运行中不覆盖文件。切换失败保留旧版及匹配的缓存和配置。新旧版本缓存不共写。网络受限时提供浏览器下载入口和“选择官方 ZIP”，禁止自动改用未知镜像。
5. 公开发布前复核上游 [许可与项目声明](https://github.com/SagerNet/sing-box/blob/v1.14.9/README.md#license)、随包依赖、再分发与源码提供要求。移动绑定另作评估，保留第三方声明，不暗示官方出品。

## 2. 参考文件实际结构

用户提供的 xianggang1G-all.json 本次通过 HTTP 返回 200，正文 10,339 字节。没有把原始链接、节点信息或正文写入仓库。以下内容是一次采样，不能用作固定节点清单。对同路径 HTTPS 的尝试未成功，不能据此断定该站永远不支持 HTTPS。

| 模块 | 实际观察 | 对客户端的要求 |
| --- | --- | --- |
| log | level、timestamp | 运行副本强制启用日志并重定向到受控管道，ANSI、URL、凭据、地址和节点标签脱敏后进入运行日志 |
| inbounds | 1 个 tun，auto_route 开，strict_route 关，auto_redirect 关，含 iproute2 索引 | 主界面标明 TUN，保留原有严格路由选择。Windows 副本移除 Linux 专用字段并记录差异 |
| outbounds | 1 selector、2 TUIC、2 VLESS + WebSocket、1 direct，四个节点均有 TLS 配置 | 只按 selector.outbounds 顺序列 4 项，默认首个 TUIC。direct 供路由使用 |
| selector | interrupt_exist_connections 为 true | 切换可能中断正在传输的连接，确认后生效 |
| dns | HTTPS、HTTP/3、UDP 共 3 个服务器，3 条规则，ipv4_only | 保留解析器引用、预定义响应、分流、引导顺序。最终 DNS 经选择组 |
| http_clients | 2 个，默认客户端绕经选择组，另一个无 detour | 12 个规则集均显式指定第二个客户端，不能把规则请求强行改走默认代理 |
| route | 7 条规则，final 指向选择组，auto_detect_interface 开，含默认解析器、默认 HTTP 客户端 | 保持先后顺序与引用，限制性规则优先级不变 |
| route.rule_set | 12 个 remote / binary，全部是 HTTP | 来源风险单独展示。下载失败不静默丢规则 |
| experimental | cache_file.enabled 开，没有 clash_api | 缓存隔离。仅在运行副本内启用受限的本机控制接口 |

路由顺序可概括为嗅探 → 接管 DNS → 私网直连 → 拒绝匹配的 QUIC → 拒绝指定集合 → 指定代理流量 → 指定直连流量 → 其余交给选择组。不要据此禁用 TUIC 节点。入站流量被规则匹配与节点自身使用 QUIC 属于不同环节。

**双模式运行副本。** 原文只接受一个 TUN 或本机回环 mixed 入站。切换时保留原入站标签。TUN 未显式指定 `stack` 时，运行副本写入 `gvisor`，避免上游默认 `mixed` 所依赖的 Windows 防火墙和系统监听初始化路径；显式选择仍保留。合成 TUN 使用 IPv4 `172.19.0.1/30` 与 IPv6 `fd00::1/126` 双地址并默认开启 `strict_route`；`auto_route` 的显式 IPv4-only TUN 补入相同 IPv6 /126 地址，显式 strict_route 保持不变。对所有启用 `auto_route` 的 TUN，运行副本会把 TUN 地址规范化为网络段并加入 `route_exclude_address`，避免发往 TUN 网关的直连流量再次回到同一虚拟网卡；用户已有的排除项会保留。MTU、CIDR、stack 枚举和布尔字段在域层提前校验。TUN 开启自动路由且没有指定默认网卡时，运行副本启用 `route.auto_detect_interface`，保留出站的显式网卡绑定。本地代理使用客户端指定的回环端口。规则模式保留原有路由顺序，未指定 `route.final` 时沿用第一个出站。全局模式在前置嗅探、DNS 和私网处理之后优先选择当前节点，带域名等附加条件的全局规则不替代这条兜底规则。

**兼容性结论。** [route.default_http_client](https://github.com/SagerNet/sing-box/blob/v1.14.9/docs/configuration/route/index.md) 和 [rule_set.http_client](https://github.com/SagerNet/sing-box/blob/v1.14.9/docs/configuration/rule-set/index.md) 从 1.14.0 引入。初版对该结构要求至少 1.14 系列，实际放行精确测试版本。不可为兼容旧内核直接删除 http_clients。参考 [TUN 字段说明](https://github.com/SagerNet/sing-box/blob/v1.14.9/docs/configuration/inbound/tun.md) 区分 Linux 字段，保留 auto_route、strict_route 与自动探测出口。strict_route 关闭时不承诺所有 DNS 都进入隧道。

## 3. 从原文到可运行副本

```text
未受信的 URL / 文件
  → 限额拉取、严格 JSON 解析 → 提取结构、检查引用和平台支持
  → 来源与风险预览 → 用户授权准备规则 → 核对内容与差异
  → 候选修订（原文字节 + 规则摘要 + 用户偏好 + 内核版本）
  → 生成受控副本 → check → 保存为已检查
  → 启动时重新物化并复核 → 本机就绪 → 标记为上次成功
```

### 输入和权限限制

- 首版仅收 UTF-8 JSON 对象，建议正文上限 2 MiB、嵌套 64 层、超时 15 秒、最多 3 次跳转。限制解压后的字节，拒绝重复键、HTML 登录页、URL 用户信息、非 HTTP(S) 和 HTTPS 降级。每跳及实际连接时复核目标，远端提供的地址不得指向本机、内网、链路本地或云元数据。配置中的私网匹配规则不受下载地址检查影响。
- 原文按字节只读加密保存，界面拿摘要。先检查 tag 唯一性、selector 默认值和成员、循环依赖、DNS 引导、路由与规则集引用、HTTP 客户端及 detour。错误按 JSON 路径定位，例如 `outbounds[0].default`。
- 提权执行按**支持字段白名单**构建。仅接受已审阅的 TUN、出站、传输和规则形式。外部控制器、任意读写路径、自定义日志文件、额外监听、外部 UI 下载、私钥路径等阻止激活，未知能力仅保存并列出。原文保持完整，禁止未经检查直送提权进程。
- 对 HTTP 先提示“配置可能被读取或替换，建议使用可信 HTTPS 或本地文件”。配置授权与后续规则下载分别确认。首次获取的摘要只能记录内容，不能证明身份。即使主配置改为 HTTPS，也要逐条判断规则集。

### 自定义 IP 分流

在「设置 → 代理与网络 → 自定义 IP 分流 → 管理规则」中输入目标 IPv4、IPv6 或 CIDR 网段，选择直连或代理后添加。单个 IP 自动补为 `/32` 或 `/128`。网段须填写起始地址，例如 `198.51.100.0/24`。最多 1024 条，不能重复。范围重叠时，先匹配的规则生效，可将单个 IP 上移到所属网段之前。

| 目标 | 名单内的规则 | 未命中规则的流量 |
| --- | --- | --- |
| 只覆盖指定范围 | 逐条选择直连或代理 | 跟随配置 |
| 名单内直连，其余代理 | 直连 | 其余代理 |
| 仅名单内代理，其余直连 | 代理 | 其余直连 |

TUN 和本地代理规则模式均保留原配置开头的嗅探、DNS 接管和私网处理，再匹配自定义规则。代理使用当前节点选择组，直连复用直连出口，缺少时自动创建。默认「跟随配置」继续执行后续规则和原有 `route.final`。**选择「其余代理」或「其余直连」会跳过后续分流和拦截规则**，仅在运行副本中替换默认出口。删除最后一条并保存即可恢复原配置。

规则只匹配进入内核且路由时已知目标 IP 的连接。仅提供域名的代理请求可能无法命中。Windows 系统代理绕过的地址不会进入本地代理。本地全局模式下，前置处理后的流量优先走当前节点。

规则通过 Windows DPAPI 按当前用户加密，应用于本机全部配置，刷新订阅不会覆盖。保存后按「修改配置后自动重连」设置生效，关闭自动重连或需要管理员授权时可在概览手动重连。

### 规则快照策略

为避免在提权进程中自动拉取未经确认的新 HTTP 规则，首版对参考结构使用受控快照。

1. 仅当规则 HTTP 客户端适合由普通权限下载器等价处理时启用，首版覆盖显式选择、无 detour 且无其他定制传输设置的客户端。显示实际下载方式和网络环境差异，不能等价处理时提示暂不支持，禁止悄悄绕过代理策略。
2. 展示协议、来源主机及数量，批准后限并发 3、单项 32 MiB、总量 128 MiB。验证格式、大小和 SHA-256。规则仍是不可信二进制，先在低权限、限资源环境用固定版本解析。记录每项摘要和差异，变更后需重新批准。
3. 助手复核并将规则复制到专属只读目录。在运行副本中把每项 remote 改成 local，保留 tag、binary 与所有引用，去除 url、http_client 和远程更新字段，生成受控路径。其余 http_clients 和 route.default_http_client 保留。此方案改变了规则更新时机，UI 标明“手动快照”，刷新配置时即使 JSON 未变也检查规则。
4. 所有文件备齐后才提交候选。旧版本和上一成功版本分开记录，用户拒绝或部分失败均不移动当前指针。恢复时一起切回内核、规则、配置和节点偏好。

### 节点和速率

[selector 官方说明](https://github.com/SagerNet/sing-box/blob/v1.14.9/docs/configuration/outbound/selector.md) 指明实时选择通过 Clash API。由助手在运行副本注入 [experimental.clash_api](https://github.com/SagerNet/sing-box/blob/v1.14.9/docs/configuration/experimental/clash-api.md)，仅监听 127.0.0.1 随机可用端口，每会话生成 32 字节随机密钥。无外部面板，不向 Dart 暴露通用 API、端口或密钥。端口冲突时重新生成副本并复核，禁止把密钥发给占用者。

| 操作 | 内核接口 | 客户端条件 |
| --- | --- | --- |
| 识别就绪 | GET /version 与 GET /proxies | Bearer 认证，结合进程和网卡检查 |
| 选择节点 | PUT /proxies/{编码后的组名}，JSON 只含 name | 以原始 tag 匹配并按路径段编码，拒绝非成员 |
| 核实结果 | GET /proxies | 按组的 now 和 all 同步。启动后也回读，避免缓存选择覆盖界面 |
| 展示速度 | GET /traffic 流 | 订阅中断显示“—”，所有值为当前内核口径，不能代表套餐余量 |

接口依据为固定版 [路由实现](https://github.com/SagerNet/sing-box/blob/v1.14.9/experimental/clashapi/server.go) 和 [选择组实现](https://github.com/SagerNet/sing-box/blob/v1.14.9/experimental/clashapi/proxies.go)。首选项按配置及组保存，成员消失时回退到有效默认值并提示。API 失联时只允许重新同步或经助手断开。

## 4. 静态检查记录

仓库内样例手工构造，使用保留地址、.invalid 域名和虚构凭据，仅模拟主要字段和数量。以下命令假设已准备通过校验的官方内核，并位于仓库根目录。

```powershell
sing-box.exe version
sing-box.exe check -c .\docs\examples\structure-only.json
```

本次 x64 结果为退出码 **0**。根据 [check 实现](https://github.com/SagerNet/sing-box/blob/v1.14.9/cmd/sing-box/cmd_check.go)，检查会构造实例，故不能当成无副作用的通用 JSON 解析器。该结果仅证明合成样例可通过本次检查。没有执行 run，没有联网验证节点、规则内容、控制接口或 TUN。不要用这个样例连接。
