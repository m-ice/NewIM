# NewIM HarmonyOS SDK

`@newim/harmony` 使用共享 Rust SDK 和 SQLite。调用原生入口的 Worker 持有账号目录，
按顺序提交核心事件和取出结果。账号目录位于应用的私有存储内，同一实例关闭前不可由
另一实例重复打开。首次打开时 SDK 创建权限为 0700 的账号目录。业务状态及消息处理遵循
[共享 SDK ABI](../../specs/sdk/native-abi.md)。

## 构建

本机使用 DevEco Studio 自带的 HarmonyOS SDK 6.1.0.105（API 23）、Hvigor 6.23.5 和
OHPM 6.1.1.830。安装在其他位置时，`NEWIM_DEVECO_HOME` 指向对应的工具目录
（macOS 上为 `DevEco-Studio.app/Contents`）。
会话运行要求 HarmonyOS API 23，应用声明 `ohos.permission.INTERNET` 和
`ohos.permission.GET_NETWORK_INFO`。

```sh
rustup target add aarch64-unknown-linux-ohos
make store-prepare store-engine
cargo fetch --locked --manifest-path sdk/harmony/transport/Cargo.toml
python3 -B sdk/harmony/check.py package
python3 -B sdk/harmony/check.py contract
```

产物在 `target/newim-harmony/dist`。参考 HAP 从生成的 `newim.har` 安装 OHPM 依赖，
在独立 Worker 调用包的公开入口。打包检查核对两个归档中的 ARM64 原生库和 SQLite 版本，
并确认 HAR 的 ArkTS 声明和字节码可供参考应用编译。参考 HAP 为本地调试版。安装到真机
前需要使用该设备可用的签名。宿主契约另通过真实 TLS 网关和 PostgreSQL 验证共享 SDK。

实时连接在专用工作线程执行，使用锁定的 Tungstenite 和 Rustls。WSS 根据会话使用的
HTTPS origin 连接固定网关路径，使用宿主提供的受信 PEM。应用级同步、鉴权代次和重试
仍由共享 SDK 处理。HAR 和参考 HAP 的 `newim-licenses` 资源保留锁定依赖的原始许可文本。

## 会话

在应用 Worker 中调用 `openNewIMSession(options, listener)`。选项包含 `account`、
`storageRoot`、`httpsOrigin`、`trustedCaPath` 和异步 `credentials(request)`。
凭据由应用服务提供，包含 `bearer` 和毫秒时间戳 `expiresAtMs`。SDK 向同源网关
核验当前账号。信任锚放在应用可读的私有 PEM 文件。开启会话后保持该文件和账号目录归属稳定。

`send(frame)` 提交现有 v1 发送帧。`send_queued` 表示待发已落库，`send_ack`
对应共享核心确认提交的服务端回执。会话、消息和待发列表从共享核心读取，以各事件
`json` 中的 `next` 作为分页游标。进入前台调用 `resume()`，打开同步通知时调用
`syncFromNotification('sync')`，账号退出时调用 `logout()`。结束 Worker 前调用
`close()`，释放 HTTP、WSS、网络监听和 SQLite。
系统暂时无法注册默认网络监听时，SDK 会间隔重试并重新查询默认网络。
已注册监听后，默认网络查询遇到暂时性系统错误也会重试，期间保留上一次确认的网络状态。

用 `getConversationSettings(requestId, conversationId)` 读取当前账号的设置。
`updateConversationSettings(requestId, conversationId, expectedVersion, patch)` 按读取的
版本更新草稿、置顶或免打扰。草稿可传空字符串清理。调用方为每次操作提供十进制字符串
`requestId`，通过 `conversation_settings` 或 `conversation_settings_failed` 匹配结果。
写入成功后从 `listConversations` 读取同步提交的快照。
`listConversations(limit, after, true)` 优先读取置顶会话。首屏省略 `after`，续页
沿用相同的排序选项和上一页的 `next`。收到 `directory_changed` 后从首屏重新读取。

调试参考应用可使用私有文件 `newim-reference-session.json` 和 `newim-reference-ca.pem`
连接测试网关。JSON 包含 `account`、`origin`、测试 `bearer`、`expiresAtMs`
及可选 `conversationId`。由联调环境提供这两个文件，生产应用自行接入凭据服务。

## Push Kit

