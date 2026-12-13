# 账号注销接口

内部应用完成身份核验后，沿用会话签发凭据向回环地址发送 `POST /api/v1/internal/users/cancellation`。启用需要 `NEWIM_USER_CANCELLATION=1`、设备准入和签发配置。普通会话令牌无权调用。请求使用 `application/json`，只接受三个字符串字段。

```json
{"action":"apply","userId":"user_1","requestId":"request_1"}
```

- `apply` 申请。重试使用原请求号。存在未撤销申请时换号申请返回 409。
- `status` 查询指定申请。
- `withdraw` 撤销指定申请。撤销成功后重试返回已撤销。新申请须换号。

成功返回版本、状态和 UTC 时间。状态为 `pending`、`withdrawn` 或 `expired`。从申请时刻起满 720 小时即为到期。到期状态仅表示已过撤销期，数据清理由单独的处置流程确认。

```json
{"version":1,"state":"pending","requestedAt":"2026-01-01T10:00:00Z","deadline":"2026-01-31T10:00:00Z"}
```

账号或该账号下的申请不存在返回 404。群主尚未转让或解散活跃群时返回 409 和 `USER_GROUP_OWNER`，重复申请冲突返回 `USER_CANCELLATION_PENDING`，到期撤销返回 `USER_CANCELLATION_EXPIRED`。存储不可用返回 503，可用原请求号重试。

## 部署侧数据保留

迁移 025 提供部署管理侧维护的两张策略表。普通客户端、业务应用和登录接口均不能传入期限或保留豁免。

| im_retention_rules.category | 保留对象 |
| --- | --- |
| message | 消息 |
| media | 媒体 |
| recall_audit | 撤回审计 |
| report_evidence | 举报证据 |

每类最多一条规则，`retention_seconds` 是正整数，精度为秒。缺少规则时禁止自动清除该类副本。没有预置清理期限。期限只用于判断可删副本，已经送达的共享内容继续保留并按注销规则匿名化。

`im_retention_holds` 以账号和保留编号区分多项要求。类别可以是表中任一项，或用 `all` 表示该账号所有数据。解除一项不会解除其余要求。处置前必须读取有效的保留状态，存储异常时停止。私有处置回执仅含账号、申请编号和执行时间。
