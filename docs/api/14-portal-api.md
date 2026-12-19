# 14 用户端与桌面客户端 API 接口文档

> 2026-12-15 增补见[用户组、按服务器下载与流量分析](15-用户组与流量分析.md)。下载需通过组授权，旧订阅升级后须重新生成。

本文定义面向普通用户门户（Web `/portal`）与原生客户端（如 Windows 桌面端 `singbox-for-windows`、移动端等）的全部用户侧 HTTP 接口、鉴权机制、配置导出格式与集成规范。

> 前提条件：服务端须运行在 `mode: center` 且启用 `SBM_PROVISION_ENABLED=true`。未启用时，`/api/v1/portal/status` 返回 `enabled: false`，其余 `/api/v1/portal/*` 接口返回 `403 forbidden`。

---

## 1. 通用协议与安全约束

### 1.1 基础约定

- **业务前缀**：`/api/v1/portal/*`（探活接口 `/healthz`、`/readyz` 无 `/api/v1` 前缀）。
- **编码与命名**：UTF-8 JSON，`snake_case` 命名。所有字节数、累计连接数等 64 位计数均采用 **十进制字符串（DecimalString）**，避免精度丢失；时间戳均为 Unix 秒级整数。
- **大小限制**：请求体最大 **1 MiB**（超限返回 `413 payload_too_large`）。
- **安全响应头**：所有 `/api/v1/*` 响应均携带 `Cache-Control: no-store`、`X-Request-Id`、`X-Content-Type-Options: nosniff`、`X-Frame-Options: DENY`、`Referrer-Policy: no-referrer`。
- **跨域策略**：服务端默认不开 CORS；桌面/移动端原生客户端应通过底层 HTTP 客户端（如 Rust `reqwest`）直接发起请求，不要从异源浏览器页直接 `fetch`。

### 1.2 统一错误格式与状态码

所有错误响应均返回：

```json
{
  "error": {
    "code": "unauthenticated",
    "message": "用户名或密码错误"
  },
  "request_id": "550e8400-e29b-41d4-a716-446655440000"
}
```

| HTTP 状态码 | `error.code` | 含义与常见触发原因 |
|---|---|---|
| `400` | `invalid_argument` | 参数缺失、格式不合法、包含未声明的多余 JSON 字段、或 `Content-Type` 非 `application/json` |
| `401` | `unauthenticated` | 未携带凭据、Cookie/Bearer 令牌无效或已过期、密码错误、账号已被禁止登录或会话版本已失效 |
| `403` | `forbidden` | 用户门户未启用、CSRF/Origin 校验未通过、Cookie 模式下试图刷新 Bearer 令牌、订阅链接过期或达到访问上限、账号停用/到期/超额 |
| `404` | `not_found` | 订阅 token 不存在或已被替换吊销、FTP 远程文件缺失 |
| `409` | `conflict` | 用户名已被占用或为保留名；导出配置时未分配节点、无匹配协议节点、账号不可用或节点回执未生效/已过期 |
| `413` | `payload_too_large` | 请求体超过 1 MiB，或平台注册账号总数达到 5,000 上限 |
| `429` | `rate_limited` | 触发限流，响应头附带 `Retry-After`（秒） |
| `500` | `internal` | 服务端内部错误（不泄漏堆栈） |
| `503` | `unavailable` | 数据库/Redis 暂不可用，或生成/读取远程订阅链接时服务端未启用 FTP / FTP 读写失败 |

---

## 2. 认证模式（Cookie vs Bearer Token）

用户端支持 **Cookie 会话**（面向同源 Web 门户）与 **Bearer Token**（面向桌面端 / 移动端原生客户端）两种认证模式，**与管理员会话完全隔离**：

- 管理员 Cookie（`sbm_session`）不能访问任何 `/api/v1/portal/*` 受保护接口（返回 `401`）。
- 普通用户 Cookie（`sbm_user_session`）与 Bearer 令牌（`sbm_ut_*`）不能访问任何管理员接口（`/api/v1/users`、`/api/v1/servers`、`/api/v1/provision/*` 等，返回 `401`）。
- **权限撤销一致性**：两种模式均在每次请求时核对 MySQL `user_auth.session_version` 与 `login_enabled`。用户改密、管理员重置密码/禁用登录、或平台执行备份恢复后，**所有旧 Cookie 与所有旧 Bearer 令牌均立即失效**。

