//  DylibLoad.m - runs inside the target app (one copy per engine): dlopen a dylib in the app process.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#import "Bridge.h"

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
