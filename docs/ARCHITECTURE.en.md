# Architecture

English | [中文](ARCHITECTURE.md)

## Goal

Turn ldprobe's VPN-free `lockdownd` path from a standalone diagnostic app into an injectable runtime capability:

1. Any `connect(127.0.0.1:62078)` inside the target app is redirected through ldprobe's socket path.
2. The target app gets a visible status UI that answers "does the probe pass right now?" using a real probe.
3. The probe itself always uses the unhooked `connect()`, so it cannot validate itself.

## Components

| File | Responsibility |
|---|---|
| `Sources/Keyhole/Keyhole.m` | Singleton controller, constructor bootstrap, probe queue, notifications, version |
| `Sources/Keyhole/KeyholeHook.m` | fishhook `connect` replacement, interface candidate selection, socket reroute, counters |
| `Sources/Keyhole/KeyholeProbe.m` | ldprobe-compatible probe sequence and logging |
| `Sources/Keyhole/KeyholeUI.m` | Separate pass-through `UIWindow`, pill, panel and detail log |
| `Sources/Keyhole/Keyhole.h` | Public API and snapshot model |
| `Sources/ThirdParty/fishhook/` | Facebook fishhook (BSD-2-Clause) |

## Startup sequence

```
dylib constructor
  └─ [Keyhole shared] start
       ├─ skip non-main app bundles ending in .appex
       ├─ read persisted master switch (default NO)
       ├─ install and enable the connect hook only if the switch is YES
       ├─ observe didFinishLaunching / didBecomeActive
       └─ main async
            ├─ KeyholeUI install() (pill entry is shown even while off)
            ├─ first probe after 0.8s only if the switch is YES
            └─ attach overlay when UIScene / UIWindow appears
```

Startup never waits on the network and never blocks the main thread. Probes run on the private serial queue `com.sociart.keyhole.probe`. UI updates and notifications are delivered on the main queue.

## Hook path

`KHConnectHook` first checks the runtime gate `g_hook_enabled`; while off, every connect passes straight through. When enabled, it handles a connect only when all of these hold:

- `sa_family == AF_INET`
- `sin_port == htons(62078)`
- destination is in `127.0.0.0/8` or is `0.0.0.0`
- the original fd has `SO_TYPE == SOCK_STREAM`

Every other call goes straight to the saved libc `connect`.

When the conditions match:

1. `getifaddrs()` enumerates IPv4 interfaces and filters out loopback, point-to-point, `utun*`, `ipsec*` and `pdp*`. Candidates are ordered `en0`, then `bridge*`, then everything else.
2. For each candidate:
   - `socket(AF_INET6, SOCK_STREAM, 0)`
   - `IPV6_V6ONLY = 0`
   - `IPV6_BOUND_IF = if_nametoindex("lo0")`
   - copy common socket options from the original fd (`SO_NOSIGPIPE`, keepalive, buffer sizes, timeouts, `TCP_NODELAY`, and related options)
   - two target shapes matching ldprobe's accepted positive cases:
     - Shape B (preferred): `bind(::ffff:<candidate IPv4>)`, connect `::ffff:0.0.0.0:62078`
     - Shape A (fallback): no source bind, connect `::ffff:<candidate IPv4>:62078`
   - If the caller's fd is non-blocking and `connect` returns `EINPROGRESS`: immediately `dup2` the connecting socket over the original fd and return `-1` / `EINPROGRESS`, preserving the caller's non-blocking semantics; the caller waits with `poll/select` as usual.
   - If the caller's fd is blocking: `poll` for up to 1200 ms, check `SO_ERROR`, restore the original `O_NONBLOCK` / `FD_CLOEXEC` state on success, install the socket with `dup2(newfd, originalFD)`, and close the temporary fd.
3. If every candidate fails, leave the original fd untouched, fall back to the original `connect`, and increment the `fallback` / `rerouteFailure` counters.

Keyhole hooks `connect` rather than `socket` because the address family is fixed at `socket()` time; only at `connect()` can it create a fresh `AF_INET6` dual-stack socket and `dup2()` it over the original fd so later `read` / `write` calls work unchanged.

### Why the original fd is preserved

The caller may have configured timeouts, `SO_NOSIGPIPE` or non-blocking mode before connect. Keyhole:

