# NewIM Android SDK

Android API 23 及以上使用同一原生 SDK 和锁定的 SQLite。AAR 包含 `arm64-v8a` 和 `x86_64`，原生库按 16 KiB 装载页对齐。

## 构建

在 macOS 或 Linux 使用 JDK 17、Android SDK Platform 35、NDK `29.0.14206865` 和仓库指定的 Rust 工具链。设置 `ANDROID_HOME`，从仓库根目录运行以下命令。

```sh
rustup target add aarch64-linux-android x86_64-linux-android
make store-prepare
cargo fetch --locked
python3 -B sdk/android/check.py package
```

AAR 输出至 `sdk/android/build/outputs/aar/newim-android-release.aar`。Gradle 包装器验证固定版本的分发包，原生构建使用已下载并验证过的 SQLite 源码。构建脚本检查 AAR 中两种架构、JNI 入口、SQLite 源码标识和实际 ELF 装载对齐。
Android SDK 版本由 `gradle.properties` 的 `newimSdkVersion` 声明。验包核对
`classes.jar` 中的 `META-INF/newim-android-sdk.properties`。

## 模拟器验收

在专用 Android 模拟器上运行 `python3 -B sdk/android/check.py lifecycle`。测试使用系统前后台、Doze 和默认网络断开恢复，并通过 Java 与 Kotlin 验证共享存储重开和账号隔离。连接多个模拟器时用 `ANDROID_SERIAL` 指定测试设备。

## 会话

Java 与 Kotlin 使用同一个 `NewIMSession`。使用应用环境、HTTPS 网关源地址、账号、凭据提供器和事件监听器打开会话。打开会访问应用私有存储，凭据提供器在后台执行，监听器在 Android 主线程收到事件。关闭后账号存储可以重开。

`send` 的 Future 表示发送操作在本地完成，`send_ack` 事件表示服务端持久化回执已提交。消息和会话列表来自 SDK 的本地存储。可用 `NewIMException.getStatus()` 读取稳定的失败状态。

直接分发 AAR 时同时声明构建文件中的 AndroidX Lifecycle、OkHttp 与 Netty 运行时依赖。构建应用 APK 时合并 Netty 的 `META-INF/io.netty.versions.properties` 并排除旧的 `META-INF/INDEX.LIST`，示例配置见本模块的 Gradle 构建文件。

`python3 -B sdk/android/check.py interop` 运行 Java 和 Kotlin 使用方。
`python3 -B sdk/android/check.py push` 验证版本记录、退订持久化、通知标记、连续注销重试和已拒绝凭据的停用。
`python3 -B sdk/android/check.py gateway` 在专用模拟器上验证 TLS/WSS、发送回执、实时接收、断线补拉、凭据恢复和 FCM 版本登记。该命令使用 Docker 中的锁定 PostgreSQL 测试镜像和独立测试卷，并重启测试应用验证退订。
网关联调把临时程序复制到本轮容器后回收宿主副本，运行记录保存在 `build/android-gateway/`。

## FCM

应用配置 Firebase 项目和系统通知权限。登录后把 Firebase 当前令牌传给 `setFcmToken`，并把 `FirebaseMessagingService.onNewToken` 的更新交给当前账号会话。前台回调可通过 `NewIMNotifications.syncMarker(data)` 读取同步标记。系统托盘打开应用时，从启动 Activity 的 Intent 读取同一标记，再调用 `syncFromNotification`。 [Firebase Android 接入](https://firebase.google.com/docs/cloud-messaging/android/get-started) · [通知接收](https://firebase.google.com/docs/cloud-messaging/android/receive-messages)

`disableFcmRegistration` 保存本地退订，`push_unregistered` 表示网关确认了原版本注销。如果凭据已失效或登记回执丢失，SDK 用 `push_cleanup_unconfirmed` 报告仍待确认。退订状态在重启后继续生效，迟到的 Firebase 令牌回调不会重新登记。用户再次同意收取通知时，由应用调用 `enableFcmRegistration`。关闭会话会停止网络操作。如需观察服务端注销结果，请在关闭前等待注销事件。

宿主监测到系统通知权限变化时可调用 `setFcmNotificationPermission`。关闭系统权限会移除当前登记并丢弃旧令牌，恢复时由宿主重新读取令牌。账号内的退订偏好独立保存。

`logout` 尝试用原登记所属的凭据清理，并保留账号推送偏好。重新登录并打开新会话或
显式调用 `resume` 恢复现有会话后，由宿主读取并提交当前令牌。
`logoutAndWaitForPushCleanup` 最多等待 12 秒，退订已确认或没有待清理登记时返回
`true`。同轮退订仍在处理时，重复等待使用首个等待的期限和结果。

供应商验收在连接测试 FCM 项目的实体 Android 上完成。将应用切到后台，由另一账号发出消息，确认系统通知到达。点击后核对当前账号会话从服务端同步到该消息。记录应用版本与收取、点击结果，避免记录令牌和凭据。
