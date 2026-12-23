# Changelog

English | [中文](CHANGELOG.md)

## 0.1.0 — 2026-12-23

- First source version (no GitHub Release yet).
- `libkeyhole.dylib`: fishhook-based `connect()` reroute for local port 62078 connections; the panel master switch defaults to off and enables it only when turned on.
- ldprobe-compatible probe using mapped IPv6, `IPV6_BOUND_IF=lo0` and a non-point-to-point source address, with an unhooked negative control.
- In-app overlay: draggable pill, master switch, pass/fail panel, detail log, re-probe and copy-log actions.
- Simplified the panel to three rows: direct channel, network interface and connect takeover; removed extra hint copy for a cleaner look.
- Probe and hook now also try binding `IPV6_BOUND_IF` to the Wi-Fi/hotspot interface itself, to diagnose lockdownd resets on iOS 27.2.
- Fixed a UIScrollView safe-area/layout loop in the panel that stalled the main thread and triggered a 0x8BADF00D watchdog kill (SideStore iOS 27.2 device report).
- Fixed the overlay swallowing every host-app touch: only the pill and an open panel participate in hit testing.
- Fixed a recursive stack overflow from a re-entrant `UIWindowDidBecomeVisibleNotification` during overlay attach (SideStore 0.7.0 device crash report).
- Build script, CI workflow, IPA injection helper and source contract tests.
