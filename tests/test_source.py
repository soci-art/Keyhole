#!/usr/bin/env python3
"""Static contract checks for Keyhole.

These do not replace on-device testing. They catch the mistakes that are easy
to make without a Mac: dropping the mapped-IPv6 path, letting the hook affect
probe negative controls, breaking overlay pass-through, or missing a source
from build.sh.
"""

from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "Sources" / "Keyhole"
HOOK = (SRC / "KeyholeHook.m").read_text()
PROBE = (SRC / "KeyholeProbe.m").read_text()
MANAGER = (SRC / "Keyhole.m").read_text()
UI = (SRC / "KeyholeUI.m").read_text()
BUILD = (ROOT / "build.sh").read_text()
HEADER = (SRC / "Keyhole.h").read_text()

checks: list[tuple[str, bool, str]] = []


def check(name: str, condition: bool, detail: str = "") -> None:
    checks.append((name, condition, detail))


# --- Hook: must match ldprobe's mapped-IPv6 + lo0 + non-P2P source path ---
check("hook uses port 62078", "62078" in HOOK)
check("hook creates AF_INET6 socket", "socket(AF_INET6, SOCK_STREAM, 0)" in HOOK)
check("hook disables IPV6_V6ONLY", "IPV6_V6ONLY" in HOOK and "v6Only = 0" in HOOK)
check("hook binds interface with IPV6_BOUND_IF", "IPV6_BOUND_IF" in HOOK and "if_nametoindex(interfaceName)" in HOOK and '"lo0"' in HOOK)
check("hook maps IPv4 source into ::ffff:", "KHMapIPv4" in HOOK and "s6_addr[10] = 0xff" in HOOK)
check("hook connects mapped ANY 0.0.0.0", "target.sin6_port = htons(KH_LOCKDOWN_PORT)" in HOOK and "KHMapIPv4(destination)" in HOOK)
check("hook preserves descriptor with dup2", "dup2(fd, originalFD)" in HOOK)
check("hook preserves non-blocking EINPROGRESS semantics", "nonBlockingCaller" in HOOK and "return 1;" in HOOK and "errno = EINPROGRESS" in HOOK)
check("hook avoids rerouting already-bound sockets", "KHSocketHasExistingBinding" in HOOK and "getpeername" in HOOK)
check("hook tries ldprobe and interface-bound shapes", "case 0:" in HOOK and "case 1:" in HOOK and "candidates[i].name" in HOOK and "KHGetPreferredConnectShape" in HOOK)
check("hook restores original flags", "originalStatusFlags" in HOOK and "fcntl(fd, F_SETFL, originalStatusFlags)" in HOOK)
check("hook only intercepts non-P2P candidates", '"pdp"' in HOOK and '"utun"' in HOOK and "IFF_POINTOPOINT" in HOOK)
check("hook falls back to real connect", "KHCallRealConnect(fd, address, length)" in HOOK)
check("hook is gated off by default", "g_hook_enabled = 0" in HOOK and "KHIsConnectHookEnabled" in HOOK)
check("hook uses fishhook rebind_symbols", "rebind_symbols(rebindings, 1)" in HOOK and '"connect"' in HOOK)
check("hook has recursion-safe real connect", "dlsym(RTLD_DEFAULT, \"connect\")" in HOOK)

# --- Probe: must mirror ldprobe's positives and not be fooled by the hook ---
check("probe sends QueryType", "QueryType" in PROBE)
check("probe expects lockdown marker", "com.apple.mobile.lockdown" in PROBE)
check("probe uses KHRealConnect (unhooked)", "KHRealConnect(fd" in PROBE and "connect(fd," not in PROBE)
check("probe tests mapped target source", '"::ffff:0.0.0.0"' in PROBE and 'stringByAppendingString:item.ip' in PROBE)
check("probe sets IPV6_BOUND_IF on lo0", "IPV6_BOUND_IF" in PROBE)
check("probe keeps upstream summary keys",
      all(k in PROBE for k in [
          "directReachable=", "wifiDirect=", "hotspotBridgeDirect=",
          "otherDirect=", "nonP2P=", "cellularP2P=", "tunnels=",
      ]))