| 维度 | Cookie 模式（Web 门户） | Bearer Token 模式（桌面/原生客户端，推荐） |
|---|---|---|
| 登录参数 | `auth_mode: "cookie"`（或不传） | `auth_mode: "bearer"`，可选 `device_name` |
| 凭据形式 | `Cookie: sbm_user_session=<43位base64url>`（`Path=/api/v1/portal`，`HttpOnly`，`SameSite=Lax`） | `Authorization: Bearer sbm_ut_<43位base64url>`（总长 50 字符） |
| 有效期 | 固定 **7 天** | 固定 **30 天**，支持 `POST /portal/token/refresh` 无感轮换续期 |
| 写请求头要求 | 必须带匹配 `NUXT_APP_ORIGIN`（或别名）的 `Origin` + `X-Requested-With: sbm` + `Content-Type: application/json` | 无需 `Origin` 与 `X-Requested-With`；携带 JSON 请求体时需 `Content-Type: application/json`（空体 `POST`/`DELETE` 可省略） |
| 浏览器防 CSRF | 全写接口强校验 Origin + 自定义头 | 登录/注册只要请求带了 `Origin` 头仍强校验同源；原生客户端不带 `Origin` 与 `Cookie` 时放行注册及 `auth_mode=bearer` 登录 |

> 安全约束：若受保护接口请求同时携带了 `Authorization` 头与 `Cookie` 头，服务端严格只校验 `Authorization: Bearer`，**不会**在 Bearer 无效时静默回退到 Cookie。

---

## 3. 接口清单总览

| 分类 | 方法与路径 | 鉴权 | 用途 |
|---|---|---|---|
| 探活 | `GET /healthz` | 无 | 进程存活检查 |
| 探活 | `GET /readyz` | 无 | MySQL / Redis / 迁移 / 管理员初始化就绪检查 |
| 发现 | `GET /api/v1/portal/status` | 无 | 查询用户门户开关、支持的认证模式、配置格式、协议与输入规则 |
| 认证 | `POST /api/v1/portal/register` | 无（原生免 Origin） | 自助注册账号 |
| 认证 | `POST /api/v1/portal/login` | 无（Bearer 原生免 Origin） | 用户登录（签发 Cookie 或 Bearer Token） |
| 认证 | `POST /api/v1/portal/token/refresh` | Bearer Token | 轮换续期 Bearer Token（旧令牌立即作废） |
| 认证 | `POST /api/v1/portal/logout` | Cookie / Bearer | 退出登录，立即撤销当前会话/令牌 |
| 账号 | `GET /api/v1/portal/me` | Cookie / Bearer | 获取个人资料、本月流量/配额、到期时间、配置就绪度与节点状态 |
| 账号 | `PUT /api/v1/portal/profile` | Cookie / Bearer | 修改个人显示昵称（`display_name`） |
| 账号 | `PUT /api/v1/portal/password` | Cookie / Bearer | 修改登录密码（撤销该用户全部会话/令牌） |
| 公告 | `GET /api/v1/portal/announcements/public` | 无 | 获取面向未登录访客的生效公开公告列表 |
| 公告 | `GET /api/v1/portal/announcements` | Cookie / Bearer | 获取当前用户可见的全部生效公告（含分组定向）及未读数 |
| 公告 | `POST /api/v1/portal/announcements/read` | Cookie / Bearer | 将指定公告或全部可见公告标记为已读 |
| 节点 | `GET /api/v1/portal/nodes` | Cookie / Bearer | 获取无凭据的节点清单、端点元数据、出站 tag 与同步状态 |
| 流量 | `GET /api/v1/portal/traffic` | Cookie / Bearer | 获取本人历史流量曲线与按节点汇总 |
| 配置 | `GET /api/v1/portal/config` | Cookie / Bearer | 直接拉取 sing-box 客户端配置 JSON（支持格式、协议过滤、ETag/304） |
| 订阅 | `GET /api/v1/portal/config-link` | Cookie / Bearer | 查询当前远程订阅链接状态 |
| 订阅 | `POST /api/v1/portal/config-link` | Cookie / Bearer | 上传配置至 FTP 并生成新订阅链接（旧链接立即作废） |
| 订阅 | `DELETE /api/v1/portal/config-link` | Cookie / Bearer | 吊销当前远程订阅链接 |
| 订阅 | `GET /api/v1/portal/sub/:token` | URL Token | 免登录通过订阅链接下载 sing-box 配置 JSON（支持 ETag/304） |

---

## 4. 接口详细规范

### 4.1 探活与能力探测

#### `GET /healthz` / `GET /readyz`

- 无需认证。
- `/healthz` 返回 `200 {"ok":true}`。
- `/readyz` 就绪返回 `200 {"ok":true}`，依赖未就绪返回 `503 {"ok":false}`。

#### `GET /api/v1/portal/status`

客户端启动或用户配置服务器地址后应首先调用，用于确认服务端已开启用户门户以及支持的能力集合。

- **鉴权**：无。
- **响应 `200`**：

