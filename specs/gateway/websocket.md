# 实时消息网关

连接使用直接 TLS 上的 `GET /api/v1/gateway`。握手需要单个 `Authorization: Bearer <token>` 头、`Sec-WebSocket-Protocol: newim.v1` 以及 RFC 6455 标准升级头。请求路径精确匹配，握手拒绝请求体、查询串及 Origin 头。客户端每次连接使用新 WebSocket 随机值。

握手失败使用 HTTP 状态码。

| 状态 | 含义 |
| --- | --- |
| 400 | 握手格式有误 |
| 401 | 缺少有效会话令牌 |
| 404 | 路径不存在 |
| 405 | 方法不受支持 |
| 409 | 已经使用过该令牌与握手随机值的组合 |
| 429 | 地址或设备超出本进程每分钟握手次数 |
| 503 | 容量暂满、服务正在排空或暂不可用 |

升级后客户端发送一条 UTF-8 JSON 文本消息。

```json
{"conversationId":"conv_123","afterSeq":"0"}
```

两个字段均必需。会话标识沿用消息协议标识格式。序号采用无前导零的十进制字符串，取值范围为 0 至 9223372036854775807。首次读取使用 `"0"`，后续重连使用客户端已持久化的游标。投递使用 [现有服务端消息帧](../protocol/send-ack.md) 的 `message` 分支。客户端须处理 WebSocket Ping 和 Close 帧。首次合法订阅和成功的心跳更新设备最近活跃时间。

服务器按成员授权范围读取。对 [小群](../group/membership.md)，游标早于授权起点时，从起点的下一条开始投递。离开后，投递截止到该成员记录中的最后授权序号，客户端可根据群变更关闭实时订阅。客户端可通过群成员状态取得历史起点和离开时的上限。

| 关闭状态 | 原因 | 客户端处理 |
| --- | --- | --- |
| 1001 | `server_draining` | 退避后携带游标重连 |
| 1008 | `session_revoked` / `device_limit` | 重新登录 |
| 1008 | `conversation_forbidden` | 停止订阅 |
| 1008 | `invalid_subscription` / `subscription_timeout` | 检查首帧内容及发送时机 |
| 1011 | `temporarily_unavailable` | 退避后携带游标重连 |

接收的订阅消息上限为 1024 字节，超过上限可收到 1009。慢连接、心跳超时或网络中断可能直接关闭传输。客户端仍从本地持久化游标恢复。

账号执行改密、退出全部设备或封禁后的 [会话撤销](../auth/account-revocation.md) 沿用 `session_revoked`，网关在会话复核时关闭连接。

## 浏览器同源接入

浏览器入口默认关闭。上线时设置 `NEWIM_GATEWAY_BROWSER=1`，并填写
`NEWIM_GATEWAY_BROWSER_ORIGIN` 和 `NEWIM_GATEWAY_BROWSER_KEY_FILE`。
Origin 使用 HTTPS 的标准序列形式，无路径或查询串。网关要求 `Host` 和单个
`Origin` 与配置一致。同源反向代理需保留公开 Host，并通过 TLS 转发到网关。

1. 页面向同源 `POST /api/v1/browser/gateway-grant` 提交原会话 Bearer。请求不含正文
   或查询串。服务端验证会话与设备准入，返回 `201`、包含 `path` 的 JSON 和
   `Set-Cookie`。
2. 页面使用返回路径和 `newim.v1` 子协议打开同源 WebSocket。浏览器自动附带
   Secure、HttpOnly、SameSite=Strict 的 host-only Cookie，路径只覆盖本次升级。
3. 网关在会话锁内消费凭据，重新核实会话和临时凭据有效期。临时凭据最长 30 秒，
   且在原会话令牌到期前失效。签发和消费使用 PostgreSQL 时钟。凭据缺失、到期
   或会话已撤销返回 `401`；
   同一签发凭据再次消费返回 `409`。签发独立计数，沿用现有 IP 与设备次数配置。
   浏览器与原生升级共用 IP 和设备握手限额，连接计入同一网关的连接总上限。
   重连需申请新的凭据，并从已持久化游标继续订阅。

密钥文件是仅属主可读的 32 字节专用密钥，使用绝对路径。各网关实例使用同一套密钥。
按原 Bearer 的敏感级别保护密钥。共用同一签发密钥的实例应在累计签发 `2^32` 次前完成轮换。
轮换时先让所有实例通过 `NEWIM_GATEWAY_BROWSER_PREVIOUS_KEY_FILE` 接受新密钥，
再切换签发密钥并暂留旧密钥。最后一次旧密钥签发的有效期结束后移除旧密钥。
代理和日志不记录 Bearer、Cookie 或完整的浏览器升级路径。
