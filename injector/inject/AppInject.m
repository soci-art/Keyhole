//  AppInject.m - see AppInject.h.
#import "AppInject.h"
#include <signal.h>
#include <string.h>
#import "Bridge.h"
#import "Kernel.h"
#import "Prefs.h"
#import "Script.h"
#import "Sources.h"
#import "DylibStore.h"
#include "Pump.h"
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <objc/message.h>

extern void app_log(const char *line);
@implementation TargetApp
@end

// ---------------- the engines ----------------
#define ENGINE(n) \
    extern void ae##n##_inject_set_target(NSString *, NSString *, NSString *, int); extern int ae##n##_inject_bootstrap(void), ae##n##_inject_app_channel(void), ae##n##_rl_start(void), ae##n##_g_rl_ready, ae##n##_g_inj_armed; \
    extern void ae##n##_script_set_active(NSString *, BOOL); extern BOOL ae##n##_script_is_running(NSString *); extern NSString *ae##n##_script_eval(NSString *), *ae##n##_rl_hook_stats(void); extern dispatch_queue_t ae##n##_rl_tweak_queue(void); extern int ae##n##_inj_target_alive(void); \
    extern int ae##n##_rl_load_dylib(const char *, char *, size_t);
ENGINE(1) ENGINE(2) ENGINE(3)
typedef struct {
    void (*set_target)(NSString *, NSString *, NSString *, int); int (*bootstrap)(void), (*channel)(void), (*start)(void), *ready, *armed;
    void (*set_active)(NSString *, BOOL); BOOL (*is_running)(NSString *); NSString *(*eval)(NSString *), *(*stats)(void); int (*alive)(void);
    int (*load_dylib)(const char *, char *, size_t);
    __unsafe_unretained NSString *bundle; int used;
} engine;
#define E(n) { ae##n##_inject_set_target, ae##n##_inject_bootstrap, ae##n##_inject_app_channel, ae##n##_rl_start, &ae##n##_g_rl_ready, &ae##n##_g_inj_armed, ae##n##_script_set_active, ae##n##_script_is_running, ae##n##_script_eval, ae##n##_rl_hook_stats, ae##n##_inj_target_alive, ae##n##_rl_load_dylib, nil, 0 }
static engine gE[] = { E(1), E(2), E(3) };

// Read-only question about SpringBoard (the process the bootstrap built the call pump in): does it carry any of
// the AMFI entitlements that let a process load a trust cache or allow a cdhash to execute? csops runs inside
// SpringBoard on its own pid (the plain, non-engine pump is the one inject_bootstrap() built). Nothing is written
// outside the shared scratch file.
extern Pump g_pumpA; extern uint64_t g_inj_sbpid;
extern int csops(pid_t pid, unsigned int ops, void *addr, size_t size);
static int sb_errno(void) {         // the errno of a call inside SpringBoard: __error() is its thread-local pointer
    uint64_t errfn = pump_fn("__error"), memcpyfn = pump_fn("memcpy");
    if (!errfn || !memcpyfn) return -1;
    uint64_t ep = pump_call(&g_pumpA, errfn, 0);
    if (!ep) return -1;
    uint64_t t = 0; char *own = pump_scratch(&g_pumpA, 8, &t);
    if (!own) return -1;
    memset(own, 0, 8);
    if ((uint64_t)pump_call(&g_pumpA, memcpyfn, 3, t, ep, 4ull) != t) return -1;
    return *(int *)own;
}
static void sb_entitlements(void) {
    const size_t N = 0x8000; uint64_t t = 0;
    char *own = pump_scratch(&g_pumpA, N, &t);
    if (!own) { rl_log(@"[APPS] SpringBoard entitlements: the SpringBoard pump is not up"); return; }
    uint64_t fn = pump_fn("csops");
    if (!fn) { rl_log(@"[APPS] SpringBoard entitlements: csops is not exported"); return; }
    memset(own, 0, N); int r0 = (int)pump_call(&g_pumpA, fn, 4, g_inj_sbpid, 0ull, t, 4ull);
    uint32_t fl = *(uint32_t *)own;
    static const char *keys[] = { "can-load-trust-cache", "can-execute-cdhash", "can-check-trust-cache",
                                  "dynamic-codesigning", "get-task-allow", "oop-jit", "platform-application", "task_for_pid" };
    NSMutableString *s = [NSMutableString stringWithFormat:@"csops status %d flags 0x%x;", r0, fl];
    static const unsigned ops[2] = { 7, 11 };   // 7: XML entitlements blob; 11: DER entitlements blob
    for (int k = 0; k < 2; k++) {
        memset(own, 0, N);
        int r = (int)pump_call(&g_pumpA, fn, 4, g_inj_sbpid, (uint64_t)ops[k], t, (uint64_t)(N - 1));
        if (r) { [s appendFormat:@" blob(%u) failed, errno %d;", ops[k], sb_errno()]; continue; }
        NSString *blob = [[NSString alloc] initWithBytes:own length:strnlen(own, 1200) encoding:NSUTF8StringEncoding];
        rl_log(@"[APPS] sb: entitlements blob(%u) (first 1200 chars): %@", ops[k], blob ?: @"(not utf8)");
        [s appendFormat:@" blob(%u) ok;", ops[k]];
        for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) [s appendFormat:@" %s=%s", keys[i], strstr(own, keys[i]) ? "yes" : "no"];
    }
    rl_log(@"[APPS] SpringBoard entitlements: %@", s);
}
enum { NE = sizeof gE / sizeof *gE };
static engine *gNow; static BOOL gBusy;
static engine *engine_of(NSString *bundle) { for (int i = 0; i < NE; i++) if (gE[i].bundle && *gE[i].ready && [gE[i].bundle isEqualToString:bundle] && gE[i].alive()) return &gE[i]; return NULL; }
BOOL app_is_running_tweaks(NSString *bundle) { return engine_of(bundle) != NULL; }