- copies common socket options first;
- leaves the original fd untouched while connecting;
- replaces it atomically only after a successful connect;
- keeps the original fd usable for fallback when rerouting fails;
- sends already-connected, listening or specifically bound sockets straight to the original `connect` so semantics such as `EISCONN` are preserved.

Note: `dup2` replaces the file description behind the descriptor. It does not migrate existing kqueue registrations or `dup()` aliases of the old fd. Keyhole replaces only during connect, before any data transfer, so this is controlled, but it is not a full preservation of every kernel socket state.

## Probe path

`KHPerformProbe()` follows the VPN-free portion of upstream `runProbes()`:

1. Read IPv4 interfaces and classify them as non-P2P, cellular P2P or tunnel.
2. Take up to three non-P2P candidates and run two positive attempts for each:
   - `LD map <if>IP <- no src lo0`: destination `::ffff:<if ip>`, `IPV6_BOUND_IF=lo0`
   - `LD map 0.0.0.0 <- src <if> lo0`: destination `::ffff:0.0.0.0`, source bound to `<if ip>`, `IPV6_BOUND_IF=lo0`
3. Send a 4-byte big-endian length followed by a `QueryType` plist, read a complete frame using the length prefix, and require `com.apple.mobile.lockdown` in the response body.
4. Run one loopback-source diagnostic and one `127.0.0.1:62078` negative control.
5. Emit the upstream-compatible summary: `SUMMARY directReachable=... wifiDirect=... hotspotBridgeDirect=... otherDirect=... nonP2P=... cellularP2P=... tunnels=...`.

All connects call `KHRealConnect()`, which invokes the original function saved by fishhook (or `dlsym(RTLD_DEFAULT, "connect")`). Even with the hook installed, the negative control cannot be rewritten by Keyhole, so the probe result is trustworthy.

The log is written to `Library/Caches/Keyhole/last-probe.txt` and shown under "View details" in the panel.

## UI

- `KHOverlayWindow`: a separate `UIWindow` attached to the active `UIWindowScene`, with `windowLevel = UIWindowLevelAlert + 5` and `canBecomeKeyWindow = NO`, so it does not steal keyboard or focus from the host app.
- `KHOverlayRootView`: `hitTest` returns `nil` when the root view itself is hit, so transparent areas do not intercept host touches. Only the pill and the panel receive events.
- The pill starts at the top-right inside the safe area, can be dragged, and stores its normalized position in `NSUserDefaults` under `com.sociart.keyhole.pill.*`. While the master switch is off, the pill shows a gray "off" state and remains visible as the entry point.
- The "Master switch" at the top of the panel defaults to off and persists in `com.sociart.keyhole.enabled`. Turning it on installs and enables the hook and starts a probe; turning it off returns the hook to pass-through immediately.
- The panel uses `UIBlurEffectStyleSystemChromeMaterialDark`, sizes itself to its content up to 360 pt wide.
- Status colors: green = passed, red = failed, orange = probing, gray = unknown or unavailable.
- Opening a panel with a snapshot older than 10 seconds triggers a re-probe; returning to the foreground with a snapshot older than 5 seconds also triggers one.

## Known limitations

- Only `connect` is hooked. `connectx` and internal `Network.framework` paths are not intercepted; apps using `NWConnection` to local port 62078 need separate verification. The current target is BSD socket clients.
- A blocking `connect` can wait up to 1200 ms per candidate per shape in the worst case. Local port 62078 normally answers immediately, but a pathological network state slows the calling thread.
- `dup2` does not migrate existing kqueue registrations or `dup()` aliases of the old fd. Replacement happens only during connect and is not suited to sockets already doing I/O.
- The target app needs `NSLocalNetworkUsageDescription` and must be granted Local Network access.
- Cellular-only without Personal Hotspot, no Wi-Fi, or Airplane Mode cannot work, matching ldprobe.
- The hook does not bypass pairing records, authentication or privileged services.
- `KHOverlayWindow` attaches to one scene; on multi-scene iPad apps the overlay appears in the active scene.

## License

Upstream ldprobe is AGPL-3.0-only, and Keyhole is a derivative work under the same license. fishhook is BSD-2-Clause; see `Sources/ThirdParty/fishhook/LICENSE`.
