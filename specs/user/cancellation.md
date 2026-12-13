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