```json
{
  "enabled": true,
  "api_version": 1,
  "auth_modes": ["cookie", "bearer"],
  "config_formats": ["mixed", "windows-tun", "tun"],
  "supported_protocols": ["tuic", "vless", "hysteria", "hysteria2"],
  "ftp_links_enabled": false,
  "rules": {
    "username_pattern": "^[a-z0-9][a-z0-9_-]{0,31}$",
    "password_min_chars": 9,
    "password_max_bytes": 72,
    "display_name_max_chars": 64
  }
}
```

---

### 4.2 注册、登录、续期与退出

#### `POST /api/v1/portal/register`

自助注册新用户。**注册成功后不会自动登录**，客户端需继续调用 `POST /api/v1/portal/login`；新账号默认无已分配节点，需管理员分配后才能拉取配置。

- **鉴权**：无。
  - 原生客户端：不带 `Origin` 和 `Cookie`，仅带 `Content-Type: application/json`。
  - 浏览器：必须带合法 `Origin` + `X-Requested-With: sbm` + `Content-Type: application/json`。
- **限流**：同客户端 IP 每小时最多 **10 次**（超限 `429`，`Retry-After: 3600`）。
- **请求体**（严格白名单，不允许传多余字段）：

```json
{
  "name": "alice",
  "password": "example-user-password",
  "display_name": "Alice"
}
```

| 字段 | 类型 | 必填 | 约束 |
|---|---|---|---|
| `name` | string | 是 | 匹配 `^[a-z0-9][a-z0-9_-]{0,31}$`（1–32 位）；注册后不可修改；保留名 `sun`、`u1001`、`admin`、`administrator` 及已存在/已观察/已导入用户名返回 `409` |
| `password` | string | 是 | 至少 9 个 Unicode 字符，UTF-8 字节长度不超过 72，禁止 `\0`、`\r`、`\n` |
| `display_name` | string | 否 | 0–64 个字符，默认 `""` |

- **响应 `200`**：`{ "ok": true }`
- **典型错误**：`400 invalid_argument`、`403 forbidden`、`409 conflict`、`413 payload_too_large`（达 5,000 账号上限）、`429 rate_limited`。

#### `POST /api/v1/portal/login`

- **鉴权**：无。
  - 原生客户端使用 `auth_mode: "bearer"` 时：不带 `Origin` 和 `Cookie`，仅带 `Content-Type: application/json`。
  - Cookie 模式（默认）：必须带合法 `Origin` + `X-Requested-With: sbm` + `Content-Type: application/json`；无 `Origin` 请求 Cookie 登录直接返回 `403`。
- **限流**：同客户端 IP 每 5 分钟 **40 次**；同用户名每 5 分钟 **15 次**（超限 `429`，`Retry-After: 300`）。
- **请求体**（严格白名单）：

```json
{
  "name": "alice",
  "password": "example-user-password",
  "auth_mode": "bearer",
  "device_name": "Windows-Desktop"
}
```

| 字段 | 类型 | 必填 | 说明 |
|---|---|---|---|
| `name` | string | 是 | 用户名 |
| `password` | string | 是 | 登录密码 |
| `auth_mode` | `"cookie" \| "bearer"` | 否 | 默认 `"cookie"`；桌面/移动端客户端请传 `"bearer"` |
| `device_name` | string | 否 | 设备备注（0–64 字符），仅在 Bearer 模式随令牌保存在 Redis 会话元数据中 |

- **响应 `200`（Bearer 模式，不下发 Cookie）**：

```json
{
  "authenticated": true,
  "auth_mode": "bearer",
  "user_name": "alice",
  "token_type": "Bearer",
  "access_token": "sbm_ut_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
  "expires_ts": 1800000000
}
```

- **响应 `200`（Cookie 模式，同时下发 `Set-Cookie: sbm_user_session=...`）**：

```json
{
  "authenticated": true,
  "user_name": "alice",
  "expires_ts": 1798000000
}
```

- **典型错误**：`400 invalid_argument`、`401 unauthenticated`（用户名/密码错误或账号被禁登）、`403 forbidden`、`429 rate_limited`。

#### `POST /api/v1/portal/token/refresh`

轮换续期 Bearer 令牌。新令牌立即生效（重新计算 30 天 TTL），旧令牌在服务端立即删除。建议桌面端在距离 `expires_ts` 不足 7 天时静默调用。

- **鉴权**：仅支持 `Authorization: Bearer <access_token>`（Cookie 会话调用返回 `403`）。
- **限流**：同用户每 5 分钟最多 **20 次**。
- **请求体**：可省略空体，或传 `{}` / `{ "device_name": "新设备名" }`（不传 `device_name` 时沿用原值）。
- **响应 `200`**：结构与 Bearer 登录完全相同，返回新的 `access_token` 与 `expires_ts`。

