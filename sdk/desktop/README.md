# NewIM 桌面 SDK

桌面通过共享 C ABI 使用连接、收发、同步和 SQLite 存储。宿主在串行 SDK 线程上提交
UTF-8 事件、取出效果，并通过应用自己的 HTTPS 和 WSS 实现执行网络请求。宿主完成
TLS、凭据和连接身份校验后，将结果交回同一会话。接口和宿主事件见 [原生 ABI](../../specs/sdk/native-abi.md)。

## 构建与检查

在对应 macOS 或 Linux 架构的环境中使用仓库锁定的 Rust、Cargo、系统 C 工具链和
Python 3.11 以上版本。首次准备依赖后，打包只从本地依赖和校验过的 SQLite 源码构建。

```sh
make store-prepare
cargo fetch --locked
python3 -B sdk/desktop/build.py target/desktop-package
python3 -B sdk/desktop/check.py matrix --native --package target/desktop-package
python3 -B sdk/desktop/check.py abi --package target/desktop-package
python3 -B sdk/desktop/check.py session --package target/desktop-package
```

输出目录需为新路径。`include/newim_native.h` 与 `lib/libnewim_native.a` 用于
应用链接，`manifest.json` 的 `link` 按顺序列出 Rust 报告的系统链接参数。包内的
`bin/newim-native-host` 是 C ABI 参考宿主。清单记录编译工具、实际构建环境、依赖、
各文件摘要和参考宿主二进制声明的最低系统运行库版本。干净 Git 检出还会记录提交。
清单的 `sdk_version` 来自包内 Cargo 锁文件的原生 SDK 版本。验包时核对该字段，早期
没有此字段的包仍可验包。
打包和验包均核对静态库成员及参考宿主的二进制格式和 CPU 架构。
macOS 可以用 `MACOSX_DEPLOYMENT_TARGET` 指定编译与链接的系统版本下限。Intel 构建
使用 x86_64 Rust 工具链，Apple Silicon 上可在 Rosetta 下运行对应的参考宿主。

Windows x64 使用 Visual Studio 的 x64 Native Tools Command Prompt、MSVC Rust
工具链和 Windows SDK。清空 `CL`、`_CL_`、`LINK` 和 `_LINK_` 的外部参数。
用 `python -B sdk/storage/sqlite/engine.py prepare` 准备
SQLite，再运行 `cargo fetch --locked` 和上述 Python 构建、检查命令。静态库为
`lib/newim_native.lib`，参考宿主为 `bin/newim-native-host.exe`。清单包含 PE
子系统版本及导入的 DLL。会话联调依赖可运行 Linux 容器的 Docker。
在同一开发环境运行存储迁移与恢复回归。

```powershell
python -B sdk/storage/sqlite/engine.py run cargo test -p newim-store-sqlite --locked --offline --test migrations --test recovery
```

`check.py abi` 校验包内摘要，并用参考宿主检查 ABI、缓冲区、账号隔离和本地重开。
包含 Web SDK 的检出可运行 `check.py matrix` 校验联合矩阵。
`check.py session` 加跑隔离 PostgreSQL 和真实 TLS 网关，使用同一参考宿主检查
WSS、服务端持久回执、断线补拉、双设备会话设置同步、待发恢复、注销、好友操作和好友缓存重开。
TLS 测试沿用项目锁定的 Go 工具链和数据库镜像。每个目标均需在对应环境构建和执行验收。
Windows 上可以显式传入 `check.py session --package <目录> --wsl-distro <发行版>`，
使用该 WSL2 发行版内 Docker 的 Unix socket。参考宿主和 SQLite 仍在 Windows 上运行。

| 目标 | 产物 |
| --- | --- |
| macOS arm64、x86_64 | C 头文件、静态库和 C 宿主 |
| Linux GNU arm64、x86_64 | C 头文件、静态库和 C 宿主 |
| Windows x86_64 MSVC | C 头文件、静态库和 C 宿主，原生环境验收待完成 |
| Web Chrome、Firefox、Safari | Web Worker 与 WASM 产物，按浏览器执行联调验收 |

## 本地存储

每个账号使用一个应用专有目录。传入无符号链接的绝对路径，在 macOS/Linux 上目录
权限须为 `0700` 或更严格。Windows 使用支持持久 ACL 的本地固定卷，建议由 SDK
创建账号目录。SDK 使用内核文件锁独占账号库，原生 SQLite 文件包含
消息缓存和未确认的待发记录。错误处理、隔离和恢复见 [SQLite 存储说明](../storage/sqlite/README.md)。
