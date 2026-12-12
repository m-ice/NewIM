# NewIM Flutter 参考应用

参考应用通过原生 SDK 打开会话，查询已提交的会话与消息页，并区分本地入队和服务端回执。
会话的待发列表可以继续分页。身份恢复后的待发消息可使用原有 `clientMsgId` 继续发送。
等待身份恢复或已失败的待发项可从本地队列移除，列表按 SDK 的提交结果刷新。

## 构建

使用 Flutter 3.50.1、JDK 17、Android SDK 及 Xcode。参考应用最低支持 Android API 24、iOS 16。
Android 构建时将 Flutter SDK 放在纯 ASCII 路径，避免 Gradle 插件误读 SDK 位置。
先构建 Android SDK 的 release AAR 和 iOS SDK 的 NewIMNative XCFramework，再从 NewIM 根目录暂存所需平台的产物。两个选项可以单独使用。
带版本声明的 AAR 须与 Flutter 插件的 Android 依赖版本一致。
带版本声明的 XCFramework 须与 Flutter 工作区 `Cargo.lock` 中的 `newim-sdk-native` 版本一致。

```sh
python3 -B sdk/flutter/prepare_native.py --android-sdk sdk/android --ios-sdk sdk/ios
cd apps/reference-flutter
flutter pub get --enforce-lockfile
flutter build apk --debug --no-pub
flutter build ios --debug --simulator --no-pub
```

参考应用验收使用已提交的 `pubspec.lock`。如本机设置了其他软件包镜像，在运行上述命令前，
在当前终端执行 `export PUB_HOSTED_URL=https://pub.dev`，与锁文件中的来源一致。
完成依赖解析后，也可以按架构生成 APK，运行
`flutter build apk --no-pub --split-per-abi --target-platform android-arm64,android-x64`。

应用外壳来自 Flutter 3.50.1 模板，UI 使用同一工具链的 [material_ui 1.1.0](https://pub.dev/packages/material_ui/versions/1.1.0)。[模板许可证](LICENSE.flutter)和 UI 依赖许可证均为 BSD 3-Clause，编译后的应用由 Flutter 生成依赖许可证清单。

## 登录开发网关

调试构建从应用私有文件 `newim-reference-credentials.json` 读取测试凭据。Android 将文件放在
应用的 `files` 目录，iOS 将文件放在应用的 `Library/Application Support` 目录。使用短期的开发网关会话，文件字段为 `gateway`、`account`、`bearer` 和 `expires_at_ms`。网关须为系统信任的 HTTPS 源。

安装应用后，先写入上述文件，再冷启动应用并输入相同的网关和账号。续期时在原路径原子替换文件。应用只会为宿主配置的网关和账号使用该文件，Flutter 界面接收会话状态。正式宿主在原生插件实例上安装自己的凭据提供器。

客户端收到系统推送令牌后，由宿主通过 Android 的 `setFcmToken` 或 iOS 的 `setAPNsDeviceToken` 转交。通知点击由宿主转交给插件，SDK 读取同步标记并触发常规同步。
同一会话显式恢复后，插件根据当前权限再次向原生 SDK 提供宿主令牌。

在 Android 真机验收 FCM 时，为 `io.newim.reference_flutter` 配置 Firebase 测试应用。
使用 Google Services Gradle 插件为该应用生成资源，将包含 `values/values.xml` 的资源目录
通过 `ORG_GRADLE_PROJECT_newimFcmResources` 提供给 `flutter build apk --debug --no-pub`。
获准显示通知后，应用读取当前 FCM 令牌并向 SDK 登记。系统撤销通知权限时，SDK 清理现有登记。
账号内的推送偏好单独保存。
系统托盘的通知点击通过既有 Android 会话入口执行同步。
参考宿主使用 Firebase Messaging 26.0.2，许可证为 Apache-2.0。
[Firebase 配置资源](https://firebase.google.com/docs/android/google-services-plugin-and-file) · [Firebase SDK 许可证](https://github.com/firebase/firebase-android-sdk/blob/main/LICENSE)

在 iPhone 上验收 APNs 时，为 Runner 配置匹配测试设备的开发签名和 Push Notifications 权限，
在 Xcode Build Settings 将用户定义的 `NEWIM_REQUEST_NOTIFICATIONS` 设为 `YES`。
启动应用后，允许通知即可开始系统登记。宿主使用 `setAPNsRegistrationAllowed`
同步当前授权。参考应用在回到前台或收到令牌回调时重新读取授权，撤权清除缓存，
恢复授权后重新获取令牌。令牌转交与账号退订各按对应的原生会话状态处理。
[Apple APNs 登记说明](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns)

## 好友

登录后从会话列表顶部的「好友」进入，可发送申请、处理收到的申请、修改好友备注和删除好友。
打开好友页时先显示当前账号的本地缓存，再同步变更。返回前台或点「刷新好友」会再次同步。
申请结果未确认时，在当前页面重试相同账号和留言会沿用原申请标识。
页面会尝试刷新列表；已确认写入后如果列表刷新失败，可单独重试刷新。

## 模拟器验收

```sh
flutter pub get --enforce-lockfile
flutter test --no-pub -d <模拟器ID> integration_test/native_session_test.dart
```

检查应用中的真实原生通道注册、凭据源绑定及协议版本校验。

从仓库根目录运行以下命令。预先构建两个原生 SDK，启动一个供验收使用的 Android 模拟器，并确保 Docker 和 Xcode 可用。

```sh
python3 -B sdk/flutter/check.py devices
python3 -B sdk/flutter/check.py lifecycle
python3 -B sdk/flutter/device_check.py android
python3 -B sdk/flutter/device_check.py ios
python3 -B sdk/flutter/device_check.py friends
```

脚本复用原生 SDK 的测试网关，按平台启动本地 TLS 服务，验证登录、历史恢复、在线接收、发送回执、断线补齐和会话重开。Android 由 Flutter 测试命令安装应用，启动后向应用私有目录写入临时凭据，并在测试结束时删除。Android 仅在验收构建中装载测试 CA，iOS 使用一次性模拟器。
网关联调在调试宿主使用合成令牌，验证登出清理及同一会话恢复后重新登记。
两个单端网关命令还验证 Flutter 经原生通道审批好友申请、保存备注、重开后读取缓存及删除后续读。
双端好友验收让 Android 首次分页期间发生好友新增、移除和备注更新，再由 iOS 处理同账号的待处理申请。
Android 重开时先读取已提交的本地修订，再同步 iOS 的申请处理和备注。

Android 网关联调还使用 ADB 将通知同步标记送给运行中的 Activity，验证取消实时订阅后，宿主能触发会话目录更新，并在重新进入和重开会话时读取消息。FCM 下发和系统通知点击在真机验收。

原生 SDK 在其他工作树开发时，分别用 `NEWIM_ANDROID_SDK` 与 `NEWIM_IOS_SDK` 指向对应的 `sdk/android` 和 `sdk/ios` 目录。多个 Android 模拟器同时运行时，用 `ANDROID_SERIAL` 选择验收设备。


生命周期脚本切换双端的前后台，并在 Android 模拟器上执行熄屏唤醒。脚本确认离线消息已在 SQLite 待发队列提交后，通过系统命令终止应用，再用新进程验证离线期间的接收和待发消息的恢复。低内存用例验证前台立即重读可见页、后台等到返回前台才重读。
