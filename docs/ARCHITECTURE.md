# 架构

中文 | [English](ARCHITECTURE.en.md)

## 目标

把 ldprobe 的“无 VPN 直连 lockdownd”从独立诊断 App 变成可注入的运行时能力：

1. 目标 App 进程内的任何 `connect(127.0.0.1:62078)` 都被重定向到 ldprobe 的 socket 路径。
2. 目标 App 内有一个可见状态界面，用真实探测回答“当前能不能通过”。
3. 探测自身永远走未 hook 的 `connect()`，避免自证。

## 组件

| 文件 | 职责 |
|---|---|
| `Sources/Keyhole/Keyhole.m` | 单例控制器、构造器安装、探测队列、通知、版本 |
| `Sources/Keyhole/KeyholeHook.m` | fishhook `connect` 替换、接口候选选择、socket 重定向、计数器 |
| `Sources/Keyhole/KeyholeProbe.m` | 与 ldprobe 对应的探测序列与日志 |
| `Sources/Keyhole/KeyholeUI.m` | 独立 pass-through `UIWindow`、胶囊、面板、详情 |
| `Sources/Keyhole/Keyhole.h` | 公共 API 与快照模型 |
| `Sources/ThirdParty/fishhook/` | Facebook fishhook（BSD-2-Clause） |

## 启动时序

```
dylib constructor
  └─ [Keyhole shared] start
       ├─ 非 appex 才继续
       ├─ 读取持久化总开关（默认 NO）
       ├─ 仅当总开关为 YES 才安装并启用 connect hook
       ├─ 注册 didFinishLaunching / didBecomeActive
       └─ main async
            ├─ KeyholeUI install()（总开关关闭时也显示胶囊入口）
            ├─ 仅当总开关为 YES 才在 0.8s 后首次探测
            └─ UIScene 激活 / UIWindow 出现时 attach 悬浮窗
```

启动路径不等待网络、不阻塞主线程；探测在 `com.sociart.keyhole.probe` 串行队列上运行。UI 更新和通知都在主队列。

## Hook 路径

`KHConnectHook` 首先检查运行期总开关 `g_hook_enabled`；关闭时所有 connect 直接透传。开启后只处理同时满足以下条件的 connect：

- `sa_family == AF_INET`
- `sin_port == htons(62078)`
- 目标地址属于 `127.0.0.0/8` 或 `0.0.0.0`
- 原 fd 的 `SO_TYPE == SOCK_STREAM`

其余调用原样交给保存下来的 libc `connect`。

命中后：

1. `getifaddrs()` 枚举 IPv4，过滤 loopback、point-to-point、`utun*`、`ipsec*`、`pdp*`；按 `en0` → `bridge*` → 其他排序。
2. 对每个候选：
   - `socket(AF_INET6, SOCK_STREAM, 0)`
   - `IPV6_V6ONLY = 0`
   - `IPV6_BOUND_IF = if_nametoindex("lo0")`
   - 从原 fd 复制常见 socket 选项（`SO_NOSIGPIPE`、keepalive、buffer、timeout、`TCP_NODELAY` 等）
   - 两种与 ldprobe 正向用例一致的目标形态：
     - 形态 B（优先）：`bind(::ffff:<候选 IPv4>)`，连接 `::ffff:0.0.0.0:62078`
     - 形态 A（回退）：不绑源地址，连接 `::ffff:<候选 IPv4>:62078`
   - 如果调用方 fd 是非阻塞的：`connect` 返回 `EINPROGRESS` 时立刻把正在连接的 socket `dup2` 回原 fd，并返回 `-1` / `EINPROGRESS`，保持调用方的非阻塞语义；调用方自己用 `poll/select` 等完成。
   - 如果调用方 fd 是阻塞的：`poll` 等待最多 1200ms，检查 `SO_ERROR`，成功后恢复原 `O_NONBLOCK`/`FD_CLOEXEC` 状态，`dup2(newfd, originalFD)`，关闭临时 fd。
3. 所有候选失败：不改动原 fd，回退到原 `connect`，并累计 `fallback` / `rerouteFailure` 计数。

之所以 hook `connect` 而不是 `socket`：地址族在 `socket()` 时已经固定，只有到 `connect()` 才能新建一个 `AF_INET6` 双栈 socket，再 `dup2` 回原 fd，使调用方后续的 `read/write` 不需要改动。

### 为什么保留原 fd

调用方在 connect 前可能已经设置超时、`SO_NOSIGPIPE`、非阻塞模式。Keyhole：