// ---------------- what SpringBoard knows about the apps ----------------
@interface NSObject (AppInjectRemote)
+ (id)defaultWorkspace; - (NSArray *)allInstalledApplications; + (id)applicationProxyForIdentifier:(NSString *)i;
- (NSString *)applicationIdentifier; - (NSString *)localizedName; - (NSString *)bundleExecutable; - (NSURL *)bundleURL; - (NSURL *)dataContainerURL; - (NSString *)applicationType;
+ (id)sharedInstance; - (id)applicationWithBundleIdentifier:(NSString *)i; - (id)processState; - (int)pid;
- (BOOL)launchApplicationWithIdentifier:(NSString *)i suspended:(BOOL)s;
@end
static TargetApp *describe(id proxy) {
    NSString *bundle = [proxy applicationIdentifier], *exe = [proxy bundleExecutable]; if (!bundle.length || !exe.length) return nil;
    TargetApp *a = [TargetApp new]; a.bundle = bundle; a.executable = exe; a.name = [proxy localizedName] ?: bundle; return a;
}
static void locations(TargetApp *a) {       // the two paths, asked for only when they are needed
    id proxy = [(id)rl_getClass("LSApplicationProxy") applicationProxyForIdentifier:a.bundle];
    NSString *(^path)(id) = ^NSString *(id url) { NSString *p = url ? ((NSString *(*)(id, SEL))objc_msgSend)(url, @selector(path)) : nil; return p.length && ![p hasPrefix:@"/private"] ? [@"/private" stringByAppendingString:p] : p; };
    a.path = path([proxy bundleURL]); a.container = path([proxy dataContainerURL]);
}
NSArray<TargetApp *> *app_list(void) {
    if (!g_rl_ready) return @[]; NSMutableArray *out = [NSMutableArray array];
    @try { for (id p in [[(id)rl_getClass("LSApplicationWorkspace") defaultWorkspace] allInstalledApplications]) {
            if (![[p applicationType] isEqualToString:@"User"]) continue;
            TargetApp *a = describe(p); if (a && ![a.bundle isEqualToString:NSBundle.mainBundle.bundleIdentifier]) [out addObject:a]; }
    } @catch (id e) { rl_log(@"[APPS] list of apps: %@", e); }
    return [out sortedArrayUsingComparator:^NSComparisonResult(TargetApp *x, TargetApp *y) { return [x.name localizedCaseInsensitiveCompare:y.name]; }];
}
static int pid_of(NSString *bundle) {
    @try { id state = [[[(id)rl_getClass("SBApplicationController") sharedInstance] applicationWithBundleIdentifier:bundle] processState]; return state ? [state pid] : 0; } @catch (id e) { return 0; }
}
static void open_app(NSString *bundle, BOOL behind) {
    @try { [(id)[(id)rl_getClass("UIApplication") sharedApplication] launchApplicationWithIdentifier:bundle suspended:behind]; } @catch (id e) { rl_log(@"[APPS] opening %@: %@", bundle, e); }
}
static int is_arm64e(NSString *file) {      // apps from the App Store are arm64: their pointers carry no signatures
    NSFileHandle *h = [NSFileHandle fileHandleForReadingAtPath:file]; NSData *d = [h readDataUpToLength:4096 error:nil]; if (d.length < 32) return 0;
    const struct mach_header_64 *m = d.bytes; if (m->magic == MH_MAGIC_64) return (m->cpusubtype & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E;
    const struct fat_header *f = d.bytes; if (OSSwapBigToHostInt32(f->magic) != FAT_MAGIC) return 0;
    const struct fat_arch *a = (const void *)(f + 1); for (uint32_t i = 0; i < OSSwapBigToHostInt32(f->nfat_arch) && i < 8; i++)
        if (OSSwapBigToHostInt32(a[i].cputype) == CPU_TYPE_ARM64 && (OSSwapBigToHostInt32(a[i].cpusubtype) & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64E) return 1;
    return 0;
}

// ---------------- entering an app ----------------
static NSString *gCopyFrom, *gCopyTo; static NSArray<NSString *> *gCopyNames;
static void kernel_part(void) {
    // runs with the data volume read-write sandbox extension: put the chosen dylibs in the app's tmp
    if (gCopyTo.length && gCopyNames.count) {
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:gCopyTo withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString *n in gCopyNames) {
            NSString *from = [gCopyFrom stringByAppendingPathComponent:n], *to = [gCopyTo stringByAppendingPathComponent:n];
            [fm removeItemAtPath:to error:nil]; NSError *err = nil;
            if (![fm copyItemAtPath:from toPath:to error:&err]) app_log([[NSString stringWithFormat:@"[APPS] copy %@ failed: %@", n, err.localizedDescription] UTF8String]);
            else app_log([[NSString stringWithFormat:@"[APPS] copied %@ to the app's tmp", n] UTF8String]);
        }
    }
    int r = gNow->bootstrap(); app_log(r == 2 ? "[APPS] the app's threads are prepared" : "[APPS] the app could not be prepared");
}
static NSString *enter(NSString *bundle) {
    if (!g_rl_ready) return T(@"Tap Inject on the Log tab first.");
    if (engine_of(bundle)) { open_app(bundle, NO); return nil; }
    engine *e = NULL; for (int i = 0; i < NE && !e; i++) if (!gE[i].used) e = &gE[i];
    if (!e) return T(@"This run of inject has entered as many apps as it can. Close inject, open it again and tap Inject.");
    TargetApp *a = nil; @try { a = describe([(id)rl_getClass("LSApplicationProxy") applicationProxyForIdentifier:bundle]); if (a) locations(a); } @catch (id x) { rl_log(@"[APPS] %@: %@", bundle, x); }
    if (!a.path.length || !a.container.length) return T(@"This app is not installed.");
    if (!pid_of(bundle)) {          // it has to run, asleep behind this app
        rl_log(@"[APPS] starting %@ in the background", a.name); open_app(bundle, YES);
        for (int i = 0; i < 40 && !pid_of(bundle); i++) usleep(250000);
        if (!pid_of(bundle)) return T(@"The app could not be started. Open it once, come back and try again.");
        sleep(4);
    }
    int e64 = is_arm64e([a.path stringByAppendingPathComponent:a.executable]);
    rl_log(@"[APPS] entering %@ (%@, pid %d, %s)", a.name, bundle, pid_of(bundle), e64 ? "arm64e" : "arm64");
    e->used = 1; gNow = e; e->bundle = CFBridgingRelease(CFRetain((__bridge CFTypeRef)[bundle copy])); static NSMutableArray *kept; if (!kept) kept = [NSMutableArray array]; [kept addObject:e->bundle];
    e->set_target(a.executable, bundle, a.container, e64); *e->armed = 0;
    sb_entitlements();
    // The app stands still while its threads are looked at: a thread that ends in that time leaves freed memory behind, and
    // reading that is a kernel panic (three of them on 31 Dec 2026, in apps that had just been started).
    int pid = pid_of(bundle); if (!pid || (int)rl_c("kill", 2, (uint64_t)pid, (uint64_t)SIGSTOP)) { e->used = 0; e->bundle = nil; return T(@"The app could not be prepared, see the Log tab. Close it, open it again and try once more."); }
    NSArray<NSString *> *dylibs = dylib_selected(bundle);
    gCopyFrom = dylib_dir(); gCopyTo = [a.container stringByAppendingPathComponent:@"tmp"]; gCopyNames = dylibs;
    usleep(300000); kernel_run(kernel_part);
    gCopyNames = nil;
    if ((int)rl_c("kill", 2, (uint64_t)pid, (uint64_t)SIGCONT)) rl_log(@"[APPS] %@ could not be woken again: close it", a.name);
    if (!*e->armed) { e->used = 0; e->bundle = nil; return T(@"The app could not be prepared, see the Log tab. Close it, open it again and try once more."); }
    open_app(bundle, NO);           // its threads run again and one of them calls in
    if (e->channel() || e->start()) return T(@"No connection to the app, see the Log tab. Close the app and try again.");
    for (NSString *n in dylibs) {
        NSString *path = [gCopyTo stringByAppendingPathComponent:n];
        char err[256] = {0};
        int r = e->load_dylib(path.UTF8String, err, sizeof err);
        rl_log(@"[APPS] dlopen %@ in %@: %@", n, a.name, r == 0 ? @"ok" : [NSString stringWithFormat:@"failed: %s", err]);
    }
    rl_log(@"[APPS] === %lu dylib(s) loaded in %@ ===", (unsigned long)dylibs.count, a.name); return nil;
}
void app_inject(NSString *bundle, void (^done)(NSString *)) {
    if (gBusy) { if (done) done(T(@"Another app is being entered right now.")); return; } gBusy = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ @autoreleasepool {
        NSString *error = enter(bundle); if (error) rl_log(@"[APPS] %@: %@", bundle, error);
        dispatch_async(dispatch_get_main_queue(), ^{ gBusy = NO; if (done) done(error); }); } });
}

