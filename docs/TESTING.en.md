# Testing Keyhole

English | [中文](TESTING.md)

## Current status

- Source contract tests: `python3 tests/test_source.py` passes (55/55).
- Build: performed by the GitHub Actions `Build Keyhole` workflow on macOS with the iphoneos SDK. If CI fails, fix compilation first.
- **Physical-device behavior has not been verified yet.** Keyhole was generated in an iOS environment without a compiler. The hook and probe follow upstream ldprobe closely, but must be confirmed on a device. Each item below has a result box to fill in.

## Build output

```bash
./build.sh
ls -l build/Keyhole/libkeyhole.dylib
```

CI output is under GitHub Actions -> `Build Keyhole` run -> Artifacts -> `Keyhole-dylib`.

## Installation

Option A: Sideloadly, ESign or Feather

1. Open the target IPA.
2. Inject `libkeyhole.dylib`.
3. Confirm the target app's `Info.plist` has `NSLocalNetworkUsageDescription`; add it if missing.
4. Re-sign with the same certificate and install.

Option B: `scripts/inject.sh` (requires macOS and `insert_dylib`)

```bash
bash scripts/inject.sh --ipa input.ipa --dylib build/Keyhole/libkeyhole.dylib \
  --out Keyhole-unsigned.ipa
# Import into Sideloadly/ESign/Feather for signing, or pass --identity to sign directly.
```

## Test matrix

### 0. Master switch (off by default)

| Step | Expected | Actual |
|---|---|---|
| Install and launch the target app for the first time | The top-right pill is gray and says "off"; the panel switch is off; Console logs `enabled=0, connect hook installed=0` | ☐ |
| Let the target app connect to local 62078 while off | The original connect is used; Keyhole does not rewrite it (hook not installed) | ☐ |
| Turn on the "Master switch" in the panel | Pill changes to "probing"; hook is installed and enabled; one probe runs automatically | ☐ |
| Turn off the switch | Pill returns to "off"; hook immediately passes through and stops taking over new connections | ☐ |
| Kill and relaunch the app | The previous switch state persists; first launch defaults to off | ☐ |

Device: ______  iOS: ______  Target app: ______  Network: ______

### 1. Wi-Fi

| Step | Expected | Actual |
|---|---|---|
| Open the app and allow Local Network access | Keyhole pill appears top-right; text changes from "probing" to "probe passed" | ☐ |
| Open the panel | Headline "probe passed"; direct channel = passed; Wi-Fi (en0) = passed; candidate interfaces include `en0 <ip>` | ☐ |
| View details | A TEST line with `SUMMARY directReachable=true` and `expect=YES` exists | ☐ |
| Negative control in details | `LD v4 127.0.0.1 <- no src (sandbox)` reports `expect=NO` (proves the probe was not faked by the hook) | ☐ |
| Target app uses local 62078 | Works without a loopback VPN; the connect hook field shows a takeover count that increases | ☐ |

### 2. Cellular with Personal Hotspot

| Step | Expected | Actual |
|---|---|---|
| Disable Wi-Fi, enable cellular and Personal Hotspot | `bridge100` appears; pill says "probe passed"; hotspot row = passed | ☐ |
| Disable Personal Hotspot | Panel says "probe failed"; details point to `pdp` / no candidate interface | ☐ |

### 3. Cellular without Personal Hotspot

| Step | Expected | Actual |
|---|---|---|
| Disable Wi-Fi and Personal Hotspot; keep cellular | Probe fails; reason mentions `pdp_ip` / Personal Hotspot | ☐ |

### 4. Airplane Mode / fully offline

| Step | Expected | Actual |
|---|---|---|
| Enable Airplane Mode and re-probe | Probe fails; message says there is no usable IPv4 address | ☐ |

### 5. Permission denied

| Step | Expected | Actual |
|---|---|---|
| Deny Local Network permission, then reinstall/re-probe | Probe fails; panel mentions Local Network permission | ☐ |

### 6. UI interaction

| Step | Expected | Actual |
|---|---|---|
| Drag the pill left or to the bottom, kill and relaunch the app | Position is preserved | ☐ |
| Drag the pill toward the status bar or bottom edge | Stays inside the safe area | ☐ |
| Tap the host app outside an open panel | Touch passes through; host UI works | ☐ |
| Rotate portrait / landscape | Panel and pill remain on screen | ☐ |
| Tap "Re-probe" | Button dims, probing state appears, then result returns | ☐ |
| Tap "View details" / "Hide details" | Log expands/collapses; panel height changes without overflow | ☐ |
| Tap "Copy log" | Clipboard contains the full log; button briefly shows "copied" | ☐ |
| Open the panel while the host app is typing | Host keyboard and focus are not stolen | ☐ |

### 7. Lifecycle

| Step | Expected | Actual |
|---|---|---|
| First launch | Automatic probe within 0.8s; no manual tap needed | ☐ |
| Background for 10s, then foreground | Automatic re-probe (snapshot older than 5s) | ☐ |
| Leave the panel open for 10s, then tap re-probe | Updates normally; no overlapping probes | ☐ |
| Load in an app extension (if injected) | No UI and no hook installed | ☐ |

## Log comparison

Compare the panel log or `Library/Caches/Keyhole/last-probe.txt` against ldprobe's `Documents/probe.txt`:

- Both should contain `SUMMARY directReachable=... wifiDirect=... hotspotBridgeDirect=... otherDirect=... nonP2P=... cellularP2P=... tunnels=...`.
- Under the same network, `directReachable` should match.
- Keyhole omits the echo listener, IPv6 diagnostics and capability sections; they do not affect the `directReachable` conclusion.

## Troubleshooting

| Symptom | Check |
|---|---|
| App crashes at launch | Confirm the dylib is arm64, re-signed, and the Info.plist has the Local Network description. Check whether the crash log shows a dyld load failure |
| No pill | Injection may have targeted an appex, or the overlay window did not attach. Look for `[Keyhole]` lines in Console |
| Hook not enabled | The target app may not call `connect` through a lazy symbol pointer, or fishhook could not rebind it. Check the connect hook row |
| Probe passes but the target app cannot connect | The app may use `connectx` / `Network.framework` or need a pairing record. Check the hook takeover count |
| Panel blocks touches | Check `KHOverlayRootView hitTest` and whether the window covers the screen. This is a key regression test |

## Pass criteria

- At least one `SUMMARY directReachable=true` on Wi-Fi and one on Personal Hotspot.
- At least one `directReachable=false` on cellular-only without hotspot and in Airplane Mode, each with the correct reason.
- Negative control remains `expect=NO`.
- No panel interaction blocks the host app.
- The target app's 62078 functionality works with loopback VPN disabled.
