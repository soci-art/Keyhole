# Keyhole 0.1.0 Release Notes

English | [中文](RELEASE_NOTES.md)

> Status: draft. No GitHub Release has been created yet. Use this text for the first release; the Chinese version is in the other file.

## Highlights

- Packages ldprobe's VPN-free `lockdownd` transport as an injectable plugin, `libkeyhole.dylib`.
- Hooks `connect()` inside the target app and takes over local port 62078 connections without changing the target app's source code.
- Adds a master switch at the top of the panel, off by default; turning it on enables the hook and probing.
- Adds an in-app floating pill and status panel that show "probe passed" or "probe failed" directly, plus the interface list, hook takeover count, re-probe, detail log and copy-log actions.
- The probe always uses the unhooked original connection, so its negative control cannot be faked by the hook.

## Installation

1. Open the target IPA in Sideloadly, ESign or Feather.
2. Inject `libkeyhole.dylib`.
3. Make sure the target app declares the Local Network usage description `NSLocalNetworkUsageDescription`.
4. Re-sign the whole IPA with the same certificate and install it.

## Scope

- Intended for iOS 26.4 and later devices with a usable Wi-Fi or Personal Hotspot address.
- Cellular-only without Personal Hotspot, Airplane Mode or a fully offline device will not pass the probe.
- Provides transport connectivity only; it does not bypass pairing records, authentication or privileged services.
- Applies only to the app into which the plugin is injected.

## Verification status

- Source contract tests: passing.
- Automated build: performed by CI on macOS with the iPhoneOS SDK.
- Physical-device functionality: not yet verified. Complete the matrix in `docs/TESTING.en.md` before relying on it in production.

## License

AGPL-3.0-only, including fishhook under BSD-2-Clause. See `LICENSE` and `NOTICE`.
