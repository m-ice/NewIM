# 鸿蒙系统通知授权

日期为 2026-11-29。

账号离线通知偏好由 `setPushEnabled` 持久化。宿主通过新增的
`setPushNotificationPermission(allowed)` 同步当前系统授权。系统授权属于宿主运行状态。
现有调用方保持原行为，使用该入口的宿主在每次新建会话时先同步授权，再转交令牌。
参考应用在页面加载完成后申请授权，在回到前台时重新检查，并在获准后监听 Push Kit 令牌。
参考应用在转交令牌和 Worker 复用缓存时重查当前授权。查询失败会清空宿主待转交缓存，等待重新查询。
令牌回调发现系统授权已撤销时立即结束该轮监听，授权恢复后重新监听并读取令牌。

撤销系统授权时，SDK 清空内存令牌，停止重试未完成的登记，并按已确认版本发起注销。
登记结果未确认时发出 `push_cleanup_unconfirmed`。恢复授权后由宿主转交新读取的令牌，
登记继续受账号的离线通知偏好约束。存储格式和网关协议保持兼容。

[通知授权接口](https://developer.huawei.com/consumer/en/doc/harmonyos-references/js-apis-notificationmanager/)
· [Push Kit 接入指南](https://developer.huawei.com/consumer/en/doc/HarmonyOS-Guides/push-gettingstart/)
