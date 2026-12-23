# Changelog

English | [中文](CHANGELOG.md)

## 1.0.0 — 2026-12-23

- First source version (no GitHub Release yet).
- `libkeyhole.dylib`: fishhook-based `connect()` reroute for local port 62078 connections.
- ldprobe-compatible probe using mapped IPv6, `IPV6_BOUND_IF=lo0` and a non-point-to-point source address, with an unhooked negative control.
- In-app overlay: draggable pill, pass/fail panel, detail log, re-probe and copy-log actions.
- Build script, CI workflow, IPA injection helper and source contract tests.