#### `POST /api/v1/portal/logout`

撤销当前会话或 Bearer 令牌。

- **鉴权**：Cookie 或 `Authorization: Bearer <access_token>`。
- **请求体**：Cookie 模式需传 `{}`；Bearer 模式可空体或 `{}`。
- **响应 `200`**：`{ "ok": true }`（Cookie 模式同时清除 `sbm_user_session`）。

---

### 4.3 个人资料、配额与密码管理

#### `GET /api/v1/portal/me`

获取当前用户账号状态、上海时区（UTC+8）自然月流量汇总、剩余配额、到期时间、配置是否就绪以及已分配节点摘要。

- **鉴权**：Cookie 或 Bearer。
- **响应 `200`**：

```json
{
  "user_name": "alice",
  "display_name": "Alice",
  "auth_mode": "bearer",
  "admin_enabled": true,
  "lifecycle": "active",
  "effective_reason": "enabled",
  "limit_bytes": "107374182400",
  "used_bytes": "1572864000",
  "used_up_bytes": "314572800",
  "used_down_bytes": "1258291200",
  "remaining_bytes": "105713536000",
  "period_start_ts": 1796054400,
  "expires_ts": 1798732800,
  "expires_session_ts": 1800000000,
  "config_ready": true,
  "config_blocked_reason": null,
  "profiles": [
    {
      "profile_id": "prof-hk1-tuic",
      "server_id": "hk1",
      "server_name": "香港 1",
      "inbound_tag": "tuic-in",
      "protocol": "tuic",
      "enabled": true,
      "desired_credential_version": "1",
      "desired_revision": "5",
      "applied_revision": "5",
      "status": "applied",
      "error_code": null
    }
  ]
}
```

关键枚举说明：
- `limit_bytes === "0"` 表示不限额，此时 `remaining_bytes` 为 `null`。
- `effective_reason`：`enabled`（正常可用）| `disabled`（管理员停用）| `expired`（已到期）| `quota`（本月额度用尽）| `retiring`（撤销中）| `retired`（已退役）。
- `config_ready` / `config_blocked_reason`：客户端可直接据此判断是否允许拉取配置以及展示提示文案：
  - `null`：可立即导出；
  - `disabled` / `expired` / `quota` / `retiring` / `retired`：账号状态受限；
  - `no_profiles`：尚未分配任何启用节点；
  - `node_pending`：节点配置正在同步下发中；
  - `node_stale`：节点回执超过 600 秒未刷新；
  - `node_failed`：节点下发失败或回滚失败。
- `profiles[].status`：`pending` | `applied` | `stale` | `failed` | `rollback_failed`。

#### `PUT /api/v1/portal/profile`

修改当前用户的显示昵称（用户名 `user_name` 绑定流量统计与入站标识，不可修改）。

- **鉴权**：Cookie 或 Bearer。
- **请求体**（严格白名单）：`{ "display_name": "Alice (Windows)" }`（0–64 字符）。
- **响应 `200`**：`{ "ok": true, "user_name": "alice", "display_name": "Alice (Windows)" }`。

#### `PUT /api/v1/portal/password`

修改登录密码。成功后服务端递增 `session_version` 并清除当前会话，**该用户在所有设备上的 Cookie 与 Bearer 令牌全部立即失效**，客户端应清空本地凭据并引导重新登录。

- **鉴权**：Cookie 或 Bearer。
- **限流**：同用户每 5 分钟 **10 次**。
- **请求体**（严格白名单）：`{ "old_password": "...", "new_password": "..." }`（新密码须满足 ≥ 9 字符、≤ 72 UTF-8 字节）。
- **响应 `200`**：`{ "ok": true }`。
- **典型错误**：`400 invalid_argument`、`401 unauthenticated`（原密码错误）、`429 rate_limited`。

---

### 4.3.1 系统公告（公开与用户定向）

#### `GET /api/v1/portal/announcements/public`

获取当前处于生效时间窗口内、已启用且 `audience = "public"` 的公开公告（无需登录，适用于欢迎页/登录页）。

- **鉴权**：无（需服务端开启用户门户，否则返回 `403 forbidden`）。
- **排序**：置顶优先 → 等级（`urgent` > `maintenance` > `info`）→ 最近更新时间倒序。
- **响应 `200`**：

```json
{
  "items": [
    {
      "id": "ann-001",
      "title": "节点例行维护通知",
      "content": "今晚 23:00–23:10 维护升级。",
      "level": "maintenance",
      "audience": "public",
      "pinned": true,
      "popup": true,
      "starts_ts": 1800000000,
      "ends_ts": 1800003600,
      "created_ts": 1799990000,
      "updated_ts": 1799990000
    }
  ]
}
```