- 先复制常见 socket 选项；
- 连接期间不碰原 fd；
- 成功后才原子替换；
- 失败时原 fd 保持可用，再走原始 connect；
- 对已连接、监听中、已绑定非通配地址的 socket 直接走原始 `connect`，保持 `EISCONN` 等语义。

注意：`dup2` 替换的是文件描述符指向的文件描述，不会迁移旧 fd 上已注册的 kqueue 事件或已有的 `dup()` 别名。Keyhole 只在 connect 阶段（尚未开始收发数据时）替换，因此对这些场景是可控的，但不应把它理解为“完整保留原 socket 的全部内核状态”。

## 探测路径

`KHPerformProbe()` 与上游 `runProbes()` 的无 VPN 部分一致：

1. 读取 IPv4 接口并分类 non-P2P / cellular P2P / tunnel。
2. 取 non-P2P 前 3 个候选，各跑两条正向用例：
   - `LD map <if>IP <- no src lo0`：目标 `::ffff:<if ip>`，`IPV6_BOUND_IF=lo0`
   - `LD map 0.0.0.0 <- src <if> lo0`：目标 `::ffff:0.0.0.0`，源地址绑定 `<if ip>`，`IPV6_BOUND_IF=lo0`
3. 发送 4 字节大端长度 + `QueryType` plist，按 4 字节长度前缀收完整帧，再检查响应体中出现 `com.apple.mobile.lockdown`。
4. 跑一条 loopback 源诊断和一条 `127.0.0.1:62078` negative control。
5. 输出上游兼容的 `SUMMARY directReachable=... wifiDirect=... hotspotBridgeDirect=... otherDirect=... nonP2P=... cellularP2P=... tunnels=...`。

所有 `connect` 都通过 `KHRealConnect()`，它调用 fishhook 保存的原始函数（或 `dlsym(RTLD_DEFAULT, "connect")`）。因此即使 Hook 已安装，negative control 也不会被 Keyhole 自己改写，探测结果可信。

日志写入 `Library/Caches/Keyhole/last-probe.txt`，同时显示在面板“查看详情”中。

## 界面

- `KHOverlayWindow`：挂在当前 `UIWindowScene` 上的独立 `UIWindow`，`windowLevel = UIWindowLevelAlert + 5`，`canBecomeKeyWindow = NO`，不抢宿主 App 的键盘与焦点。
- `KHOverlayRootView`：`hitTest` 对自身返回 `nil`，透明区域不拦截宿主触摸；只有胶囊和面板接收事件。
- 胶囊默认在右上角安全区内，可拖动，位置归一化保存到 `NSUserDefaults`（`com.sociart.keyhole.pill.*`）。总开关关闭时胶囊显示灰色“已关闭”，仍作为入口可见。
- 面板顶部 “总开关” 默认关闭，持久化在 `com.sociart.keyhole.enabled`。打开时才安装并启用 hook、开始探测；关闭时 hook 立即透传。
- 面板用 `UIBlurEffectStyleSystemChromeMaterialDark`，宽高自适应内容，最大 360pt。
- 状态颜色：绿=通过，红=未通过，橙=探测中，灰=尚未探测 / 不可用。
- 面板打开超过 10 秒的旧快照会自动重测；App 回到前台超过 5 秒也会重测。

## 已知限制

- 仅 hook `connect`，不拦截 `connectx` / `Network.framework` 的内部路径；如果目标 App 使用 `NWConnection` 直连本机 62078，需要另行验证（目前面向 BSD socket 客户端）。
- 阻塞 `connect` 在最坏情况下会对每个候选、每种形态各等待 1200ms；本地 62078 通常立即返回，但极端网络状态下会拖慢调用线程。
- `dup2` 不会迁移旧 fd 上已注册的 kqueue 事件或 `dup()` 别名；只在 connect 阶段替换，不适用于已开始 I/O 的 socket。
- 目标 App 需要 `NSLocalNetworkUsageDescription` 并允许本地网络权限。
- 纯蜂窝无个人热点 / 无 Wi-Fi / 飞行模式无法工作；与 ldprobe 一致。
- Hook 不解决 pairing record、认证或特权服务。
- `KHOverlayWindow` 只 attach 到一个 scene；多 scene iPad App 的悬浮窗显示在当前活跃 scene。

## 许可

上游 ldprobe 为 AGPL-3.0-only，Keyhole 作为衍生作品同样采用 AGPL-3.0-only。fishhook 为 BSD-2-Clause，见 `Sources/ThirdParty/fishhook/LICENSE`。
