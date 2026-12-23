# Keyhole

中文 | [English](README.en.md)

Keyhole 是一个可注入 iOS App 的 `.dylib` 插件，把 [zhosix/ldprobe](https://github.com/zhosix/ldprobe) 的无 VPN `lockdownd` 直连能力做成开箱即用的形式：

- 总开关默认关闭：不打开开关就不安装、也不启用 `connect()` hook；面板里打开后才会接管本机 62078 连接。
- 在目标 App 进程内 hook `connect()`：把发往本机 `62078` 的连接改写成 ldprobe 的 mapped-IPv6 + `IPV6_BOUND_IF=lo0` + 非 P2P 源地址路径。
- App 内悬浮显示探测状态：右上角 Keyhole 胶囊；点开面板后直接显示 **探测通过 / 探测未通过**、可用接口、Hook 状态和完整探测日志。
- 探测使用未 hook 的原始 `connect()` 做 negative control，结果不会被自己的 Hook 伪造。

> 当前版本：`0.1.0`，源码阶段，**尚未打 Release**。在真机上验证前请按 [docs/TESTING.md](docs/TESTING.md) 跑测试矩阵。

## 它解决什么

上游 ldprobe 证明：在 iOS 26.4+ / 27 上，普通沙盒 App 可以不用 loopback VPN 就连到本机的 `lockdownd`（TCP 62078），前提是存在一个本机可用的非回环、非点对点 IPv4 接口：

- Wi-Fi（`en0`）
- 或纯蜂窝下开启 **个人热点** 后出现的 `bridge100`（`172.20.10.1/28`）

Keyhole 把同一条路径接进目标 App 的 socket：App 仍然调用 `connect(127.0.0.1:62078)`，Keyhole 在 libc 层把它替换为：

```
socket(AF_INET6, SOCK_STREAM, 0)
IPV6_V6ONLY = 0
IPV6_BOUND_IF = lo0
bind(::ffff:<en0 或 bridge100 的 IPv4>)
connect(::ffff:0.0.0.0:62078)
```

连接成功后 `dup2()` 回原来的 fd，App 后续的 `read` / `write` 不需要改一行代码。

## 边界

- **只解决传输层**。`QueryType` 本身不需要认证；配对、安装、备份等特权服务仍然需要有效的 Classic pairing record。
- 纯蜂窝且没有个人热点、飞行模式 / 完全离线时没有可用接口，探测不会通过。这不是 bug，与 ldprobe 一致。
- Hook 只拦截 `AF_INET` + 端口 62078 + 目标为 `127.0.0.0/8` 或 `0.0.0.0` 的 `SOCK_STREAM` connect。
- 目标 App 必须允许本地网络权限（`NSLocalNetworkUsageDescription`，弹窗会挂在目标 App 名下）。
- 只对注入了 Keyhole 的 App 生效；不是系统级插件。

## 构建

需要 macOS + Xcode（iphoneos SDK）。本仓库当前不提供 Release 二进制。

```bash
./build.sh
```

输出：

```
build/Keyhole/libkeyhole.dylib
build/Keyhole/libkeyhole.dylib.sha256
```

可选环境变量：`OUT`、`CONFIG=Debug`、`MIN_IOS=15.0`、`CODESIGN_IDENTITY`。
GitHub Actions 工作流只在手动触发（`workflow_dispatch`）时编译并上传 `Keyhole-dylib` artifact，不会在每次提交时自动运行（见 `.github/workflows/build.yml`）。

## 使用（注入）

1. 用 Sideloadly / ESign / Feather 等工具打开目标 IPA。
2. 把 `libkeyhole.dylib` 加入 “注入 dylib / Inject dylibs” 列表。
3. 确认目标 App 的 `Info.plist` 有 `NSLocalNetworkUsageDescription`；没有就补一条（`scripts/inject.sh` 可以在 macOS 上处理未签名 IPA）。
4. 用同一张证书重签整个 IPA 并安装。
5. 打开目标 App，点允许本地网络权限。右上角出现 **Keyhole** 胶囊：
   - 灰色 `已关闭`：默认状态，功能未开启。
   - 点胶囊展开面板，先打开顶部的 “总开关”；打开后才会启用 connect hook 并自动探测。
   - 绿色 `探测通过`：当前网络可直连。
   - 红色 `探测未通过`：点开面板看原因（纯蜂窝 / 没有热点 / 系统版本 / 权限）。
   - 点 “重新探测” 可随时重跑；拖动胶囊可改位置。关闭总开关后 hook 立即恢复透传。

面板字段：

| 字段 | 含义 |
|---|---|
| 总开关 | 默认关闭；控制整个插件（hook + 探测） |
| 直连通道 | 探测结果（通过 / 未通过） |
| Wi-Fi (en0) | 通过 / 未通过 / 不可用 |
| 个人热点 (bridge) | 通过 / 未通过 / 不可用 |
| connect hook | fishhook 是否安装；已接管多少次 62078 connect |
| 候选接口 | 实际参与探测的接口与 IPv4 |
| 查看详情 | 展开完整 `TEST ...` / `SUMMARY ...` 日志，可复制 |

脚本注入（macOS，需要 `insert_dylib`、`codesign`）：

```bash
bash scripts/inject.sh --ipa input.ipa --dylib build/Keyhole/libkeyhole.dylib \
  --out Keyhole-injected.ipa --identity "Apple Development: Your Name (XXXXXXXXXX)"
```

如果只用 Sideloadly 等工具注入，不需要运行这个脚本。

## 版本与状态

- `0.1.0` — 首个源码版：Hook、探测、App 内面板、构建脚本、CI。
- 尚未在真机上验证（本仓库在无编译器环境中生成）；真机测试清单见 [docs/TESTING.md](docs/TESTING.md)。
- 架构说明见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

## 许可

AGPL-3.0-only。Keyhole 基于 zhosix/ldprobe（AGPL-3.0-only），并包含 fishhook（BSD-2-Clause）。详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