#### `GET /api/v1/portal/announcements`

获取当前登录用户可见的全部生效公告（包含 `public`、`all` 及匹配当前用户所属分组的 `groups` 定向公告），并附带各条公告的已读状态与未读总数。

- **鉴权**：Cookie 或 Bearer。
- **响应 `200`**：

```json
{
  "items": [
    {
      "id": "ann-001",
      "title": "节点例行维护通知",
      "content": "今晚 23:00–23:10 维护升级。",
      "level": "maintenance",
      "audience": "public",
      "pinned": true,
      "popup": true,
      "starts_ts": null,
      "ends_ts": null,
      "created_ts": 1799990000,
      "updated_ts": 1799990000,
      "read": false,
      "read_ts": null
    }
  ],
  "unread_count": 1
}
```

> 向后兼容：`GET /api/v1/portal/me` 继续返回 `announcement`（自动取当前用户可见的首条生效公告摘要）以及新增的 `unread_announcements` 未读数，老版本客户端无需升级即可正常展示最新公告。

#### `POST /api/v1/portal/announcements/read`

将指定公告或当前全部可见公告标记为已读（仅对当前用户可见的生效公告生效）。

- **鉴权**：Cookie 或 Bearer。
- **请求体**（严格白名单，二选一）：
  - 单条/批量：`{ "ids": ["ann-001"] }`（1–100 个 ID）
  - 全部已读：`{ "all": true }`
- **响应 `200`**：`{ "ok": true, "unread_count": 0 }`

> 管理端公告 CRUD 接口：`GET /api/v1/admin/announcements`、`POST /api/v1/admin/announcements`、`PUT /api/v1/admin/announcements/:id`（支持 `reset_reads: true` 重置全体已读状态）、`DELETE /api/v1/admin/announcements/:id`。

---

### 4.4 节点列表与个人流量查询

#### `GET /api/v1/portal/nodes`

返回当前用户已分配节点的**无凭据**元数据（不含 UUID / 密码 / 混淆密钥），用于在拉取完整配置前展示节点列表、协议、传输层、目标端口及同步状态；`outbound_tag` 与 `GET /portal/config` 中生成的出站 tag 完全一致。

- **鉴权**：Cookie 或 Bearer。
- **响应 `200`**：

```json
{
  "config_ready": true,
  "config_blocked_reason": null,
  "items": [
    {
      "profile_id": "prof-hk1-tuic",
      "server_id": "hk1",
      "server_name": "香港 1",
      "inbound_tag": "tuic-in",
      "outbound_tag": "hk1-tuic-alice",
      "protocol": "tuic",
      "enabled": true,
      "status": "applied",
      "error_code": null,
      "desired_revision": "5",
      "applied_revision": "5",
      "endpoint": {
        "server": "hk1.example.com",
        "server_port": 443,
        "tls_server_name": "hk1.example.com",
        "transport_type": null,
        "has_obfs": false
      }
    }
  ]
}
```

#### `GET /api/v1/portal/traffic`

查询当前用户自己的历史流量趋势曲线及分节点汇总（强制限定为当前登录用户，零流量账号返回空数组而非 404）。

- **鉴权**：Cookie 或 Bearer。
- **Query 参数**（均可选）：
  - `from` / `to`：左闭右开 Unix 秒区间，缺省为近 24 小时，最大跨度 400 天，自动受服务端数据保留期截断。
  - `step`：聚合步长（秒），受数据点数上限 2,000 约束；省略时自动选表（`minute` 或 `hour`）与步长。
  - `server`：按 `server_id` 筛选单台节点（省略或 `all` 表示全部）。
- **响应 `200`**：

```json
{
  "step": 3600,
  "table": "hour",
  "effective_from": 1797264000,
  "effective_to": 1797350400,
  "summary": {
    "up": "104857600",
    "down": "943718400",
    "total": "1048576000",
    "conns": "128"
  },
  "points": [
    { "t": 1797264000, "up": "104857600", "down": "943718400", "conns": "128" }
  ],
  "by_server": [
    {
      "server_id": "hk1",
      "server_name": "香港 1",
      "up": "104857600",
      "down": "943718400",
      "conns": "128"
    }
  ]
}
```

---

### 4.5 获取客户端配置（直连拉取，推荐桌面端使用）

#### `GET /api/v1/portal/config`

直接由中心动态组装并返回当前用户的完整 sing-box 客户端配置 JSON（**不依赖 FTP**）。只导出节点控制 Agent 已确认生效且回执新鲜（≤ 600 秒）的凭据；响应始终包含 `ETag` 与 `X-Config-Sha256`，支持 `If-None-Match` 条件拉取。