check("probe limits candidates to 3 like upstream", "MIN(nonP2P.count, (NSUInteger)3)" in PROBE)
check("probe tests interface-bound shapes for newer iOS", "bindInterface" in PROBE and "LD map %@IP <- src %@ %@" in PROBE and "LD map 0.0.0.0 <- src %@ %@" in PROBE)
check("probe records preferred working shape", "KHSetPreferredConnectShape(preferredShape)" in PROBE)
check("probe has pure-cellular failure reason", "pdp_ip" in PROBE and "个人热点" in PROBE)
check("probe stores last log in Caches", "NSCachesDirectory" in PROBE and "last-probe.txt" in PROBE)
check("probe does not use hook for negative control", "sandbox port 62078 negative control" in PROBE)

# --- Manager ---
check("manager installs hook on demand", "KHInstallConnectHook()" in MANAGER and "setMasterEnabled:" in MANAGER)
check("manager master switch defaults to persisted bool (default NO)", "boolForKey:KeyholeEnabledDefaultsKey" in MANAGER and "KeyholeEnabledDefaultsKey = @\"com.sociart.keyhole.enabled\"" in MANAGER)
check("manager skips app extensions", '"appex"' in MANAGER)
check("manager runs probe off main queue", "dispatch_async(self.probeQueue" in MANAGER)
check("manager posts finish on main", "KeyholeProbeDidFinishNotification" in MANAGER)
check("version is 0.1.0", 'KeyholeVersionString = @"0.1.0"' in MANAGER)
check("public header exposes pass/fail snapshot", "directReachable" in HEADER and "statusTitle" in HEADER)

# --- UI ---
check("UI shows pass/fail words", "探测通过" in UI and "探测未通过" in UI)
check("UI has default-off master switch", "总开关" in UI and "UISwitch" in UI and "setOn:NO" in UI)
check("UI shows disabled state", "已关闭" in UI and "总开关默认关闭" in UI)
check("UI shows probing state", "正在探测" in UI)
check("UI has detail log toggle", "查看详情" in UI and "收起详情" in UI)
check("overlay root is touch pass-through", "isDescendantOfView:self.pillView" in UI and "isDescendantOfView:self.panelView" in UI)
check("overlay window hitTest only accepts pill/panel", "overlayRoot.pillView" in UI and "overlayRoot.panelView" in UI and "return nil;" in UI)
check("overlay window does not steal key", "canBecomeKeyWindow" in UI and "return NO;" in UI)
check("overlay attaches to window scene", "initWithWindowScene:scene" in UI)
attach_pos=UI.find("self.window = window;")
hidden_pos=UI.find("window.hidden = NO;")
check("overlay publishes window before making it visible (no re-entrant attach recursion)", attach_pos != -1 and hidden_pos != -1 and attach_pos < hidden_pos and "self.attaching = YES" in UI and "if (self.attaching)" in UI)
check("UI observes probe notifications", "KeyholeProbeDidStartNotification" in UI and "KeyholeProbeDidFinishNotification" in UI)
check("UI re-runs probe when opening stale panel", "age > 10.0" in UI)
check("UI includes hook redirect counter", "rerouteAttemptCount" in UI)
check("panel avoids UIScrollView safe-area layout loop", "UIScrollView *scrollView" not in UI and "layoutPanelIfNeeded" not in UI)
check("UI has no hard-coded LAN address", not re.search(r"192\.168\.\d+\.\d+|172\.20\.10\.", UI))

# --- Build / packaging ---
for source in ["Keyhole.m", "KeyholeHook.m", "KeyholeProbe.m", "KeyholeUI.m"]:
    check(f"build includes {source}", source in BUILD, source)
check("build links fishhook", "fishhook.c" in BUILD)
check("build targets iphoneos", "--sdk iphoneos" in BUILD)
check("build outputs libkeyhole.dylib", "libkeyhole.dylib" in BUILD)
check("license is AGPL-3.0", "GNU AFFERO GENERAL PUBLIC LICENSE" in (ROOT / "LICENSE").read_text().upper())
check("NOTICE mentions ldprobe and fishhook", (ROOT / "NOTICE").exists() and "ldprobe" in (ROOT / "NOTICE").read_text() and "fishhook" in (ROOT / "NOTICE").read_text())

failed = 0
for name, ok, detail in checks:
    print(("PASS " if ok else "FAIL ") + name + (f" ({detail})" if detail and not ok else ""))
    if not ok:
        failed += 1

print(f"\n{len(checks) - failed}/{len(checks)} checks passed")
sys.exit(1 if failed else 0)
