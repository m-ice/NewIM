# NewIM Web SDK

## 浏览器接口

将打包目录的 `sdk/web/src/` 部署在应用与网关的同一 HTTPS Origin。
网关应开启浏览器入口、用户资料、消息发送和会话同步。`credentials` 从应用登录或
刷新流程取得当前账号的 Bearer 和毫秒过期时间。Worker 使用 `/api/v1/users/me`
核对账号，再用浏览器临时凭据连接网关。Bearer 仅用于内存中的同源请求。

```js
import { openWebSession } from "/sdk/web/src/client.mjs";

const session = await openWebSession({ account, credentials: loadAppCredential });
session.addEventListener("event", ({ detail }) => updateView(detail));
await session.submit({ type: "select_conversation", conversationId });
await session.submit({ type: "network_available" });
```

`loadAppCredential({ account, cause, signal })` 返回 `{ account, bearer, expiresAtMs }`。
`submit()` 接收 [原生 ABI](../../specs/sdk/native-abi.md) 的应用事件，返回 `0` 表示接受、
`1` 表示输入无效、`3` 表示当前不可执行或请求排队已满。事件中的 `send_ack` 表示本地
已提交服务端持久回执。`store_error` 表示当前会话已关闭，应用重新打开后可从持久状态恢复。
若 Worker 启动超过 10 秒，`openWebSession()` 会释放 Worker 并以 `STORE_IO` 拒绝。
退出账号时先提交 `logout`，再调用 `close()` 释放 Worker。`close()` 也可用于临时离开页面。

## 浏览器存储

浏览器存储位于 `src/indexed-store.mjs`。Worker 使用 HTTPS 网关 Origin 和 SDK
账号打开分区。这里管理 IndexedDB 记录和提交顺序，发送、去重和会话同步由共享会话引擎负责。

- `read()` 从同一事务获取版本和按键排序的字节记录。版本含分区实例、会话代次和
  持久修订。代次和修订使用十进制字符串。
- `commit(version, changes, advanceGeneration)` 核对旧版本，在同一事务写入变更
  和元数据。只有 IndexedDB 发出 `complete` 后才返回新版本。无变更时也核对版本。
- 并发冲突后按 `STORE_STALE_REVISION` 或 `STORE_STALE_GENERATION` 重新读取
  分区。关闭会取消尚可取消的事务。站点库重新创建时生成新的实例标识，旧版本无法写入。
- 每条记录最多 256 KiB，每个分区最多 32,768 条记录及 64 MiB 逻辑数据，整库逻辑数据
  最多 256 MiB。浏览器独立执行物理配额。配额失败返回 `STORE_FULL`，损坏和不支持
  的 schema 分别返回 `STORE_CORRUPT` 和 `STORE_UNSUPPORTED_SCHEMA`。
- schema 1 使用原子升级创建元数据和记录表。数据按浏览器站点存储，包含客户端缓存和
  未确认的待发内容。浏览器清理站点数据后，服务端历史可以重新同步。未发到服务端的本地
  内容依赖站点数据。浏览器事务完成后的落盘保证取决于平台。

`src/session-transaction.mjs` 从持久快照构建 Worker 内的同步引擎，每次接收一个
输入。引擎返回相应的记录变更、代次变化、状态及有序输出。事务完成后调用方才能收到
这些输出。读操作也检查持久版本。提交失败会关闭当前引擎，重新打开时从已提交的快照
构建新引擎。调用方应同时清理旧引擎的网络请求和回调。

`src/wasm-session.mjs` 装载共享 Rust 会话。SQLite 在 Worker 的 WASM 内存中运行，
使用与原生 SDK 相同的操作和六份迁移。SQLite 视图上限为 60 MiB，快照分成
64 KiB 的记录。宿主输入只向 IndexedDB 提交发生变化的块以及需要删除的尾块。
SQLite 源码与原生版使用同一份校验锁，浏览器绑定与构建依赖锁在 `wasm/Cargo.lock`。
分发产物时附上 [Web 依赖告知](THIRD_PARTY_NOTICES.md)、`licenses/` 和项目根目录的依赖告知。

## 好友