- **鉴权**：Cookie 或 Bearer。
- **请求头（可选）**：`If-None-Match: "<上次响应的 sha256>"`（配置无变化时返回 `304 Not Modified` 空体）。
- **Query 参数（均可选）**：

| 参数 | 取值 | 默认值 | 说明 |
|---|---|---|---|
| `format` | `mixed` \| `windows-tun` \| `tun` | `mixed` | `mixed`：本地 `127.0.0.1:2080` 混合代理入站；`windows-tun` / `tun`：适配 Windows 与 sing-box 1.14+ 的单 TUN + DNS + selector + cache_file 完整配置 |
| `protocols` | 逗号分隔的协议列表，如 `tuic,vless` | 全部已分配协议 | 仅导出指定协议的节点（可选值：`tuic`、`vless`、`hysteria`、`hysteria2`）；过滤后无节点返回 `409` |
| `strict_route` | `true` \| `false` \| `1` \| `0` | `true` | 仅 `windows-tun` / `tun` 生效，控制 TUN 的 `strict_route` |
| `tun_interface_name` | `^[a-zA-Z0-9_-]{1,32}$` | `singbox-tun` | 仅 `windows-tun` / `tun` 生效，自定义 TUN 网卡名 |

- **响应头**：
  - `ETag: "<64位小写hex>"`
  - `X-Config-Sha256: <64位小写hex>`
- **响应 `200`（`format=windows-tun&protocols=tuic,vless` 示例）**：

```json
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "type": "https",
        "tag": "dns-remote",
        "server": "1.1.1.1",
        "detour": "proxy"
      },
      {
        "type": "udp",
        "tag": "dns-direct",
        "server": "223.5.5.5"
      }
    ],
    "final": "dns-remote",
    "strategy": "ipv4_only"
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "interface_name": "singbox-tun",
      "address": ["172.19.0.1/30"],
      "auto_route": true,
      "strict_route": true,
      "udp_timeout": "5m"
    }
  ],
  "outbounds": [
    {
      "type": "selector",
      "tag": "proxy",
      "outbounds": ["hk1-tuic-alice", "hk1-vless-alice"],
      "default": "hk1-tuic-alice",
      "interrupt_exist_connections": true
    },
    {
      "type": "tuic",
      "tag": "hk1-tuic-alice",
      "server": "hk1.example.com",
      "server_port": 443,
      "tls": { "enabled": true, "server_name": "hk1.example.com", "alpn": ["h3"] },
      "uuid": "00000000-0000-4000-8000-000000000001",
      "password": "<proxy-credential>",
      "congestion_control": "bbr"
    },
    {
      "type": "vless",
      "tag": "hk1-vless-alice",
      "server": "hk1.example.com",
      "server_port": 443,
      "tls": { "enabled": true, "server_name": "hk1.example.com" },
      "uuid": "00000000-0000-4000-8000-000000000002",
      "transport": { "type": "ws", "path": "/ws" }
    },
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      { "action": "sniff" },
      { "protocol": "dns", "action": "hijack-dns" },
      { "ip_is_private": true, "outbound": "direct" }
    ],
    "final": "proxy",
    "auto_detect_interface": true,
    "default_domain_resolver": "dns-direct"
  },
  "experimental": {
    "cache_file": {
      "enabled": true
    }
  }
}
```

- **响应 `304`**：配置未变更，空响应体。
- **典型错误**：
  - `400 invalid_argument`：`format` / `protocols` / `strict_route` / `tun_interface_name` 非法；
  - `409 conflict`：尚未分配节点、无匹配协议节点、账号停用/到期/超额、或所涉及节点回执未生效/已过期。

---

### 4.6 远程订阅链接（可选，依赖服务端启用 FTP）

适用于生成免登录订阅 URL 或二维码导入第三方 sing-box 客户端；桌面端已登录时建议直接调用 `GET /api/v1/portal/config`。

#### `GET /api/v1/portal/config-link`

查询当前用户最新订阅链接的元数据。未生成过时 `active: false, generation_count: 0, sub_url: null`。

- **鉴权**：Cookie 或 Bearer。
- **响应 `200`**：

```json
{
  "active": true,
  "generation_count": 2,
  "version": 2,
  "sub_url": "https://panel.example.com/api/v1/portal/sub/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
  "sub_path": "/api/v1/portal/sub/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
  "ftp_path": "alice/v2.json",
  "created_ts": 1797300000,
  "expires_ts": 1799892000,
  "access_count": 3,
  "max_access_count": 10,
  "last_accessed_ts": 1797310000
}
```

#### `POST /api/v1/portal/config-link`

导出当前配置上传至 FTP（`<user>/v<version>.json`），吊销此前全部未吊销的旧链接并生成新订阅链接。若服务端未启用 FTP，返回 `503 unavailable`。

