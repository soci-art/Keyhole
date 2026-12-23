# Keyhole 0.1.0 发行说明

中文 | [English](RELEASE_NOTES.en.md)

> 状态：草稿。当前尚未创建 GitHub Release；首次发布时使用本文案，英文版见另一份文件。

## 重点

- 把 ldprobe 的无 VPN `lockdownd` 直连能力做成可注入插件 `libkeyhole.dylib`。
- 目标 App 进程内 hook `connect()`，自动接管本机 62078 连接，不改目标 App 源码。
- 面板顶部提供总开关，默认关闭；打开后才安装并启用 hook 与探测。
- App 内悬浮胶囊与状态面板，直接显示“探测通过”或“探测未通过”，并提供接口列表、Hook 接管次数、重新探测、详情日志与复制日志。
- 探测始终走未 hook 的原始连接，negative control 不会被 Hook 伪造。

## 安装

1. 在 Sideloadly、ESign 或 Feather 中打开目标应用安装包。
2. 注入 `libkeyhole.dylib`。
3. 确认目标应用已配置本地网络权限说明 `NSLocalNetworkUsageDescription`。
4. 使用同一张证书重签整个安装包并安装。

## 适用范围

- 适用于 iOS 26.4 及以上系统中，存在可用 Wi-Fi 或个人热点地址的设备。
- 纯蜂窝且未开启个人热点、飞行模式或完全离线时，探测不会通过。
- 仅解决传输层连通性，不绕过配对记录、认证或特权服务。
- 只对注入该插件的应用生效。

## 验证状态

- 源码契约测试：通过。
- 自动构建：由持续集成在 macOS 与 iPhoneOS SDK 上完成。
- 真机功能：尚未验证。请按 `docs/TESTING.md` 完成测试后再用于正式场景。

## 许可

本项目采用 AGPL-3.0-only 许可，包含 BSD-2-Clause 许可的 fishhook。详见 `LICENSE` 与 `NOTICE`。
