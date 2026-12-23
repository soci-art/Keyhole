# 更新日志

中文 | [English](CHANGELOG.en.md)

## 0.1.0 — 2026-12-23

- 首个源码版本（尚未创建 GitHub Release）。
- `libkeyhole.dylib`：基于 fishhook 的 `connect()` 重定向，接管本机 62078 连接；面板“总开关”默认关闭，打开后才安装并启用。
- 与 ldprobe 对齐的探测流程：mapped IPv6 + `IPV6_BOUND_IF=lo0` + 非点对点源地址，并保留未 hook 的 negative control。
- App 内悬浮界面：可拖动胶囊、总开关、通过/未通过面板、详情日志、重新探测、复制日志。
- 精简面板为“直连通道 / 网络接口 / 连接接管”三项，去掉多余提示，界面更干净。
- 探测与 hook 增加以 Wi-Fi/热点接口本身作为 `IPV6_BOUND_IF` 的候选路径，用于排查 iOS 27.2 的 lockdownd 重置。
- 修复面板 UIScrollView 安全区/布局循环导致的主线程卡死与 0x8BADF00D 看门狗终止（SideStore iOS 27.2 真机报告）。
- 修复悬浮窗吞掉宿主 App 全部触摸的问题：只有胶囊和展开的面板参与命中测试。
- 修复挂载悬浮窗时 `UIWindowDidBecomeVisibleNotification` 重入导致的递归栈溢出（SideStore 0.7.0 真机报告）。
- 构建脚本、持续集成工作流、IPA 注入脚本与源码契约测试。
