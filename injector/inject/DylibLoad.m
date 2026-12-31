//  DylibLoad.m - runs inside the target app (one copy per engine): dlopen a dylib in the app process.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#import "Bridge.h"
#include "Pump.h"

extern int csops(pid_t pid, unsigned int ops, void *addr, size_t size);

// 0 = loaded; otherwise `err` says why.
int rl_load_dylib(const char *path, char *err, size_t errlen) {
    uint64_t p = rl_cstr(path);
    uint64_t h = rl_c("dlopen", 2, p, (uint64_t)(RTLD_NOW | RTLD_GLOBAL));
    if (h) return 0;
    uint64_t e = rl_c("dlerror", 0);
    NSString *s = e ? rl_string(e) : NSLocalizedString(@"dlopen returned NULL", nil);
    if (err && errlen) strlcpy(err, s.UTF8String ?: NSLocalizedString(@"dlopen failed", nil).UTF8String, errlen);
    return -1;
}

// Read-only question about SpringBoard (the process our call pump lives in): does it carry any of the AMFI
// entitlements that let a process load a trust cache or allow a cdhash to execute? csops runs inside SpringBoard
// on its own pid; the answer only goes into the shared scratch file.
extern Pump g_pumpA; extern uint64_t g_inj_sbpid;
int rl_sb_entitlements(char *out, size_t outlen) {
    const size_t N = 0x8000; uint64_t t = 0;
    char *own = pump_scratch(&g_pumpA, N, &t);
    if (!own) { snprintf(out, outlen, "no scratch buffer"); return -1; }
    uint64_t fn = pump_fn("csops");
    if (!fn) { snprintf(out, outlen, "csops is not exported"); return -1; }
    memset(own, 0, N); int r0 = (int)pump_call(&g_pumpA, fn, 4, g_inj_sbpid, 0ull, t, 4ull);
    uint32_t fl = *(uint32_t *)own;
    memset(own, 0, N); int r = (int)pump_call(&g_pumpA, fn, 4, g_inj_sbpid, 7ull, t, (uint64_t)(N - 1));
    if (r) { snprintf(out, outlen, "csops status %d flags 0x%x; entitlements blob: csops returned %d", r0, fl, r); return -1; }
    NSString *blob = [[NSString alloc] initWithBytes:own length:strnlen(own, 1200) encoding:NSUTF8StringEncoding];
    rl_log(@"[APPS] sb: entitlements blob (first 1200 chars): %@", blob ?: @"(not utf8)");
    static const char *keys[] = { "can-load-trust-cache", "can-execute-cdhash", "can-check-trust-cache",
                                  "dynamic-codesigning", "get-task-allow", "oop-jit", "platform-application", "task_for_pid" };
    NSMutableString *s = [NSMutableString stringWithFormat:@"csops status %d flags 0x%x;", r0, fl];
    for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) [s appendFormat:@" %s=%s", keys[i], strstr(own, keys[i]) ? "yes" : "no"];
    snprintf(out, outlen, "%s", s.UTF8String);
    return 0;
}
