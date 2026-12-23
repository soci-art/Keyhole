# Keyhole

English | [中文](README.md)

Keyhole is an injectable iOS `.dylib` plugin that turns [zhosix/ldprobe](https://github.com/zhosix/ldprobe) into a drop-in runtime capability:

- Master switch defaults to off: until it is enabled in the panel, no `connect()` hook is installed or active. Turning it on starts taking over local port 62078 connections.
- Hooks `connect()` inside the target app and rewrites connections to local port `62078` using ldprobe's mapped-IPv6 + `IPV6_BOUND_IF=lo0` + non-P2P source path.
- Adds an in-app floating status UI: a Keyhole pill in the top-right corner opens a panel that shows **probe passed / probe failed**, available interfaces, hook state and the full probe log.
- The probe itself always uses the unhooked `connect()` for its negative control, so an installed hook cannot fake the result.

> Current version: `0.1.0`, source stage, **no Release published yet**. Run the matrix in [docs/TESTING.en.md](docs/TESTING.en.md) on a device before relying on it.

## What it solves

Upstream ldprobe showed that on iOS 26.4+ / 27 a normal sandboxed app can reach its own `lockdownd` (TCP 62078) without a loopback VPN, provided a locally usable, non-loopback, non-point-to-point IPv4 interface exists:

- Wi-Fi (`en0`)
- or `bridge100` (`172.20.10.1/28`), created by Personal Hotspot on cellular-only devices.

Keyhole puts that same path into the target app's socket. The app still calls `connect(127.0.0.1:62078)`; Keyhole replaces it at the libc layer with:

```
socket(AF_INET6, SOCK_STREAM, 0)
IPV6_V6ONLY = 0
IPV6_BOUND_IF = lo0
bind(::ffff:<IPv4 of en0 or bridge100>)
connect(::ffff:0.0.0.0:62078)
```

On success `dup2()` installs the connected socket over the original fd, so the app's later `read` / `write` calls need no changes.

## Boundaries

- **Transport only**. `QueryType` needs no authentication; privileged services such as pairing, installation and backup still require a valid Classic pairing record.
- Cellular-only without Personal Hotspot, Airplane Mode or fully offline leaves no suitable interface and the probe will not pass. That matches ldprobe and is not a bug.
- The hook only intercepts `SOCK_STREAM` connects with `AF_INET`, port 62078, and destination `127.0.0.0/8` or `0.0.0.0`.
- The target app needs Local Network permission (`NSLocalNetworkUsageDescription`; the prompt appears under the target app's name).
- It affects only the app into which Keyhole is injected. It is not a system-wide plugin.

## Build

Requires macOS and Xcode (iphoneos SDK). No Release binary is provided yet.

```bash
./build.sh
```

Outputs:

```
build/Keyhole/libkeyhole.dylib
build/Keyhole/libkeyhole.dylib.sha256
```

Optional environment variables: `OUT`, `CONFIG=Debug`, `MIN_IOS=15.0`, `CODESIGN_IDENTITY`.
The GitHub Actions workflow runs only on manual dispatch (`workflow_dispatch`) and uploads the `Keyhole-dylib` artifact; it does not run on every commit (see `.github/workflows/build.yml`).

## Usage (injection)

1. Open the target IPA in Sideloadly, ESign or Feather.
2. Add `libkeyhole.dylib` to the dylib injection list.
3. Make sure the target app's `Info.plist` contains `NSLocalNetworkUsageDescription`. If it does not, add one (`scripts/inject.sh` handles unsigned IPAs on macOS).
4. Re-sign the whole IPA with the same certificate and install it.
5. Launch the target app and allow Local Network access. A Keyhole pill appears in the top-right corner:
   - Gray "off": the default state; the plugin is not active yet.
   - Tap the pill and turn on the "Master switch" at the top of the panel. Only then is the connect hook enabled and a probe started.
   - Green "probe passed": the current network can reach lockdownd directly.
   - Red "probe failed": open the panel to see why (cellular-only, no hotspot, OS version, permission).
   - Use "Re-probe" at any time and drag the pill to move it. Turning the master switch off immediately returns the hook to pass-through.

Panel fields:

| Field | Meaning |
|---|---|
| Master switch | Off by default; controls the whole plugin (hook and probe) |
| Direct channel | Probe result (passed / failed) |
| Wi-Fi (en0) | Passed / failed / unavailable |
| Personal Hotspot (bridge) | Passed / failed / unavailable |
| connect hook | Whether fishhook is installed; how many 62078 connects it has taken over |
| Candidate interfaces | Interfaces and IPv4 addresses used by the probe |
| View details | Expand the full `TEST ...` / `SUMMARY ...` log; can be copied |

Scripted injection on macOS (requires `insert_dylib` and `codesign`):

```bash
bash scripts/inject.sh --ipa input.ipa --dylib build/Keyhole/libkeyhole.dylib \
  --out Keyhole-injected.ipa --identity "Apple Development: Your Name (XXXXXXXXXX)"
```

If you inject with Sideloadly or a similar tool, this script is not needed.

## Version and status

- `0.1.0` — first source version: hook, probe, in-app panel, build script and CI.
- Not yet verified on a physical device (this repository was generated in an environment without a compiler). See [docs/TESTING.en.md](docs/TESTING.en.md) for the device test matrix.
- See [docs/ARCHITECTURE.en.md](docs/ARCHITECTURE.en.md) for design details.

## License

AGPL-3.0-only. Keyhole is based on zhosix/ldprobe (AGPL-3.0-only) and includes fishhook (BSD-2-Clause). See [LICENSE](LICENSE) and [NOTICE](NOTICE).