- **鉴权**：Cookie 或 Bearer。
- **请求体**（全部可选，严格白名单）：

```json
{
  "ttl_seconds": 2592000,
  "max_access_count": null,
  "format": "windows-tun",
  "protocols": ["tuic", "vless"],
  "strict_route": true,
  "tun_interface_name": "singbox-tun"
}
```

| 字段 | 类型 | 默认值 | 约束 |
|---|---|---|---|
| `ttl_seconds` | integer | `2592000`（30 天） | `60..31536000`（60 秒至 365 天），实际 `expires_ts` 不会超过账号到期时间 |
| `max_access_count` | integer \| null | `null`（不限） | `1..100000` 或 `null` |
| `format` | string | `"mixed"` | 同 `/portal/config` |
| `protocols` | string[] \| string | 全部 | 同 `/portal/config` |
| `strict_route` | boolean | `true` | 同 `/portal/config` |
| `tun_interface_name` | string | `"singbox-tun"` | 同 `/portal/config` |

- **响应 `200`**：同 `GET /api/v1/portal/config-link`。

#### `DELETE /api/v1/portal/config-link`

立即吊销当前有效订阅链接。

- **鉴权**：Cookie 或 Bearer（Cookie 模式需发 `{}`；Bearer 模式可空体）。
- **响应 `200`**：更新后的 `PortalConfigLink`（`active: false, sub_url: null`）。

#### `GET /api/v1/portal/sub/:token`

免登录订阅配置下载接口。

- **鉴权**：URL 路径参数 `token`（正则 `^[A-Za-z0-9_-]{32,128}$`）。
- **限流**：同客户端 IP 每分钟 **60 次**（超限 `429`，`Retry-After: 60`）。
- **条件缓存**：支持 `If-None-Match`；校验 token 有效、未过期、未超次数、账号有效后若 `ETag` 命中，直接返回 `304 Not Modified`（不消耗 `access_count`）。
- **响应 `200`**：返回完整 sing-box 配置 JSON，响应头含 `ETag`、`X-Config-Sha256`、`Content-Disposition: inline; filename="sing-box-<user>-v<n>.json"`。
- **典型错误**：`404 not_found`（token 无效/已吊销/文件缺失）、`403 forbidden`（链接过期/达到最大访问次数/账号停用、到期或超额）、`429 rate_limited`、`503 unavailable`（FTP 不可用或 SHA-256 校验失败）。

---

## 5. `singbox-for-windows`（Flutter + Rust）专项接入指南

### 5.1 推荐接入流程

```text
1. 用户输入服务器地址 BaseURL（建议 HTTPS，如 https://panel.example.com）
   └─ GET {BaseURL}/api/v1/portal/status
      确认 enabled === true，读取 auth_modes / config_formats / rules

2. 注册（可选）与登录（原生 Rust reqwest，无需伪造 Origin）
   ├─ 注册：POST {BaseURL}/api/v1/portal/register
   │       Body: { "name": "...", "password": "...", "display_name": "..." }
   └─ 登录：POST {BaseURL}/api/v1/portal/login
           Body: { "name": "...", "password": "...", "auth_mode": "bearer", "device_name": "<主机名>" }
      拿到 access_token ("sbm_ut_...") 与 expires_ts
      → 写入 Windows DPAPI（crates/windows_runtime/src/dpapi.rs）加密持久化，切勿明文落盘或打日志

3. 同步账号状态与节点预览
   ├─ GET {BaseURL}/api/v1/portal/me       （展示配额进度条、到期时间、config_ready / config_blocked_reason）
   ├─ GET {BaseURL}/api/v1/portal/nodes    （展示无凭据节点清单与各节点同步状态）
   └─ GET {BaseURL}/api/v1/portal/traffic  （可选：展示用户近 7/30 天流量曲线与分节点统计）

4. 拉取并导入可运行配置（与 singbox-for-windows 白名单 100% 对齐）
   └─ GET {BaseURL}/api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2
      Headers:
        Authorization: Bearer sbm_ut_...
        If-None-Match: "<上次已保存的 ETag>"   （首次省略）
      ├─ 304 Not Modified → 本地配置无变化，跳过重建
      └─ 200 OK → 将响应体字节直接送入 crates/domain/src/config.rs 的 analyze_config_bytes()
                 → 校验 can_activate() == true（0 阻塞项、0 远程规则集）
                 → 走现有 check → materialize_runtime_config() → 助手启动流程

5. 会话维护与异常处理
   ├─ 距 expires_ts 不足 7 天时：POST {BaseURL}/api/v1/portal/token/refresh 静默轮换并更新 DPAPI
   ├─ 任意接口返回 401：清空本地令牌，跳转登录页（密码变更、管理员重置或会话过期）
   ├─ 修改密码：PUT {BaseURL}/api/v1/portal/password → 清空本地令牌并重新登录
   └─ 退出登录：POST {BaseURL}/api/v1/portal/logout → 清空本地令牌
```

