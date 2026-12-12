# NewIM iOS SDK

SwiftPM 模块 `NewIMIOS` 要求 iOS 16 或以上。消息状态使用共享原生 SDK，与 Swift 系统适配层共用同一 C ABI。

## 构建

在仓库根目录运行。源码准备和 Rust 目标安装需要网络，其余编译使用锁定依赖。

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
make store-prepare
python3 -B sdk/ios/build_native.py
```

在 Xcode 中把 `sdk/ios` 加为本地 Swift Package。打包产物在
`sdk/ios/Artifacts/NewIMNative.xcframework`。设备包和模拟器包分别使用对应的 Apple SDK，
并使用仓库锁定及核验的 SQLite 源码。
`Info.plist` 的 `NewIMNativeSDKVersion` 记录 Cargo 锁文件中的原生 SDK 版本。

```sh
python3 -B sdk/ios/check.py package
python3 -B sdk/ios/check.py lifecycle
python3 -B sdk/ios/check.py push
python3 -B sdk/ios/check.py gateway
python3 -B sdk/ios/check.py audio
```

模拟器检查使用 Xcode 已安装的 iPhone 运行时，创建并清理自己的测试实例。网关联调用独占的本机 PostgreSQL 测试容器和临时根证书，要求已准备仓库锁定的数据库镜像。
默认使用有可用 iPhone 设备类型的最新运行时。可通过 `NEWIM_IOS_SIMULATOR_RUNTIME` 指定
`xcrun simctl list runtimes` 列出的完整标识，例如 `com.apple.CoreSimulator.SimRuntime.iOS-26-0`。
网关联调包含通知同步标记的回归。标记触发会话目录刷新，进入会话后可读取已补齐的消息。

## 接入

提供私有的应用存储目录，并创建 `NewIMSession`。应用登录系统提供 Bearer
及有效期。SDK 按 HTTPS 来源和账号划分独占存储，再用 HTTPS 获取当前用户资料并校验账号。使用 `NewIMDeviceLifecycle` 的
事件流驱动应用前后台和网络切换。应用读取会话的 `events`，也可请求已提交的目录、
消息及待发列表。

应用需要 Push Notifications entitlement，并负责合并自己的 AppDelegate 和通知中心回调。
打开会话及回到前台时，用 `setAPNsNotificationPermission` 同步系统通知授权。
获准后注册系统通知，把 APNs 回调的 `Data` 交给 `setAPNsDeviceToken`。系统撤权会清除缓存令牌，
恢复授权后由宿主重新获取令牌。SDK 使用已验证会话登记设备令牌，保存服务端版本。
关闭账号的 IM 推送时调用 `removeAPNsDeviceToken`。SDK 在同一账号目录保留关闭状态，
恢复时显式调用 `enableAPNsRegistration`。
登记记录损坏时按推送已关闭处理。该账号需要显式恢复登记。
收到通知点击时，从 `NewIMNotifications.syncMarker` 取得标记并交给
`syncFromNotification`。应用可以观察 `push_registered` 与 `push_unregistered` 了解服务端结果。
登记未确认或缺少登记所属凭据时，SDK 发出 `push_cleanup_unconfirmed`，宿主可通过账号服务撤销旧会话。

`logout` 先关闭当前 SDK 会话授权，并尝试用退出前的凭据删除原 APNs 登记。
`logoutAndWaitForPushCleanup` 最多等待 12 秒，退订已确认或没有待清理登记时返回
`true`。同轮退订仍在处理时，重复等待使用首个等待的期限和结果。
重新登录可打开新会话或显式调用 `resume`。宿主重新提交当前系统令牌，
SDK 按当前系统权限和已保存的账号偏好登记。
服务端会话撤销由应用登录系统处理。关闭 SDK 时，等待 `close` 完成后释放实例与生命周期对象。
