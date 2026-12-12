# Android 原生适配

Android API 23 及以上通过 JNI 使用共享原生 C ABI。SDK 保留账户目录独占、SQLite 版本核验、
发送持久化和断线恢复语义。AAR 提供 arm64-v8a 和 x86_64，使用同一 SQLite 源码锁，
链接后的 ELF 装载段按 16 KiB 对齐。

Android 负责系统网络、前后台、Doze 和 FCM 回调。前后台复用 AndroidX Lifecycle 的
进程状态，以避免转屏和 Activity 切换断开会话。固定 `lifecycle-process:2.9.4`，
由 AndroidX 按 Apache 2.0 发布，仅引入进程生命周期及其基础依赖。
默认网络和 Doze 使用系统回调。应用持有登录凭据，系统 TLS 验证网关，
JNI 仅传递有界 UTF-8 数据和 C ABI 结果。推送只提示进入既有会话同步，
令牌及注销仍使用服务端的版本绑定。

自动验收包括 AAR、JNI 与 Java/Kotlin 使用方、模拟器状态变化、真实网关及推送登记。
实体 Android 设备的 FCM 送达和点击单列在同一任务的人工验收。

HTTP 复用 OkHttp 4.12.1 的系统 TLS 和连接池，关闭重定向与连接故障重试，由 SDK 决定重试和恢复。
同一 HTTP 调用仍可能按服务端响应重发，传输层保留这一信息供推送登记判断结果。
WSS 使用 Netty 4.1.141.Final 的 HTTP Upgrade、帧解码与聚合，限制握手、单帧和分片累计大小。
WSS 使用 Android 的 TLS 引擎和证书信任，在校验主机名后才发送握手请求。
两个库均按 Apache 2.0 发布，通过 Maven 依赖管理。只引入 Netty 的 HTTP 编解码模块及其传递依赖。

FCM 项目、通知权限和 Firebase 回调由宿主应用配置。SDK 处理已登录账号的令牌登记、轮换和退订，
并将通知中的固定同步标记转交共享 SDK。SDK 以账号存储锁保护退订记录，只保存版本、凭据摘要和
待确认状态。收到已验证的版本注销响应才报告注销完成。关闭推送后，未完成的令牌登记停止由 SDK
重试。若首次请求直接收到网关限流拒绝，SDK 可继续注销此前已确认的版本。已有请求结果未确认时，
SDK 保留待确认状态。
已经确认的登记结果在本地保存失败后重试写盘，避免再次发送登记请求。

宿主可用 `setFcmNotificationPermission` 将系统通知授权同步给当前会话。关闭系统授权时，
SDK 丢弃缓存令牌并按版本清理已登记的推送。宿主在重新授权后传入新读取的令牌。
`enableFcmRegistration` 和 `disableFcmRegistration` 继续管理已持久化的账号偏好，
系统授权变更不会改写该偏好。每次打开会话后，宿主重新同步当前系统权限。
普通登出发起原会话的登记清理，保留账号偏好供下次登录使用。
