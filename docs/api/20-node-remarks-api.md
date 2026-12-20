# 20 节点公开备注接口对接

前台已有 `GET /api/v1/portal/me` 时，直接读 `profiles[]` 即可。需要地址、端口等连接信息时再请求 `GET /api/v1/portal/nodes`。两个接口都带备注，无需逐个查询节点。

**列表用 `profile_id` 标识节点，连接用 `outbound_tag` 匹配配置。** 管理员按入站填写 `client_name`，同一服务器的多个入站可以有不同备注，也可以重名。所有获授权的用户都能看到公开备注。服务器内部备注和账号的 `note` 不会作为节点名称下发。

## 1. 用户端读取

同源 Web 使用用户登录后的 `sbm_user_session` Cookie。原生客户端使用 `Authorization: Bearer <access_token>`。普通用户只能读取备注。登录流程见 [用户端 API 文档](14-portal-api.md)。

| 请求 | 成功响应中的位置 | 用途 |
|---|---|---|
| `GET /api/v1/portal/me` | `profiles[]` | 账号首页、已分配节点、推荐节点 |
| `GET /api/v1/portal/nodes` | `items[]` | 节点列表，另含 `endpoint`，无代理凭据 |
| `GET /api/v1/portal/config` | `outbounds[].tag` | 已导出节点的实际名称，选择器也引用该名称 |

前两个接口返回 HTTP 200 时，直接读取响应对象。以下是同一用户的 `/portal/nodes` 响应节选，省略了地址、版本等字段。

```json
{
  "config_ready": true,
  "config_blocked_reason": null,
  "items": [
    {
      "profile_id": "hk-a",
      "server_id": "hk1",
      "server_name": "香港一号",
      "inbound_tag": "tuic-in",
      "protocol": "tuic",
      "client_name": "香港 · 日常",
      "outbound_tag": "香港 · 日常",
      "enabled": true,
      "status": "applied"
    },
    {
      "profile_id": "hk-b",
      "server_id": "hk1",
      "server_name": "香港一号",
      "inbound_tag": "hy2-in",
      "protocol": "hysteria2",
      "client_name": "香港 · 日常",
      "outbound_tag": "香港 · 日常 (2)",
      "enabled": true,
      "status": "applied"
    }
  ]
}
```

| 字段 | 类型 | 前台处理 |
|---|---|---|
| `profile_id` | `string` | 入站 ID。列表的 key 和当前账号保存的选中项都用它。 |
| `server_id` | `string` | 服务器 ID。用于匹配 `/portal/me` 的 `recommended_server` 和配置下载参数 `server`。 |
| `client_name` | `string` | 管理员填写的公开备注，未设置时为 `""`。兼容旧服务端时允许缺字段。 |
| `outbound_tag` | `string` 或 `null` | 服务端分配给当前用户的最终出站名。兼容旧响应时允许缺字段。原样使用，包括空格和编号。 |
| `server_name`、`inbound_tag`、`protocol` | `string` | 服务器名称、原始入站标识、协议。可用于无备注时的显示和详情。 |

## 2. 展示与连接

下面的 TypeScript 与门户的显示规则一致。备注作为纯文本渲染。没有备注时展示服务器名和入站标识，连接时仍使用配置中的实际出站名。

```ts
type NodeInfo = {
  profile_id: string
  server_id: string
  server_name?: string
  inbound_tag?: string
  client_name?: string
  outbound_tag?: string | null
}

function nodeLabel(node: NodeInfo): string {
  const name = node.client_name?.trim()
  if (name) return node.outbound_tag || name
  return [node.server_name || node.server_id, node.inbound_tag].filter(Boolean).join(' · ')
}

function findOutbound(node: NodeInfo, config: { outbounds: { tag?: string }[] }) {
  if (!node.outbound_tag) return undefined
  return config.outbounds.find((outbound) => outbound.tag === node.outbound_tag)
}
```

