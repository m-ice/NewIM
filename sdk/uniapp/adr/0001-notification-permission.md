# uni-app 系统通知权限

日期为 2026-11-29。

增加 `invokeSession(session, "setPushNotificationPermission", json, result)`。
JSON 对象的 `allowed` 字段必须为布尔值。Android、iOS 和鸿蒙把系统权限转交给
各自原生 SDK，沿用现有结果码。H5 返回 `unsupported_method`。

宿主打开会话后先同步系统通知权限，再提供令牌。重新进入前台时，宿主重新查询权限。
授权恢复后由宿主重新获取令牌。账号退订和重新订阅仍使用原有操作。
接线沿用现有会话句柄、命令队列和回调契约。
