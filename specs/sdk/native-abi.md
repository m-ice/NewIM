# 原生 SDK C ABI

在自己的串行 SDK 工作线程调用 [newim_native.h](../../sdk/native/include/newim_native.h)。
先核对 `newim_native_abi_version()`。路径与账号为 UTF-8 字节序列。存储根路径须为
绝对路径，按账号分配独占目录，并遵守 SQLite 适配器的权限和符号链接约束。

输入和输出缓冲区在调用期间由宿主持有。传入长度在允许范围内时，对应内存必须可读或可写。
输出长度和句柄使用对齐的独立存储，宿主不得让它们与其他缓冲区重叠。事件以实际长度返回，
末尾无额外终止字节。每个事件最多 1 MiB。

| 入口 | 契约 |
| --- | --- |
| `newim_native_open` | 打开账号存储，返回非零句柄。失败时将有效的输出句柄置零。 |
| `newim_native_submit` | 处理一条 UTF-8 JSON 事件。有待提取输出或同句柄正在处理调用时返回忙，宿主提取或等待后可重试。 |
| `newim_native_next` | 按序取出一个动作或通知。空输出指针与零容量可查询大小。容量不足时保留队首并返回所需字节数。无事件时长度为零。 |
| `newim_native_close` | 释放账号实例及队列，停止向旧句柄提交完成。与同句柄的调用重叠时可返回忙，宿主在调用完成后重试。旧句柄返回已关闭。 |

状态码按 C 头文件解释。调用成功后，宿主提取当前输出至 `NEWIM_NATIVE_NO_EVENT`。
返回其他错误状态时也可提取此前已发出的输出。提交与提取都在宿主 SDK 工作线程执行。

## 输入事件

事件包装为 `{"nowMs":1710000000000,"random":123,"event":{"type":"network_available"}}`。
`nowMs`、`expiresAtMs` 和重试位点使用同一跨进程时间基准，单位为毫秒。
宿主向同一实例提交的时间要非递减，并在定时唤醒和传输异常时提供新的随机数。

| `event.type` | 附加字段和处理 |
| --- | --- |
| `network_available`、`network_changed`、`network_lost`、`tick`、`resume`、`logout` | 无。宿主定时器和系统网络回调共同驱动 SDK。 |
| `select_conversation`、`refresh_directory` | 选择操作的 `conversationId` 可为字符串或 null。刷新沿用当前选择。 |
| `credentials` | `operation`、`account`、`expiresAtMs`、`verified`。由宿主为指定账号验证当前会话。Bearer 由宿主持有。 |
| `credentials_rejected` | `operation` 为当前已接受的凭据动作标识。宿主收到同一凭据的已验证辅助请求 401 后设置 `verified`。SDK 使当前授权失效，持久推进鉴权世代，再按连接状态重新获取凭据。协议错误关闭后由宿主通过 `resume` 恢复。 |
| `http` | `operation`、`status`、`verified`、`body`。正文是原始 UTF-8 文本字符串。`traceId` 可选，只接收来自同一已验证响应的单值诊断头。 |
| `socket_opened`、`socket_subscribed` | 均含 `operation`。打开完成还包含 `verified` 与实际 `subprotocol`。 |
| `frame`、`socket_closed` | 均含当前套接字 `operation`。帧包含 `body` 文本。关闭包含 `code` 与 `reason`，由共享协议分类。 |
| `transport_failed` | `operation` 和 `reason`，后者使用 `temporary`、`unauthorized`、`revoked`、`expired`、`device_limit`、`conversation_forbidden` 或 `protocol`。 |
| `queue_send` | `body` 为当前协议的发送帧文本。先提交待发意图，再返回网络动作。 |
| `resume_send`、`dismiss_send` | `clientId` 表示已持久化意图。继续鉴权恢复或移除终态项使用 SDK 出站队列规则。 |
| `list_conversations`、`list_messages`、`list_pending` | `limit` 是页大小，`after` 是上一页返回的可选位点。`list_conversations` 可设 `pinnedFirst: true`。`list_messages` 还需要 `conversationId`。 |
| `get_conversation_settings` | `requestId` 和 `conversationId`。读取服务端当前账号自己的会话设置。 |
| `update_conversation_settings` | 同样包含 `requestId` 和 `conversationId`，另有十进制字符串 `expectedVersion`。至少给出一个 `pinned`、`muted` 或 `draft`。`draft` 为空字符串表示清空，最长 4096 UTF-8 字节。 |
| `friend_request` | `requestId` 关联本次调用。`request` 携带好友操作与其参数。 |
| `sync_friends` | `requestId`、可选 `limit`（1 至 10）、可选 `refresh`。读取并提交一页好友同步。设 `refresh: true` 重新读取快照，后续续页省略该字段。 |
| `list_cached_friends` | `requestId`、`collection`（`friends`、`incoming` 或 `outgoing`）、`limit`（1 至 10）。续页从上一页 `next` 取 `afterId`，读取申请时还取 `afterRequestId`。 |
| `notification`、`take_metrics` | 通知携带 `marker`，平台收到的 `newim: sync` 触发常规刷新。指标按显式调用输出。 |

`operation` 是 SDK 发出的十进制字符串，宿主需原样关联完成信息。WebSocket 订阅、消息帧
和关闭使用同一个连接动作标识。SDK 拒绝失效连接的回调。经过 TLS 验证且与未确认发送匹配的
权威回执，在同一鉴权世代重连后仍可提交。同一发送收到已验证的鉴权拒绝时，
SDK 立即停止本地读取和发送，待 SQLite 提交新的鉴权世代后再请求凭据。
如果 SQLite 暂时不可用，宿主继续提交 `tick` 和网络状态。此时仍可提交 `logout`，
待 SQLite 恢复后完成注销。

