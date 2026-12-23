# Keyhole 测试指南

中文 | [English](TESTING.en.md)

## 当前状态

- 源码静态检查：`python3 tests/test_source.py` 通过（55/55）。
- 编译：由 GitHub Actions `Build Keyhole` 在 macOS + iphoneos SDK 上完成；本文件随仓库更新，若 CI 失败先修编译。
- **真机功能尚未验证**：Keyhole 运行在无编译器的 iOS 环境中，Hook 与探测逻辑按上游 ldprobe 逐行对照实现，但必须由真机测试确认。下面每项都留了结果空格，测完可回填。

## 构建产物

```bash
./build.sh
ls -l build/Keyhole/libkeyhole.dylib
```

CI 产物在 GitHub Actions 的 `Build Keyhole` run → Artifacts → `Keyhole-dylib`。

## 安装

方式 A：Sideloadly / ESign / Feather

1. 打开目标 IPA。
2. 注入 `libkeyhole.dylib`。
3. 确认目标 App Info.plist 有 `NSLocalNetworkUsageDescription`（没有则补）。
4. 用同一张证书重签并安装。

方式 B：`scripts/inject.sh`（需要 macOS、`insert_dylib`）

```bash
bash scripts/inject.sh --ipa input.ipa --dylib build/Keyhole/libkeyhole.dylib \
  --out Keyhole-unsigned.ipa
# 导入 Sideloadly/ESign/Feather 签名，或加 --identity 直接签
```

## 测试矩阵

### 0. 总开关（默认关闭）

| 步骤 | 预期 | 实测 |
|---|---|---|
| 首次安装并打开目标 App | 右上角胶囊显示灰色“已关闭”；面板总开关为关；Console 中 `enabled=0, connect hook installed=0` | ☐ |
| 关闭状态下让目标 App 连接本机 62078 | 走原始 connect，不被 Keyhole 改写（hook 未安装） | ☐ |
| 打开面板里的“总开关” | 胶囊变为“探测中…”；hook 安装并启用；自动完成一次探测 | ☐ |
| 关闭“总开关” | 胶囊回到“已关闭”；hook 立即透传，不再接管新连接 | ☐ |
| 杀掉 App 重开 | 保留上次总开关状态；默认首次为关 | ☐ |

设备：______　iOS：______　目标 App：______　网络：______

### 1. Wi-Fi

| 步骤 | 预期 | 实测 |
|---|---|---|
| 打开 App，允许本地网络权限 | 右上角出现 Keyhole 胶囊，值从“探测中…”变成“探测通过” | ☐ |
| 点开面板 | 大标题“探测通过”，直连通道=通过，Wi-Fi (en0)=通过，候选接口含 `en0 <ip>` | ☐ |
| 查看详情 | 存在 `SUMMARY directReachable=true` 和 `expect=YES` 的 TEST 行 | ☐ |
| 详情中的 negative control | `LD v4 127.0.0.1 <- no src (sandbox)` 为 `expect=NO`（证明探测没被 hook 伪造） | ☐ |
| 目标 App 走本机 62078 | 不再依赖 loopback VPN，功能正常；面板 connect hook 显示“接管 N 次”且 N 增加 | ☐ |

### 2. 纯蜂窝 + 个人热点

| 步骤 | 预期 | 实测 |
|---|---|---|
| 关闭 Wi-Fi，开蜂窝，开个人热点 | `bridge100` 出现，胶囊变“探测通过”，面板热点行=通过 | ☐ |
| 关闭个人热点 | 面板变“探测未通过”，详情显示 `pdp` / 无候选接口原因 | ☐ |

### 3. 纯蜂窝、无热点

| 步骤 | 预期 | 实测 |
|---|---|---|
| 关闭 Wi-Fi 与个人热点，仅蜂窝 | 探测未通过；失败原因包含“pdp_ip / 个人热点” | ☐ |

### 4. 飞行模式 / 完全离线

| 步骤 | 预期 | 实测 |
|---|---|---|
| 开飞行模式，点重新探测 | 探测未通过，提示没有可用 IPv4 地址 | ☐ |

### 5. 权限被拒绝

| 步骤 | 预期 | 实测 |
|---|---|---|
| 拒绝本地网络权限后重装/重测 | 探测未通过；面板提示本地网络权限 | ☐ |

### 6. 界面交互

| 步骤 | 预期 | 实测 |
|---|---|---|
| 拖动胶囊到左侧/底部，杀掉 App 重开 | 位置保持 | ☐ |
| 拖动胶囊到状态栏/底部边缘 | 不越出安全区 | ☐ |
| 面板打开后点击面板外宿主区域 | 触摸正常传递，不挡宿主 UI | ☐ |
| 横竖屏切换 | 面板和胶囊保持在屏幕内 | ☐ |
| 点“重新探测” | 按钮变灰，显示“正在探测…”，完成后恢复 | ☐ |
| 点“查看详情”/“收起详情” | 日志展开/收起，面板高度变化且不溢出 | ☐ |
| 点“复制日志” | 剪贴板得到完整日志，按钮短暂显示“已复制” | ☐ |
| 目标 App 有键盘输入时打开面板 | 宿主键盘/输入焦点不被抢走 | ☐ |

### 7. 生命周期

| 步骤 | 预期 | 实测 |
|---|---|---|
| 首次启动 | 0.8 秒内自动探测，不需要手动点 | ☐ |
| 后台 10 秒再回前台 | 自动重新探测一次（超过 5 秒的旧快照） | ☐ |
| 面板打开放置 10 秒后点重新探测 | 正常更新，无重复并发探测 | ☐ |
| 进入 App 扩展（若注入） | 不显示 UI，不安装 hook（看门狗/日志） | ☐ |

## 日志对标

把面板日志或 `Library/Caches/Keyhole/last-probe.txt` 与 ldprobe 的 `Documents/probe.txt` 对比：

- 二者都应有 `SUMMARY directReachable=... wifiDirect=... hotspotBridgeDirect=... otherDirect=... nonP2P=... cellularP2P=... tunnels=...`。
- 在相同网络下，`directReachable` 应一致。
- Keyhole 日志少了 echo listener / IPv6 diagnostics / capability 部分（不影响 directReachable 结论）。

## 失败排查

| 现象 | 排查 |
|---|---|
| App 启动闪退 | 确认 dylib 与主程序同架构（arm64）、已重签、Info.plist 有本地网络描述；看 Crash 日志是否 `dyld` 加载失败 |
| 没有胶囊 | 可能注入到 appex 或 UI 窗口未 attach；看 Console 中 `[Keyhole]` 日志 |
| Hook 未启用 | 目标 App 可能没有通过 lazy symbol pointer 调用 connect，或 fishhook 无法 rebind；看面板 connect hook 行 |
| 探测通过但目标 App 连不上 | 目标 App 可能走 `connectx`/Network.framework 或需要 pairing record；看 connect hook 接管次数 |
| 面板挡触摸 | 检查 `KHOverlayRootView hitTest` 与 window 是否覆盖全屏（这是重点回归项） |

## 通过标准

- Wi-Fi 与个人热点至少各一次 `SUMMARY directReachable=true`。
- 纯蜂窝无热点、飞行模式至少各一次 `directReachable=false` 且原因正确。
- negative control 保持 `expect=NO`。
- 面板所有交互不阻塞宿主 App。
- 目标 App 在关闭 loopback VPN 后能正常使用 62078 相关功能（按目标 App 实际功能验证）。