- **重名**时服务端自动编号。上例选择 `hk-b` 应连接 `香港 · 日常 (2)`。与保留名 `proxy`、`direct` 或默认出站名冲突时也会编号。前台不要自行拼接或去掉后缀。
- **无备注**时，用户 `alice` 的出站名可能为 `hk1-tuic-alice`，界面可显示「香港一号 · tuic-in」。清空备注后也按此规则处理。
- **筛选下载**时，服务端先为当前用户分配名称，再按服务器或协议筛选。例如 `GET /api/v1/portal/config?server=hk1&protocols=hysteria2` 只导出上例的第二个节点，它仍叫 `香港 · 日常 (2)`。
- **推荐节点**按 `server_id === recommended_server` 找到已启用且 `status === "applied"` 的入站。若有多个匹配，门户取第一个。推荐字段可能缺省。
- **找不到出站**时，先确认当前下载的筛选范围包含该节点，再刷新节点列表和配置。仍无法匹配时提示用户重新选择，避免误连其他节点。是否可下载还要检查 `config_ready` 和 `config_blocked_reason`。

## 3. 改名后刷新

只改备注不会重新发布 Agent 配置，也不会轮换凭据或增加 `desired_revision`。前台刷新列表时应比较同一 `profile_id` 的 `client_name` 和 `outbound_tag`，包括从有值变为空的情况。重名编号也可能随其他入站改名而改变。

1. 直接下载的客户端按原查询参数重新请求 `GET /api/v1/portal/config`。有对应缓存时可携带 `If-None-Match`。收到 `200` 就更新本地配置，收到 `304` 则沿用缓存。再按保存的 `profile_id` 查出最新 `outbound_tag`。
2. 订阅内容发生变化时，旧链接可能返回 `403 forbidden`，提示「授权或配置已改变，请重新生成订阅」。用户确认后通过 `POST /api/v1/portal/config-link` 生成新链接并替换客户端订阅地址。生成新链接会使旧链接失效。
3. 用户接口返回 `401` 时恢复登录。下载返回 `409 conflict` 时重新读取就绪状态和授权范围。错误信息在 `error.code`、`error.message`，排查时可记录 `request_id`，不要记录完整配置或订阅地址。

## 4. 管理端写入（仅后台需要）

管理员也可直接从「用户管理 → 节点与配置导入 → 编辑」修改。前台展示无需管理员权限。

1. 使用管理员会话请求 `GET /api/v1/provision/servers/{server_id}/status`，读取字符串 `row_version` 和该服务器的 `profiles[]`。管理端的 `profiles[].id` 对应用户端的 `profile_id`。也可从 `GET /api/v1/provision/profiles` 返回的数组按 `server_id` 筛选已启用的入站。
2. 调用 `PUT /api/v1/provision/servers/{server_id}/profiles`，提交该服务器**全部已有入站**，最多 128 项。每项只提交下例中的字段，原样保留 `client_metadata`，不要回传 `profile_version`、`server_name` 等只读字段。
3. 写请求使用管理员 Cookie、匹配站点的 `Origin`、`X-Requested-With: sbm`、`Content-Type: application/json` 和 `Idempotency-Key`。每次新提交生成一个 UUID，同一请求超时重试复用原键。

以下请求体用于只有一个入站的服务器，假设本次仅修改备注。

```json
{
  "row_version": "3",
  "profiles": [
    {
      "id": "sg-a",
      "inbound_tag": "tuic-in",
      "protocol": "tuic",
      "ownership_generation": "gen1",
      "client_metadata": {
        "server": "sg1.example.com",
        "server_port": 443,
        "tls": { "enabled": true, "server_name": "sg1.example.com" }
      },
      "client_name": "新加坡 · 日常"
    }
  ]
}
```

`client_name` 只接受单行字符串，按 JavaScript `string.length` 在去除首尾空白前限制为 64，保存时去除首尾空白。已有入站省略该字段会保留原备注，新入站省略时默认留空。传 `""` 或全空白可清空，传 `null`、超长字符串或正文中含换行或控制字符会返回 `400 invalid_argument`。

只改备注时响应为 HTTP 202，示例如下。下次写入使用新的 `row_version`。如遇 `409 conflict`，重新读取服务器状态，核对版本和完整入站列表后再提交。

```json
{
  "operation_id": "fd94615d-0d83-4fab-91c8-ecf114280855",
  "status": "succeeded",
  "row_version": "4",
  "server_ids": []
}
```
