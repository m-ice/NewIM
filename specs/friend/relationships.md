# 好友申请与关系接口

以下请求使用 TLS 和会话 Bearer。成功响应包含 `version: 1`，错误码位于 `error.code`。各入口均使用 POST 和 JSON。

| 路径 | 参数 | 结果 |
| --- | --- | --- |
| `/api/v1/friends/applications` | `requestId`、`peerId`，可选 `message` | 返回申请，同一标识可重试 |
| `/api/v1/friends/applications/respond` | `applicantId`、`requestId`、`decision` | 收件方用 `accept` 或 `reject` 响应 |
| `/api/v1/friends/applications/list` | `direction`、可选 `afterApplicantId`、`afterRequestId` 和 `limit` | 查询 `incoming` 或 `outgoing` 申请 |
| `/api/v1/friends/list` | 可选 `afterPeerId`、`limit` 和 `excludeBlocked` | 查询当前账号拥有的好友与备注 |
| `/api/v1/friends/remark` | `peerId`、`remark` | 修改当前账号的备注，空字符串清空 |
| `/api/v1/friends/remove` | `peerId` | 删除当前账号的一条好友记录，可重试 |
| `/api/v1/friends/changes` | `afterRevision`、可选 `limit` | 读取当前账号已提交的申请、好友更新和删除事件 |

标识沿用现有账号标识格式。备注和申请留言最长 512 个 UTF-8 字节。列表按账号标识和申请标识排序，页大小默认 50，上限 100。变更修订采用非负十进制字符串，首次查询使用 `"0"`。每页返回当前修订及是否还有下一页。客户端在本地提交变更后保存已处理的修订。

接受申请将状态更新为 `accepted`，成立双方各自的好友记录。拒绝更新为 `rejected`。已响应的申请保留原结果。申请的发起者及收件方可读取申请信息，处理权限属于收件方。好友备注和单向删除事件只供所属账号读取。

请求体上限为 16 KiB。已有待处理申请返回 `FRIEND_APPLICATION_PENDING`，申请标识对应的内容或处理结果冲突时返回 `FRIEND_APPLICATION_CONFLICT`。分页使用上一页尾部的标识继续，申请列表须一并传两个游标字段。初次本地同步使用未筛选的完整好友列表，再根据账号修订消费变更。

## 注销账号的私人备注

申请注销后，原会话失效。修改备注时，写入事务重新核验原会话、令牌、设备准入和注销状态。即使注销申请已撤销，旧会话的在途请求仍返回 HTTP 401 和 `AUTH_INVALID_TOKEN`，不会生成修订。重新登录可继续修改。好友服务账号需要读取注销状态和设备，能锁定会话和令牌，兼容旧库时需能核对迁移版本。

注销到期且无保留要求时，清空备注所有者的当前备注和本人历史好友更新里的备注副本。此时所有者已无法登录，原修订序号不变。其他账号的备注、申请留言和处理结果不变。

## 注销后的好友资料同步

处置完成后，历史 `friend_upserted` 中该好友的 `nickname`、`faceUrl` 和 `ex` 为空字符串，原修订号及 `userId` 保持不变。仍持有该好友的账号在资料或快照清理后收到一条新的 `friend_upserted`，其中含当前备注和空资料。客户端按新修订覆盖本地资料，空字符串表示清除。已单向删除该好友的账号不会收到恢复关系的事件。