设置请求使用调用方提供的非零规范十进制 `requestId`。同一实例一次只执行一个设置请求，
会话须已就绪。宿主用现有的当前会话授权执行对应的同源 `GET` 或 `PATCH`。`GET` 动作
的正文为空字符串，宿主省略请求体。只允许向
`/api/v1/conversations/{conversationId}/settings` 使用这两种新增动作。

## 输出事件

`credentials_required`、`http`、`open_socket` 和 `subscribe` 发起宿主动作。
HTTP 动作给出请求方法、相对路径和原始正文字符串。WS 动作给出相对路径、子协议或订阅正文。
宿主从其实际认证连接交回结果。收到 `cancel` 时，按原动作标识停止对应工作。
`metrics` 由宿主尽力发送，无需交回完成。

`ready` 表示当前会话的目录及订阅恢复条件已满足。`directory_changed` 与
`messages_changed` 对应已提交的本地结果。用相应的列表入口取得 SQLite 视图。
`conversations`、`messages` 与 `pending` 包含 `items` 和可选的 `next`。
会话列表的 `limit` 是条数上限。为使事件不超过 1 MiB，SDK 可以提前结束一页，
不会截断单条草稿。即使返回的条数小于 `limit`，也须依据 `next` 判断是否还有下一页。
会话列表默认按会话标识分页。使用 `pinnedFirst: true` 时，先分页读取置顶会话，
再读取普通会话，两组内均按会话标识排列。后续请求须使用同一排序方式并原样传入
`next`。收到 `directory_changed` 后，从首屏开始重新读取。
序号、游标中的持久版本，以及未读计数使用十进制字符串。消息和待发项的 `payload` 保留原始
文本，正文不可用时返回 null。

`send_queued` 表示本地意图已持久化，`send_ack` 表示权威回执已和本地意图一并提交。
`send_wait` 提供下一尝试时间，`send_failed` 提供固定失败码。宿主使用 `tick` 驱动到期工作。
关闭或重启能保留已持久化的待发项。重新打开会读取 SQLite 已提交的操作编号与消息位点。

`conversation_settings` 与 `conversation_settings_failed` 原样回传 `requestId`
及 `conversationId`。成功事件的 `settings` 含 `version`、`pinned`、`muted`、
`draft`、`clearThroughSeq` 和 `deleted`。写入成功后 SDK 发起目录刷新，调用方从后续已提交
的目录读取设置。失败事件包含 `code`。版本不匹配返回 `SYNC_ACCOUNT_STATE_CONFLICT`，
更新结果无法确认时返回 `SYNC_SETTINGS_UNCONFIRMED`。遇到二者时先读取当前服务端设置，
再根据版本和本地修改决定下一次写入。
写设置收到已验证的 401 时恢复鉴权并返回 `SYNC_SETTINGS_UNCONFIRMED`，因为
服务端可能已提交更新。读取设置收到已验证的 401 时返回 `AUTH_INVALID_TOKEN`，
宿主可将完成事件的 `body` 设为空字符串。

## 好友请求

`friend_request` 的外层 `requestId` 是至多 128 字节的字母、数字、下划线或短横线字符串。
内层 `request` 采用 [好友 TLS 接口](../friend/relationships.md) 的字段。申请操作内的
`requestId` 是服务端幂等标识。SDK 会话就绪后可以提交一次好友请求，上一请求完成后再提交
下一次。列表和变更页的 `limit` 为 1 至 10，缺省为 10。

| `request.operation` | 参数 | `result` 字段 |
| --- | --- | --- |
| `apply` | `requestId`、`peerId`、可选 `message` | `application` |
| `respond` | `applicantId`、`requestId`、`decision` | `application` |
| `list_applications` | `direction`、可选的双游标 `afterApplicantId` 和 `afterRequestId`、可选 `limit` | `page` |
| `list` | 可选 `afterPeerId`、`excludeBlocked`、`limit` | `page` |
| `remark` | `peerId`、`remark` | `friend` |
| `remove` | `peerId` | `removed` |
| `changes` | `afterRevision`、可选 `limit` | `page` |

`friend_result` 返回外层 `requestId`、`operation` 和 `result`。`friend_failed`
回送相同标识和稳定错误 `code`。写入遇到中断或响应无法确认时返回
`FRIEND_WRITE_UNCONFIRMED`，调用方按原申请标识或增量页对账后决定重试。失败的读取
可返回 `FRIEND_UNAVAILABLE`。换账号或退出后重新建立好友视图。应用页成功提交后才记录
最后一项已处理修订，续读使用该值，保留十进制字符串。

`friends_synced` 返回 `requestId`、已发布的 `revision` 和 `hasMore`。
未发布任何视图时，修订为 null。设 `hasMore` 时请继续调用同步，直到读完。
`cached_friends` 返回 `requestId`、`collection`、`revision`、`items` 和
可空的 `next`。下一页位点包含 `id`，申请页还包含 `requestId`。如果多页读取
期间发布修订发生变化，从新修订的首页重新读取。

快照未发布、页面校验失败或本地写入失败时，仍返回前一份已提交的视图。
同步失败沿用 `friend_failed`，其 `operation` 为 `sync`，本地无法提交时
`code` 为 `FRIEND_CACHE_UNAVAILABLE`。重开同一账号会话后按已发布修订接续。