`session.submit` 接受 `friend_request`、`sync_friends` 和
`list_cached_friends`。命令字段及 `friend_result`、`friends_synced` 和
`cached_friends` 事件沿用[共享会话协议](../../specs/sdk/native-abi.md#好友请求)。
提交好友更新后调用 `sync_friends` 读取本账号的已提交变更，按 `hasMore` 续页。
关闭后重开同一账号可先读 `list_cached_friends`，再从已发布修订继续同步。
好友进度和视图遵循同一 IndexedDB 提交边界。

## 存储检查

```sh
make store-prepare
cargo fetch --manifest-path sdk/web/wasm/Cargo.toml --target wasm32-unknown-unknown --locked
python3 -B sdk/web/build.py
python3 -B sdk/web/build.py --package target/web-sdk/package
python3 -B sdk/web/check.py storage
python3 -B sdk/web/check.py storage --firefox /path/to/firefox
python3 -B sdk/web/check.py storage --safari
python3 -B sdk/web/check.py gateway
python3 -B sdk/web/check.py gateway --safari
```

构建使用仓库锁定的 Rust 和支持 `wasm32` 的 Clang。产物在
`target/web-sdk/wasm32-unknown-unknown/release/newim_web.wasm`。HTTP 服务器应使用
`application/wasm` 提供产物，并允许同源脚本编译 WASM。

`--package` 生成可部署的 SDK 文件、依赖告知、浏览器运行库告知和摘要清单。
清单的 `sdk_version` 来自包内 Cargo 锁文件的 Web SDK 版本。干净的 Git 检出会在
`source_commit` 中记录完整提交号。源代码归档、有本地改动或含 `assume-unchanged`、
`skip-worktree` 索引标记的构建记录为 `null`。打包前会复核准备记录的提交号及检出状态，
发现变化即退出。站点的 CSP 需允许同源 Worker、WASM 编译和本站的 WSS 连接。

存储检查使用 Chromium 或 Firefox，以及自带 WebSocket 的 Node。`--chrome` 可指定 Chromium 程序。
检查在回环地址使用临时浏览器配置，启动两个独立标签页验证冲突、事务回滚和分区隔离，
重启同一临时配置后验证实际站点配额拒绝写入。两组 Worker 验证提交边界和真实 WASM 会话。
测试检查注销代次、损坏 SQLite 快照和浏览器重启后的恢复，并使用协议样本验证
发送回执持久提交后才发布，重开可以读到已提交消息且待发队列已清理。

`check.py gateway` 使用隔离 PostgreSQL 和真实 TLS 网关，检查账号核验、实时收发、
同一会话断线后的待发恢复与补拉、重开补拉、会话撤销和 WASM 加载超时，并运行现有原生网关回归。
验收也检查好友申请、审批、私有备注、关闭后恢复缓存与增量删除。
可用 `--desktop-host` 指定由 `sdk/desktop/build.py` 打包的本机参考宿主
（Unix 为 `bin/newim-native-host`，Windows 带 `.exe` 后缀）。
浏览器和桌面各用同账号的独立设备凭证及各自的存储，验证双向补拉和服务器序号，
并在撤销浏览器会话后重新打开桌面 SQLite，验证桌面设备仍可同步和发送。
网关夹具使用 `Referrer-Policy: no-referrer`。Chromium 使用临时 profile 固定专用回环证书公钥。
可为网关检查指定 `--firefox /path/to/firefox --geckodriver /path/to/geckodriver`。
Firefox 验收仅访问回环夹具，证书例外仅在临时 WebDriver 会话中生效。
Safari 存储和网关检查使用 macOS 的 `safaridriver`。测试机需已在 Safari 中允许远程自动化。
存储检查关闭并重开测试标签，验证已提交的 IndexedDB 和 WASM SQLite 会话恢复。
浏览器进程重启和实际配额拒绝由 Chromium、Firefox 的存储检查覆盖。
Safari 网关检查在独立自动化会话中访问回环 TLS 夹具。
托管 macOS 可使用 `gateway --safari --postgres-bin /path/to/postgresql/bin`。
入口要求 PostgreSQL 18.6，使用临时私有 Unix 套接字应用项目迁移，再运行同一
浏览器网关用例。传入 `--desktop-host` 同时验证桌面客户端。完整的 Docker 网关检查、
安全与恢复套件由默认入口执行。
[Safari WebDriver 设置](https://developer.apple.com/documentation/safari-developer-tools/macos-enabling-webdriver)
