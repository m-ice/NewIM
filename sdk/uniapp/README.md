# NewIM uni-app 插件

`uni_modules/newim-session` 连接平台 SDK。Android 使用 NewIM Android AAR、
Kotlin 混编和 UTS 入口。宿主以 uni-app 或 uni-app x 自定义基座加载插件，可在构建
时把相同版本的 AAR 放入 `utssdk/app-android/libs/newim-android.aar`。
iOS 插件携带同版本的 NewIM Swift 会话源码与静态 XCFramework，最低 iOS 16。
鸿蒙使用 NewIM HAR 与 ArkTS Worker，最低 API 23，uni-app 宿主使用 Vue 3。
H5 使用同源部署的 NewIM Web SDK。
[UTS 插件集成](https://uniapp.dcloud.net.cn/plugin/uts-plugin.html)

## 会话

- `openSession(origin, account, listener)` 返回会话句柄，后台打开 SDK。每次打开替换
  当前会话。应用在 `ready` 后读取已提交快照，离开账号时调用 `closeSession(session)`。
- `listener(session, type, json)` 按原生事件顺序接收事件。事件正文沿用原生 SDK 格式。
  `credential_required` 带有 `request`、`account` 和 `cause`。宿主获取凭据后调用
  `provideCredential(session, request, bearer, expiresAtMs)`。期限为十进制毫秒字符串。
  同一请求在八秒内完成一次，也可用 `rejectCredential(session, request)` 提前结束。
- `invokeSession(session, method, json, result)` 接收 JSON 对象参数。回调的空字符串
  表示操作已交给 SDK，其他值是稳定错误码。消息成功由 `send_ack` 通知，分页数据
  由原生快照事件返回，分页数值和游标按下表传入。

| 操作 | 参数 |
| --- | --- |
| `selectConversation` | `conversationId` 字符串或 null |
| `send` | `frame` v1 发送帧字符串 |
| `resumeSend`、`dismissSend` | `clientId` 字符串 |
| `listConversations` | `limit` 整数，可选 `after` 字符串和 `pinnedFirst` 布尔值 |
| `listPending` | `limit` 整数，可选 `after` 字符串 |
| `getConversationSettings` | `requestId`、`conversationId` 字符串 |
| `updateConversationSettings` | `requestId`、`conversationId`、`expectedVersion` 字符串，至少提供一项 `pinned`、`muted`（布尔值）或 `draft`（字符串） |
| `friendRequest` | `requestId` 字符串和 `request` 对象，内含 `operation` 及其参数 |
| `syncFriends` | `requestId` 字符串，`limit` 为 1 至 10 的整数，可选 `refresh` 布尔值 |
| `listCachedFriends` | `requestId`、`collection` 字符串，`limit` 为 1 至 10 的整数，可选 `afterId`、`afterRequestId` 字符串 |
| `listMessages` | `conversationId` 字符串，`limit` 整数，可选 `after` 字符串 |
| `syncFromNotification` | `marker` 字符串 |
| `setPushToken` | `token` 字符串 |
| `setPushNotificationPermission`（Android、iOS、鸿蒙） | `allowed` 布尔值 |
| `refreshDirectory`、`resume`、`enablePushRegistration`、`disablePushRegistration`、`logout` | `{}` |
| `takeMetrics`（Android、鸿蒙、H5） | `{}` |

设置操作由 `conversation_settings` 或 `conversation_settings_failed` 带回
原 `requestId`。版本与请求标识用十进制字符串。更新时传入读取的设置版本；
传入空字符串可清理草稿。更新后从 `listConversations` 读取同步提交的快照。
传入 `pinnedFirst: true` 时，前面的页面优先显示置顶会话。继续翻页时使用相同的
`pinnedFirst` 并将 `conversations` 事件的 `next` 原样传为 `after`。收到
`directory_changed` 后从首屏重新读取。省略该字段或传入 `false` 时沿用默认排序。
提供该字段时只接受布尔值。

好友操作的参数沿用[原生会话契约](../../specs/sdk/native-abi.md)。调用回调确认提交，
`friend_result` 或 `friend_failed` 回传原 `requestId` 及操作结果。申请对象内的
`requestId` 是幂等标识，申请结果未确认时重试沿用原值。
`friends_synced.hasMore` 为真时继续同步，续页省略 `refresh`。从 `cached_friends`
读取 `friends`、`incoming` 或 `outgoing` 快照。申请页续读要同时传回
`next.id` 和 `next.requestId`。修订为十进制字符串，新修订发布后从首页重新读取。
收到 `authorization_pending` 或退出当前账号时清空已显示的好友数据。

Android 使用原始 FCM 字符串，iOS 使用十六进制 APNs 令牌，鸿蒙使用原始 Push Kit
令牌。宿主打开会话后用 `setPushNotificationPermission` 同步系统权限，获准后转交令牌。
回到前台重新查询系统权限，恢复授权后重新读取令牌。账号退订使用既有的登记偏好操作。
推送凭据和权益由宿主配置，点击只提交同步标记。退出时先请求原生注销，需要确认推送退订时
等待平台的登记状态事件再关闭。`logout` 之后旧句柄的会话命令返回 `closed`，宿主可继续
调用 `closeSession` 释放句柄。再次登录时使用 `openSession`。业务未读、持久待发和去重由共享 SDK 处理。

## H5 集成与验证

将 H5 插件归档解压到应用的源码目录，保留 `uni_modules/` 与 `static/` 结构。
uni-app 和 uni-app x 都从 `uni_modules/newim-session` 导入会话接口。
在站点根目录部署应用与 `/static/newim-web/`，并将网关代理到同一 HTTPS Origin。
Worker、WASM 与授权请求均使用同源地址。H5 的凭据、回执和会话快照使用共有接口，
原生推送登记方法返回 `unsupported_method`。

`NEWIM_WEB_SDK_PACKAGE` 指向带 `manifest.json` 的 Web SDK 打包目录。
带 `sdk_version` 的清单须与包内 Cargo 锁文件一致。旧清单仍按文件摘要校验。
`NEWIM_WEB_SDK_ROOT` 指向提供 TLS 联调夹具的 Web SDK 源码仓库。
验收使用 Node 22.12 或更高版本，必要时通过 `NEWIM_H5_NODE` 指定程序。
H5 编译依赖安装到项目临时目录，也可通过 `NEWIM_UNI_H5_TOOLS` 指向准备好的目录。

```sh
version=3.0.0-alpha-5030820261124002
npm install --prefix target/newim-uniapp/h5-tools --save-exact \
  @dcloudio/vite-plugin-uni@$version @dcloudio/uni-uts-v1@$version \
  @dcloudio/uni-app@$version @dcloudio/uni-h5@$version @dcloudio/uni-components@$version \
  vite@5.2.8 vue@3.4.21
python3 -B sdk/uniapp/check.py contract --platform web
python3 -B sdk/uniapp/check.py order --platform web
python3 -B sdk/uniapp/check.py package --platform web
```

`contract` 构建两种 H5 宿主并核对静态 Web SDK 摘要。`order` 默认在 Chromium 运行
已构建宿主，使用隔离 TLS 网关与 PostgreSQL 验证凭据回调、实时收发和关闭后重开补拉。
也可为 `order --platform web` 传入 `--firefox` 和 Firefox 可执行文件路径。
Firefox 需支持 WebDriver BiDi 的标签页离线模式，Web SDK 源码目录需包含对应的测试入口。
测试切换浏览器离线状态，验证同一会话重连后补齐漏收消息并确认待发消息。
在 macOS 上可运行 `python3 -B sdk/uniapp/check.py order --platform web --safari`，
通过一次性 iPhone 模拟器中的 Safari 测试两种 H5 宿主。默认使用 iOS 26.0。
可用 `NEWIM_IOS_RUNTIME` 指定 `xcrun simctl list runtimes` 中的 iOS 运行时标识。
指定版本不可用或该版本下没有可用的 iPhone 机型时，检查会直接报错。
Safari 测试替换真实网关进程以验证恢复，
临时证书只加入该模拟器的信任库，模拟器在测试退出时删除。
归档保留 Web SDK 的原始清单、依赖告知和许可证文件。
[DCloud Web 插件目录](https://doc.dcloud.net.cn/uni-app-x/plugin/uts-plugin.html)

## Android 开发验证

`NEWIM_UTS_COMPILER` 指向已安装的
`@dcloudio/uts@3.0.0-alpha-5030820261124002` 目录。
`NEWIM_ANDROID_SDK_ROOT` 指向构建 AAR 的 NewIM 仓库；可用 `NEWIM_ANDROID_AAR`
指定该 SDK 的归档。带 SDK 版本的 AAR 必须与源码的 Gradle 版本一致。
设置 `ANDROID_SDK_ROOT` 或 `ANDROID_HOME` 指向 Android SDK。

```sh
python3 -B sdk/uniapp/check.py contract --platform android
python3 -B sdk/uniapp/check.py order --platform android
python3 -B sdk/uniapp/check.py package --platform android
```

`order` 使用 Android 模拟器、隔离 TLS 网关和 PostgreSQL。联调夹具来自已存在的
`sdk/harmony/device_fixture.py`，也可用 `NEWIM_GATEWAY_FIXTURE_ROOT` 指定夹具仓库。
测试使用生成的 Kotlin 入口和真实 AAR。真实 HBuilderX 宿主的 JavaScript 回调运行、其他
平台与正式发布仍按各端验收计划验证。候选归档写入 `target/newim-uniapp/`。

## iOS 开发验证

`NEWIM_IOS_SDK_ROOT` 指向构建 Swift SDK 的 NewIM 仓库；可用 `NEWIM_IOS_XCFRAMEWORK`
指定同一构建的 `NewIMNative.xcframework`。带 SDK 版本的 XCFramework
须与源码的 Cargo 锁文件一致。归档时复制 Swift 运行层和 XCFramework，
按实际归档核对真机与模拟器架构。

```sh
python3 -B sdk/uniapp/check.py contract --platform ios
python3 -B sdk/uniapp/check.py order --platform ios
python3 -B sdk/uniapp/check.py package --platform ios
```

`order` 从已启动的 iOS 模拟器选择运行时，也可用 `NEWIM_IOS_RUNTIME` 指定运行时。
测试创建临时模拟器，仅在该设备导入联调 CA，使用真实 Swift SDK、TLS 网关和数据库。
HBuilderX 宿主的 JavaScript 回调与 APNs 权益由对应发布目标验收。

## 鸿蒙集成与开发验证

把 `newim.har` 放入 `utssdk/app-harmony/libs/`，保留其中的原生库和许可证文件。
将以下路径加入宿主 `harmony-configs/entry/build-profile.json5` 的
`buildOption.sourceOption.workers` 数组。根工程的产品配置启用
`buildOption.strictMode.useNormalizedOHMUrl`。

```json
"../uni_modules/newim-session/utssdk/app-harmony/SessionWorker.ets"
```

打开会话前先调用 `configureHarmony(trustedCaPath, pushKit)`。第一个参数是宿主
已配置的网关 PEM CA 文件绝对路径，第二个参数仅在宿主配置好 Push Kit 权益时设为
`true`。会话按规范化的 HTTPS 网关源和账号使用独立的应用私有目录。
旧版仅按账号命名的目录会保留。由于这些目录缺少网关归属，消息历史从当前网关重新同步，
旧待发记录仍留在原目录。页面重新进入前台时调用 `resume`。宿主收到
Push Kit 令牌后调用 `setPushToken`，收到点击事件后调用 `syncFromNotification`。
[鸿蒙 UTS 插件依赖与配置](https://uniapp.dcloud.net.cn/plugin/uts-for-harmony.html)
[HarmonyOS Worker 路径与构建规则](https://developer.huawei.com/consumer/en/doc/HarmonyOS-Guides/worker-introduction/)

`NEWIM_HARMONY_SDK_ROOT` 指向构建 HAR 的仓库。`NEWIM_HARMONY_HAR` 可指定
该构建的归档，否则使用 SDK 仓库的 `target/newim-harmony/dist/newim.har`。
HAR 版本须与所选源码树的 `sdk/harmony/library/oh-package.json5` 一致。
使用与鸿蒙 SDK 一致的 DevEco 工具链和前述 UTS 编译器。

```sh
python3 -B sdk/uniapp/check.py contract --platform harmony
python3 -B sdk/uniapp/check.py order --platform harmony
python3 -B sdk/uniapp/check.py package --platform harmony
```

`contract` 生成 ArkTS 并构建 DevEco 消费端 HAP，核对 Worker 字节码、网络权限
和 HAR 原生库。`order` 用替身验证消息传递、凭据与回调生命周期。
设备运行、Push Kit 和 HBuilderX 宿主另按平台验收。