宿主开启 `NewIMSessionOptions.pushKit` 后，在 UIAbility 启动时调用
`watchPushKitToken(ability, receive, unavailable)`，将回调中的安装令牌转交
给当前账号 Worker 的 `setPushToken(token)`。关闭 Ability 时调用返回的函数
退出监听。令牌轮换使用同一入口。能力配置、安装令牌和通知授权由宿主管理。
订阅遇到 Push Kit 的系统内部错误时，初次令牌读取继续执行，监听每两秒重试。
恢复监听后重新读取当前令牌，补齐未监听期间的轮换。临时读取失败会重试，较新的轮换事件会使旧读取结果失效。
退出监听会取消待执行的重试。
读取系统授权后，先调用 `setPushNotificationPermission(allowed)`，获准后再转交令牌。
取消授权会清空内存令牌并清理已确认的登记。恢复授权时重新读取令牌。
登记回执丢失时，SDK 在退避结束后登记宿主最新报告的令牌。
[通知授权规则](adr/0001-notification-permission.md)

在 UIAbility 的 `onCreate` 和 `onNewWant` 读取 `pushKitSyncMarker(want)`，
等账号会话可用后传给 `syncFromNotification`。冷启动期间只需保留一个同步提示。
[Push Kit 接口](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/push-pushservice/)
[通知点击参数](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/push-send-alert/)

`setPushEnabled(false)` 持久化退订选择，停止重试令牌登记，并按已确认的版本发起注销。
已确认的结果遇到本地保存失败时，SDK 重试写盘。普通 `logout()` 清理旧会话的登记并保留账号通知选择。
应用退出或切换账号时，可等待
`push_unregistered` 再撤销旧会话并关闭 Worker。登记结果未确认时，收到
`push_cleanup_unconfirmed` 后通过账号服务撤销旧会话。退订后再次开启使用 `setPushEnabled(true)`。
下次登录打开新会话，由宿主重新报告当前系统授权和安装令牌。
应用在不再使用旧安装令牌时，可按系统要求调用 `pushService.deleteToken()`。
SDK 只在账号私有目录保留登记版本、授权及网关指纹和登记状态。

调试参考应用的私有会话配置可设置 `"pushKit": true`。供应商验证需要具备 IM 通知
权益的测试项目与签名 HAP。页面加载成功后由系统弹出授权询问。已拒绝时可在系统通知设置
重新授权。按[设备接口与部署说明](../../specs/push/offline.md)启用网关，
在真机验证离线到达、点击回源同步、令牌轮换、退订及账号切换。

## 鸿蒙网关验收

使用 API 23 或以上的 ARM64 调试设备或 DevEco 模拟器。HDC 连接单个设备，或通过
`NEWIM_HARMONY_TARGET` 指定已连接目标。验收需要仓库锁定的 PostgreSQL 测试镜像。

```sh
make db-prepare
python3 -B sdk/harmony/check.py package
```

命令读取已选 HDC 目标的系统型号。识别到 DevEco 模拟器时，默认使用构建目录中的调试 HAP。

```sh
python3 -B sdk/harmony/check.py gateway
```

在真机上使用适用于该设备的调试签名，保留原始构建产物。命令核对签名副本的模块、
字节码和原生库后再通过 HDC 安装。

```sh
NEWIM_HARMONY_SIGNED_HAP=/path/to/signed-reference.hap python3 -B sdk/harmony/check.py gateway
```

测试数据库和 TLS 网关独立启动，短期凭据只通过私有测试文件提供。设备完成发送并取得回执后，
脚本检查持久化，再从对端验证实时接收。中断设备转发期间由对端提交消息，恢复转发后
检查补齐；强制停止应用后重开同一账号，再在该 Worker 中切到另一个账号检查数据隔离。
写入草稿、置顶和免打扰后，由同账号另一设备确认写入，再验证对端草稿在应用重开后恢复。
命令清理本轮创建的转发和安装，保留既有同名应用。结果文件只保存固定检查项。
[HDC 指南](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/hdc/)
[模拟器与真机调试](https://developer.huawei.com/consumer/en/doc/app/agc-help-debug-overview-0000001955332054/)

`contract` 在宿主机运行参考应用的网关流程。保存设置会刷新会话目录，参考应用等新连接就绪后
再同步好友。测试延后好友响应，检查首轮同步、跨端修改、离线补拉、重开及账号隔离。
宿主机使用 Node 的 HTTPS 和文件接口，系统网络与应用沙箱仍需通过 `gateway` 在鸿蒙上验证。

`python3 -B sdk/harmony/device_fixture.py` 单独验证真实网关、测试账号和转发，
可在宿主机运行。设备启动、读写应用数据和系统 Push Kit 通知仍需要对应设备验收。