### 5.2 与 `singbox-for-windows` 安全白名单核对表

当桌面端请求 `GET /api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2` 时，服务端输出已逐项对齐 `crates/domain/src/config.rs` 的0.2.0 执行白名单：

| 校验项 | `singbox-for-windows` 约束 | `format=windows-tun&protocols=tuic,vless,hysteria2` 输出 |
|---|---|---|
| 顶层字段 | 仅允许 `log/dns/http_clients/inbounds/outbounds/route/experimental` | 仅含 `log/dns/inbounds/outbounds/route/experimental` |
| 日志输出 | 禁止 `log.output` | 仅 `{ "level": "info", "timestamp": true }` |
| 入站 | 必须且仅有 1 个 `tun`，剔除 Linux 专用字段 | 1 个干净 `tun`（`auto_route: true, strict_route: true`），0 个 Linux 专用字段 |
| 出站 | 1 个 `selector`，协议白名单 `selector/tuic/vless/hysteria2/direct/block/dns` | 1 个 `selector`（`interrupt_exist_connections: true`）+ `tuic`/`vless`/`hysteria2` 节点 + `direct` |
| DNS | 无引导循环，仅允许受审 DNS 类型 | `dns-remote`（DoH `1.1.1.1`，`detour: "proxy"`）+ `dns-direct`（UDP `223.5.5.5`，供 `route.default_domain_resolver` 解析节点域名） |
| 规则集 | 不含任意本地路径或需代理的远程规则集 | 无远程 `rule_set`，`rules_ready` 立即可用 |
| `experimental` | 禁止外部 `clash_api`、`v2ray_api` 与自定义 `cache_file.path` | 仅 `{ "cache_file": { "enabled": true } }`，交由助手物化注入受控 `clash_api` 与隔离 `cache_file.path` |

> Windows 客户端 0.2.0 支持 Hysteria2。旧版客户端请保留 `protocols=tuic,vless`。不要省略协议过滤，否则可能包含尚不支持的第一代 Hysteria。

### 5.3 网络与部署注意事项

- **HTTPS 与局域网**：生产环境建议在 `singboxManage` 前置 HTTPS 反代。`singbox-for-windows` 的中心客户端同时支持 `http://` 与 `https://` 中心地址（明文 HTTP 会在导入预览中标记风险）；通用订阅下载器（`downloader.rs`）默认拒绝私网/回环 IP（防 SSRF）且明文 HTTP 需显式授权，二者分开策略管理。
- **不把内核速率当作套餐余量**：本地 sing-box Clash API 展示的是单机瞬时速率；用户当月累计流量与余量一律以 `GET /api/v1/portal/me`（及 `GET /api/v1/portal/traffic`）为准。

---

## 6. 快速联调示例（`curl`）

```bash
BASE="https://panel.example.com"

# 1. 探测能力
curl -sS "$BASE/api/v1/portal/status"

# 2. 注册（原生客户端，无需 Origin）
curl -sS -X POST "$BASE/api/v1/portal/register" \
  -H "Content-Type: application/json" \
  -d '{"name":"alice","password":"example-user-password","display_name":"Alice"}'

# 3. Bearer 登录
TOKEN=$(curl -sS -X POST "$BASE/api/v1/portal/login" \
  -H "Content-Type: application/json" \
  -d '{"name":"alice","password":"example-user-password","auth_mode":"bearer","device_name":"Windows-PC"}' \
  | node -e "console.log(JSON.parse(require('fs').readFileSync(0,'utf8')).access_token)")

# 4. 查看额度与节点状态
curl -sS "$BASE/api/v1/portal/me" -H "Authorization: Bearer $TOKEN"
curl -sS "$BASE/api/v1/portal/nodes" -H "Authorization: Bearer $TOKEN"
curl -sS "$BASE/api/v1/portal/traffic" -H "Authorization: Bearer $TOKEN"

# 5. 拉取 Windows TUN 配置（带 ETag 条件请求）
curl -i -sS "$BASE/api/v1/portal/config?format=windows-tun&protocols=tuic,vless,hysteria2" \
  -H "Authorization: Bearer $TOKEN"

# 6. 刷新令牌 / 退出登录
curl -sS -X POST "$BASE/api/v1/portal/token/refresh" -H "Authorization: Bearer $TOKEN"
curl -sS -X POST "$BASE/api/v1/portal/logout" -H "Authorization: Bearer $TOKEN"
```