// ---------------- the tweaks ----------------
static NSString *app_of(NSDictionary *p) { id a = p[@"app"]; return [a isKindOfClass:NSString.class] && [a length] ? a : nil; }
NSArray<NSDictionary *> *app_tweaks(NSString *bundle) {
    NSMutableArray *a = [NSMutableArray array]; for (NSDictionary *p in sources_installed()) if ([app_of(p) isEqualToString:bundle] && rl_device_fits(p[@"only"])) [a addObject:p]; return a;
}
void tweak_script_set_active(NSString *identifier, BOOL on) {
    NSString *app = app_of(sources_installed_package(identifier)); if (!app) { script_set_active(identifier, on); return; }
    engine *e = engine_of(app); if (e) e->set_active(identifier, on);
}
BOOL tweak_script_is_running(NSString *identifier) {
    NSString *app = app_of(sources_installed_package(identifier)); if (!app) return script_is_running(identifier);
    engine *e = engine_of(app); return e && e->is_running(identifier);
}
NSString *app_eval(NSString *code) { return gNow && *gNow->ready ? gNow->eval(code) : @"no app entered"; }
NSString *app_hook_stats(void) { return gNow && *gNow->ready ? gNow->stats() : @"no app entered"; }

// A small JavaScript hook to prove the engine is alive in the app: when the app shows a view controller,
// "viewDidAppear:" fires and writes into this app's log.
NSString *app_test_inject(void) {
    NSString *js = @"(function(){ try { hook('UIViewController', 'viewDidAppear:', function(self, orig, animated) { orig(animated); log('[inject-test] viewDidAppear hit'); }); return 'ok: hook UIViewController.viewDidAppear:'; } catch (e) { return 'err: ' + e; } })()";
    return app_eval(js);
}
