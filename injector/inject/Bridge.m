// Bridge.m - Objective-C bridge into SpringBoard.
//
// A tweak's code runs in this app; the objects it works on live in SpringBoard. This file makes that transparent
// enough for unmodified tweak code:
//   * RLProxy stands for a remote object or class. Any message sent to it is forwarded: the method's type encoding is
//     fetched from the remote runtime, the caller's registers are taken from the NSInvocation, arguments are
//     converted, objc_msgSend runs remotely and the result comes back. A proxy holds one reference to its object and
//     gives it back when the last local reference goes (releases ride along with later calls).
//   * Values cross by copy in both directions: strings, numbers, dates, data, arrays, dictionaries, sets (their
//     elements converted the same way). Other local objects go through NSKeyedArchiver; blocks become blocks of the
//     target that call back (Hook.m); an object of a tweak-defined NSObject subclass gets a stand-in there.
//   * A class the tweak defines on top of a SpringBoard class (a UIView subclass, ...) has a twin class inside
//     SpringBoard with the real superclass; its methods there call back into the tweak's implementations (Hook.m).
//     Here the class is a subclass of RLProxy (tools/tweak_asm.py): an instance is a proxy for the twin instance
//     that also carries the tweak's ivars. [super ...] and inherited methods go to SpringBoard (objc_msgSendSuper2).
// Calls are routed by rl_raw(): while hook code runs they are executed by the SpringBoard thread that is parked in
// that hook (Hook.m); everywhere else they go through the pump on SpringBoard's main queue.
#include <sys/sysctl.h>
#import "Bridge.h"
#import "Script.h"
#import <UIKit/UIKit.h>
#import "Inject.h"
#include "RLLocalClasses.h"
#include <objc/runtime.h>
#include <objc/message.h>
#include <pthread.h>
#include <stdarg.h>
#include <ctype.h>
#include <os/lock.h>
#include <mach-o/getsect.h>
#include <mach-o/dyld.h>
#include <mach-o/ldsyms.h>

extern void app_log(const char *line);
void rl_log(NSString *f, ...) { va_list ap; va_start(ap, f); NSString *s = [[NSString alloc] initWithFormat:f arguments:ap]; va_end(ap);
#ifdef RL_APP_ENGINE
    s = [NSString stringWithFormat:@"(%@) %@", inj_target_bundle(), [s stringByReplacingOccurrencesOfString:@"SpringBoard" withString:@"the app"]];
#endif
    app_log(s.UTF8String); }
extern const void *_dyld_get_shared_cache_range(size_t *length);
int g_rl_ready;

enum { F_META = 1, F_NOOWN = 2, F_CLASS = 4, F_SHADOW = 8, F_WEAK = 16, F_KEPT = 32, F_BORN = 64 };      // F_BORN: a tweak object made (or initialized) during this run of the app
@interface RLProxy () { @public uint64_t _r, _rcls; NSString *_cname; uint32_t _flags; __unsafe_unretained Class _cls; NSUInteger _hash; BOOL _hashed; NSMutableDictionary *_assoc; }
+ (instancetype)rl_rawAlloc;
@end
@interface NSInvocation (RLPrivate)
- (void)invokeUsingIMP:(IMP)imp;
@end

// ---------------- raw calls ----------------
// Releases of remote objects are collected and sent in the unused slots of later pump turns on SpringBoard's main
// queue: for SpringBoard that is like an autorelease pool that drains between two of its own activities.
static os_unfair_lock g_rellock = OS_UNFAIR_LOCK_INIT; static uint64_t g_rel[8192]; static int g_nrel;
void rl_release_later(uint64_t r) { if (!r || (r >> 63)) return; os_unfair_lock_lock(&g_rellock); if (g_nrel < 8192) g_rel[g_nrel++] = r; os_unfair_lock_unlock(&g_rellock); }
static int rel_take(uint64_t *o, int max) { os_unfair_lock_lock(&g_rellock); int n = g_nrel < max ? g_nrel : max; for (int i = 0; i < n; i++) o[i] = g_rel[--g_nrel]; os_unfair_lock_unlock(&g_rellock); return n; }

extern void rl_local_invoke(void *fn, void *retbuf, void *frame, uint64_t size);
int rl_raw(uint64_t fn, const void *frame, uint32_t flen, void *ret, int retain) { return rl_raw2(fn, frame, flen, ret, retain, NULL, NULL, 0); }
int rl_raw2(uint64_t fn, const void *frame, uint32_t flen, void *ret, int retain, const uint64_t *cells, void *const *lcells, int ncells) {
    if (!fn) return -1;
    if (g_inj_local && pthread_main_np() && !rl_parked()) {      // loopback mode on the target's own main thread: call directly
        uint8_t f[0x400]; memcpy(f, frame, flen); rl_local_invoke((void *)fn, ret, f, flen < RL_FRAME ? RL_FRAME : flen); if (retain && RL_X(ret, 0)) CFRetain((CFTypeRef)RL_X(ret, 0));
        for (int i = 0; i < ncells; i++) if (*(uint64_t *)lcells[i]) CFRetain((CFTypeRef)*(uint64_t *)lcells[i]);
        uint64_t r; while (rel_take(&r, 1)) CFRelease((CFTypeRef)r); return 0; }
    if (rl_parked()) {      // the parked thread's autorelease pool does not drain between two of these calls
        if (rl_parked_call(fn, frame, flen, ret)) return -1;
        if (retain && RL_X(ret, 0)) { uint8_t f2[RL_FRAME] = {0}, r2[RL_FRAME]; RL_X(f2, 0) = RL_X(ret, 0); rl_parked_call(pump_fn("objc_retain"), f2, RL_FRAME, r2); }
        for (int i = 0; i < ncells; i++) if (*(uint64_t *)lcells[i]) { uint8_t f2[RL_FRAME] = {0}, r2[RL_FRAME]; RL_X(f2, 0) = *(uint64_t *)lcells[i]; rl_parked_call(pump_fn("objc_retain"), f2, RL_FRAME, r2); }
        return 0;
    }
    uint64_t rel[PUMP_K], relfn = pump_fn("objc_release"), retfn = pump_fn("objc_retain"); Pump *p = &g_pumpA; int e = 0;
    for (int first = 1;; first = 0) {       // one turn for the call (plus up to 3 pending releases); more turns while many releases wait
        pump_begin(p); int k = 0;
        if (first) { memcpy(pump_frame(p, 0), frame, flen); pump_set(p, k++, fn, -1, flen); if (retain) pump_set(p, k++, retfn, 0, RL_FRAME);
            for (int i = 0; i < ncells && k < PUMP_K; i++) pump_set_at(p, k++, retfn, cells[i]); }      // objc_retain(*cell): the cell is the register frame
        int nr = rel_take(rel, PUMP_K - k);
        for (int i = 0; i < nr; i++) { uint64_t *f = pump_frame(p, k); memset(f, 0, PUMP_FRAME); f[0] = rel[i]; pump_set(p, k++, relfn, -1, PUMP_FRAME); }
        int e2 = k ? pump_run(p, k, 30000) : 0; if (first) { e = e2; if (!e) memcpy(ret, pump_ret(p, 0), RL_FRAME); }
        pump_end(p); if (e2 || g_nrel < 64) break;
    }
    return e;
}
static uint64_t callv(uint64_t fn, int retain, int n, va_list ap, uint64_t a0, uint64_t a1, int skip) {
    uint8_t f[RL_FRAME] = {0}, r[RL_FRAME] = {0}; int k = 0; if (skip) { RL_X(f, 0) = a0; RL_X(f, 1) = a1; k = 2; }
    for (int i = 0; i < n && k < 8; i++) RL_X(f, k++) = va_arg(ap, uint64_t);
    return rl_raw(fn, f, RL_FRAME, r, retain) ? 0 : RL_X(r, 0);
}
uint64_t rl_fn(const char *name) { return pump_fn(name); }
uint64_t rl_c(const char *name, int n, ...) { va_list ap; va_start(ap, n); uint64_t r = callv(pump_fn(name), 0, n, ap, 0, 0, 0); va_end(ap); return r; }
uint64_t rl_m(uint64_t obj, const char *sel, int n, ...) { if (!obj) return 0; va_list ap; va_start(ap, n); uint64_t r = callv(pump_fn("objc_msgSend"), 0, n, ap, obj, rl_sel(sel), 1); va_end(ap); return r; }
uint64_t rl_m_retained(uint64_t obj, const char *sel, int n, ...) { if (!obj) return 0; va_list ap; va_start(ap, n); uint64_t r = callv(pump_fn("objc_msgSend"), 1, n, ap, obj, rl_sel(sel), 1); va_end(ap); return r; }
static double m_ret_d(uint64_t obj, const char *sel) {       // a message that returns a double
    uint8_t f[RL_FRAME] = {0}, r[RL_FRAME] = {0}; RL_X(f, 0) = obj; RL_X(f, 1) = rl_sel(sel); double d = 0; if (!rl_raw(pump_fn("objc_msgSend"), f, RL_FRAME, r, 0)) memcpy(&d, RL_Q(r, 0), 8); return d;
}
static uint64_t m_arg_d(uint64_t obj, const char *sel, double d) {      // a message with one double argument; object result, retained
    uint8_t f[RL_FRAME] = {0}, r[RL_FRAME] = {0}; RL_X(f, 0) = obj; RL_X(f, 1) = rl_sel(sel); memcpy(RL_Q(f, 0), &d, 8); return rl_raw(pump_fn("objc_msgSend"), f, RL_FRAME, r, 1) ? 0 : RL_X(r, 0);
}

// scratch memory: a ring in the background pump's shared file (the main pump's file keeps its own for bootstrap use)
#define RING_LO 0x20000u
static pthread_mutex_t g_ringlock = PTHREAD_MUTEX_INITIALIZER; static uint32_t g_ring = RING_LO;
void *rl_scratch(size_t n, uint64_t *t) {
    n = (n + 15) & ~15ull; pthread_mutex_lock(&g_ringlock); if (g_ring + n > PUMP_SIZE - 0x100) g_ring = RING_LO;
    void *l = g_pumpB.L + g_ring; if (t) *t = g_pumpB.T + g_ring; g_ring += (uint32_t)n; pthread_mutex_unlock(&g_ringlock); memset(l, 0, n); return l;
}
uint64_t rl_cstr(const char *s) { uint64_t t; char *l = rl_scratch(strlen(s) + 1, &t); strcpy(l, s); return t; }
NSString *rl_string(uint64_t rs) {
    if (!rs) return nil; uint64_t t; char *l = rl_scratch(2048, &t); rl_c("strlcpy", 3, t, rs, 2048ull); return [NSString stringWithUTF8String:l];
}

static NSMutableDictionary *g_selcache, *g_clscache, *g_typecache, *g_layouts, *g_clsproxies, *g_clsbyptr, *g_kinds, *g_exp_r2l;
static NSMapTable *g_proxies, *g_lsel, *g_exp_l2r; static CFMutableSetRef g_pinned; static pthread_mutex_t g_maplock;
static void caches(void) { static dispatch_once_t once; dispatch_once(&once, ^{ g_selcache = [NSMutableDictionary dictionary]; g_clscache = [NSMutableDictionary dictionary]; g_typecache = [NSMutableDictionary dictionary];
    g_layouts = [NSMutableDictionary dictionary]; g_clsproxies = [NSMutableDictionary dictionary]; g_clsbyptr = [NSMutableDictionary dictionary]; g_kinds = [NSMutableDictionary dictionary]; g_exp_r2l = [NSMutableDictionary dictionary];
    g_proxies = [NSMapTable strongToWeakObjectsMapTable]; g_lsel = [NSMapTable strongToStrongObjectsMapTable];
    g_exp_l2r = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality valueOptions:NSPointerFunctionsStrongMemory];
    CFSetCallBacks cb = { 0, kCFTypeSetCallBacks.retain, kCFTypeSetCallBacks.release, NULL, NULL, NULL }; g_pinned = CFSetCreateMutable(NULL, 0, &cb);       // identity, no -hash / -isEqual:
    pthread_mutexattr_t a; pthread_mutexattr_init(&a); pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE); pthread_mutex_init(&g_maplock, &a); }); }
#define LOCKED(...) do { pthread_mutex_lock(&g_maplock); __VA_ARGS__; pthread_mutex_unlock(&g_maplock); } while (0)
// A selector of the shared cache has the same address in every process; any other one is registered in the target.
uint64_t rl_sel(const char *name) {
    caches(); SEL s = sel_registerName(name); if (g_inj_local) return (uint64_t)(void *)s;
    size_t len = 0; uint64_t lo = (uint64_t)_dyld_get_shared_cache_range(&len); if ((uint64_t)(void *)s >= lo && (uint64_t)(void *)s < lo + len) return inj_there((uint64_t)(void *)s);
    @synchronized (g_selcache) { NSNumber *c = g_selcache[@(name)]; if (c) return c.unsignedLongLongValue; }
    uint64_t r = rl_c("sel_registerName", 1, rl_cstr(name)); @synchronized (g_selcache) { g_selcache[@(name)] = @(r); } return r;
}
SEL rl_local_sel(uint64_t rs) {
    caches(); if (!rs) return NULL; if (g_inj_local) return (SEL)(void *)rs;
    uint64_t mine = inj_here(rs); if (mine) return (SEL)(void *)mine;
    @synchronized (g_lsel) { NSString *n = [g_lsel objectForKey:@(rs)]; if (n) return NSSelectorFromString(n); }
    NSString *n = rl_string(rl_c("sel_getName", 1, rs)); if (!n) return NULL; @synchronized (g_lsel) { [g_lsel setObject:n forKey:@(rs)]; } return NSSelectorFromString(n);
}
uint64_t rl_class(const char *name) {
    caches(); @synchronized (g_clscache) { NSNumber *c = g_clscache[@(name)]; if (c) return c.unsignedLongLongValue; }
    uint64_t r = rl_c("objc_getClass", 1, rl_cstr(name)); if (r) @synchronized (g_clscache) { g_clscache[@(name)] = @(r); } return r;
}
// type encoding of a method of a remote class (instance method of that class object: pass the metaclass for class methods)
static const char *types_for(uint64_t rcls, SEL sel) {
    if (!rcls) return NULL; caches(); NSString *key = [NSString stringWithFormat:@"%llx %s", rcls, sel_getName(sel)]; NSString *t;
    @synchronized (g_typecache) { t = g_typecache[key]; }
    if (!t) { uint64_t m = rl_c("class_getInstanceMethod", 2, rcls, rl_sel(sel_getName(sel))); t = m ? rl_string(rl_c("method_getTypeEncoding", 1, m)) : @"";
        @synchronized (g_typecache) { if (!g_typecache[key]) g_typecache[key] = t ?: @""; t = g_typecache[key]; } }
    return t.length ? t.UTF8String : NULL;
}
// A method the class does not have but the object forwards (UITextField passes setKeyboardType: and the other text
// input traits on to an object of its own): the object's own signature says how it is called.
static int rooted_in_nsobject(uint64_t rcls) {       // asked once per class
    caches(); NSString *key = [NSString stringWithFormat:@"%llx root", rcls]; NSString *known; @synchronized (g_typecache) { known = g_typecache[key]; }
    if (!known) { uint64_t c = rcls, up; int n = 0; while (n++ < 64 && (up = rl_c("class_getSuperclass", 1, c))) c = up;
        known = c == rl_class("NSObject") ? @"y" : @"n"; @synchronized (g_typecache) { g_typecache[key] = known; } }
    return [known isEqualToString:@"y"];
}
// Only for objects under NSObject: an NSProxy without a signature for the method answers both questions below with an
// exception, and that ends SpringBoard (seen in 1.0.9 when the phone was unlocked with a MilkyWay window open).
static const char *types_forwarded(uint64_t r, uint64_t rcls, SEL sel) {
    if (!r || !rcls || !rooted_in_nsobject(rcls)) return NULL; const char *name = sel_getName(sel);
    if (!(rl_m(r, "respondsToSelector:", 1, rl_sel(name)) & 1)) return NULL;
    uint64_t sig = rl_m_retained(r, "methodSignatureForSelector:", 1, rl_sel(name)); if (!sig) return NULL;
    NSMutableString *t = [NSMutableString stringWithString:rl_string(rl_m(sig, "methodReturnType", 0)) ?: @""]; uint64_t n = rl_m(sig, "numberOfArguments", 0); int ok = t.length && n >= 2 && n <= 14;
    for (uint64_t i = 0; ok && i < n; i++) { NSString *arg = rl_string(rl_m(sig, "getArgumentTypeAtIndex:", 1, i)); if (arg.length) [t appendString:arg]; else ok = 0; }
    rl_release_later(sig); if (!ok) return NULL;
    @synchronized (g_typecache) { g_typecache[[NSString stringWithFormat:@"%llx %s", rcls, name]] = [t copy]; }
    return types_for(rcls, sel);
}
static void types_flush(void) { caches(); @synchronized (g_typecache) { for (NSString *k in g_typecache.allKeys) if (![g_typecache[k] length]) [g_typecache removeObjectForKey:k]; } }      // methods were added: forget the misses

// ---------------- argument layout ----------------
static const char *skipq(const char *t) { while (*t && strchr("rnNoORV", *t)) t++; return t; }
// homogeneous float aggregate: only 'f' or only 'd' members, at most 4
static int hfa(const char *t, char *elem) {
    int n = 0; char e = 0; const char *p = strchr(t, '='); if (!p) return 0;
    for (p++; *p; p++) { char c = *p; if (c == '{') { const char *q = strchr(p, '='); if (!q) return 0; p = q; continue; } if (c == '}') continue; if (c == '"') { const char *q = strchr(p + 1, '"'); if (!q) return 0; p = q; continue; }
        if (c != 'f' && c != 'd') return 0; if (e && e != c) return 0; e = c; n++; }
    if (n < 1 || n > 4) return 0; *elem = e; return n;
}
static void classify(const char *t, rl_slot *s, int *ngrn, int *nsrn) {
    t = skipq(t); memset(s, 0, sizeof *s); s->type = (uint8_t)*t; s->sub = (uint8_t)(*t ? t[1] : 0); NSUInteger size = 0, align = 0;
    if (*t == 'v') { s->kind = RL_NONE; return; }
    @try { NSGetSizeAndAlignment(t, &size, &align); } @catch (id e) { s->kind = RL_UNSUPPORTED; return; }
    s->size = (uint16_t)size;
    if (strchr("cislqCISLQB*@#:^?", *t)) { s->kind = RL_INT; s->n = 1; }
    else if (*t == 'f' || *t == 'd') { s->kind = RL_FP; s->n = 1; s->elem = *t == 'f' ? 4 : 8; }
    else if (*t == '{') { char e = 0; int n = hfa(t, &e);
        if (n) { s->kind = RL_FP; s->n = (uint8_t)n; s->elem = e == 'f' ? 4 : 8; }
        else if (size <= 16) { s->kind = RL_INT; s->n = (uint8_t)((size + 7) / 8); }
        else { s->kind = RL_INDIRECT; s->n = 1; } }
    else { s->kind = RL_UNSUPPORTED; return; }
    if (*t == '^') {        // what the pointer points to: an object reference, plain data of known size, or an opaque handle
        const char *pt = skipq(t + 1); NSUInteger ps = 0, pa = 0;
        if (*pt == '@') { s->pobj = 1; s->psize = 8; }
        else if (*pt && !strchr("v?", *pt)) { @try { NSGetSizeAndAlignment(pt, &ps, &pa); } @catch (id e) { ps = 0; } if (ps <= 1024) s->psize = (uint16_t)ps; }
    }
    if (!ngrn) return;                              // return value: registers start at 0
    if (s->kind == RL_FP) { if (*nsrn + s->n > 8) { s->kind = RL_UNSUPPORTED; return; } s->reg = (uint8_t)*nsrn; *nsrn += s->n; }
    else { if (*ngrn + s->n > 8) { s->kind = RL_UNSUPPORTED; return; } s->reg = (uint8_t)*ngrn; *ngrn += s->n; }
}
const rl_layout *rl_layout_for(const char *types) {
    caches(); @synchronized (g_layouts) { NSData *d = g_layouts[@(types)]; if (d) return d.bytes; }
    NSMutableData *d = [NSMutableData dataWithLength:sizeof(rl_layout)]; rl_layout *l = d.mutableBytes; l->ok = 1;
    @try { NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:types]; l->nargs = (int)sig.numberOfArguments; int g = 0, v = 0;
        if (l->nargs > 14) l->ok = 0;
        for (int i = 0; i < l->nargs && l->ok; i++) { classify([sig getArgumentTypeAtIndex:i], &l->arg[i], &g, &v); if (l->arg[i].kind == RL_UNSUPPORTED) l->ok = 0; }
        classify(sig.methodReturnType, &l->ret, NULL, NULL); if (l->ret.kind == RL_UNSUPPORTED) l->ok = 0;
    } @catch (id e) { l->ok = 0; }
    @synchronized (g_layouts) { if (!g_layouts[@(types)]) g_layouts[@(types)] = d; return [g_layouts[@(types)] bytes]; }
}
int rl_sel_family(const char *s) {
    while (*s == '_') s++; static const char *fam[] = { "alloc", "new", "copy", "mutableCopy", "init" };
    for (int i = 0; i < 5; i++) { size_t n = strlen(fam[i]); if (!strncmp(s, fam[i], n) && !islower((unsigned char)s[n])) return i == 4 ? 2 : 1; }
    return 0;
}

// ---------------- which classes are local ----------------
int rl_is_local_class_name(const char *n) {
    static NSSet *s; static dispatch_once_t once; dispatch_once(&once, ^{ s = [NSSet setWithArray:[@RL_LOCAL_CLASSES componentsSeparatedByString:@" "]]; });
    return n && [s containsObject:@(n)];
}
// ---------------- tweak classes and their twins in the target ----------------
typedef struct { const char *name, *super; void *cls; } tw_rec;         // section __DATA,__rl_classes (tools/tweak_asm.py)
typedef struct { Class local, lmeta; const char *name, *super; int super_idx, remote_rooted, made, failed, is_window, is_view; uint64_t remote, rmeta, rsuper; } twin_t;
static twin_t g_tw[256]; static int g_ntw;
static void twins_load(void) {
    static dispatch_once_t once; dispatch_once(&once, ^{
        unsigned long size = 0; const tw_rec *r = (const tw_rec *)getsectiondata(&_mh_execute_header, "__DATA", "__rl_classes", &size);
        for (unsigned long i = 0; r && i < size / sizeof(tw_rec) && g_ntw < 256; i++) { twin_t *t = &g_tw[g_ntw++]; t->local = (__bridge Class)r[i].cls; t->lmeta = object_getClass((id)t->local); t->name = r[i].name; t->super = r[i].super; t->super_idx = -1; }
        for (int i = 0; i < g_ntw; i++) for (int k = 0; k < g_ntw; k++) if (!strcmp(g_tw[i].super, g_tw[k].name)) g_tw[i].super_idx = k;
        for (int i = 0; i < g_ntw; i++) { twin_t *t = &g_tw[i]; while (t->super_idx >= 0) t = &g_tw[t->super_idx]; g_tw[i].remote_rooted = !rl_is_local_class_name(t->super); } });
}
static twin_t *twin_exact(Class c) { for (int i = 0; i < g_ntw; i++) if (g_tw[i].local == c || g_tw[i].lmeta == c) return &g_tw[i]; return NULL; }
static twin_t *twin_nearest(Class c) { for (; c; c = class_getSuperclass(c)) { twin_t *t = twin_exact(c); if (t) return t; } return NULL; }
static twin_t *twin_top(twin_t *t) { while (t->super_idx >= 0) t = &g_tw[t->super_idx]; return t; }
static twin_t *twin_by_remote(uint64_t rc) { for (int i = 0; i < g_ntw; i++) if (g_tw[i].made && (g_tw[i].remote == rc || g_tw[i].rmeta == rc)) return &g_tw[i]; return NULL; }
static void twin_methods(twin_t *t, Class lc, uint64_t rc, uint64_t rsuper, int meta) {
    unsigned n = 0; Method *ms = class_copyMethodList(lc, &n);
    for (unsigned i = 0; i < n; i++) { SEL s = method_getName(ms[i]); const char *sn = sel_getName(s);
        if (sn[0] == '.' || !strcmp(sn, "dealloc") || !strcmp(sn, "retain") || !strcmp(sn, "release") || !strcmp(sn, "autorelease")) continue;
        if (meta && (!strcmp(sn, "initialize") || !strcmp(sn, "load") || !strcmp(sn, "alloc") || !strcmp(sn, "allocWithZone:") || !strcmp(sn, "new"))) continue;
        rl_method_add(rc, t->name, s, method_getImplementation(ms[i]), method_getTypeEncoding(ms[i]), rsuper); }
    free(ms);
}
static int twin_make(twin_t *t) {
    if (t->made) return 0; if (t->failed || !g_rl_ready) return -1; t->failed = 1;      // (also stops a recursion)
    if (t->super_idx >= 0) { twin_t *st = &g_tw[t->super_idx]; if (twin_make(st)) return -1; t->rsuper = st->remote; } else t->rsuper = rl_class(t->super);
    if (!t->rsuper) { rl_log(@"[TWEAK] class %s: its superclass %s does not exist in SpringBoard", t->name, t->super); return -1; }
    char nm[160]; strlcpy(nm, t->name, sizeof nm); uint64_t rc = 0;
    for (int tries = 0; tries < 2 && !rc; tries++) {
        uint64_t ex = rl_c("objc_getClass", 1, rl_cstr(nm));
        if (ex && ex != (uint64_t)(__bridge void *)t->local && rl_c("class_getSuperclass", 1, ex) == t->rsuper) { rc = ex; break; }     // left by an earlier run of this app
        if (ex) { strlcat(nm, "_rl", sizeof nm); continue; }                                                                         // the name is taken (loopback: by the local class)
        rc = rl_c("objc_allocateClassPair", 3, t->rsuper, rl_cstr(nm), 0ull); if (rc) rl_c("objc_registerClassPair", 1, rc);
    }
    if (!rc) { rl_log(@"[TWEAK] class %s could not be created in SpringBoard", t->name); return -1; }
    t->remote = rc; t->rmeta = rl_c("object_getClass", 1, rc); t->made = 1; t->failed = 0;
    twin_methods(t, t->local, t->remote, t->rsuper, 0); twin_methods(t, t->lmeta, t->rmeta, rl_c("object_getClass", 1, t->rsuper), 1);
    unsigned np = 0; Protocol * __unsafe_unretained *ps = class_copyProtocolList(t->local, &np);
    for (unsigned i = 0; i < np; i++) { uint64_t rp = rl_c("objc_getProtocol", 1, rl_cstr(protocol_getName(ps[i]))); if (rp) rl_c("class_addProtocol", 2, rc, rp); }
    free(ps); types_flush();
    uint64_t win = rl_class("UIWindow"); t->is_window = win && (rl_m(rc, "isSubclassOfClass:", 1, win) & 1);
    uint64_t vw = rl_class("UIView"); t->is_view = !t->is_window && vw && (rl_m(rc, "isSubclassOfClass:", 1, vw) & 1);
    rl_log(@"[TWEAK] class %s : %s now exists in SpringBoard%s", nm, t->super, t->remote_rooted ? "" : " (stand-ins for local objects)"); return 0;
}
uint64_t rl_twin_remote(Class c) { twins_load(); twin_t *t = twin_exact(c); return t && !twin_make(t) ? t->remote : 0; }
BOOL rl_is_tweak_class(Class c) { twins_load(); return c && twin_nearest(c) != NULL; }      // a class a tweak defines (or a subclass of one)

// ---------------- classes ----------------
RLProxy *rl_as_proxy(id o) {
    static Class base; if (!base) base = RLProxy.class; if (!o) return nil;
    for (Class c = object_getClass(o); c; c = class_getSuperclass(c)) if (c == base) return (RLProxy *)o;
    return nil;
}
uint64_t rl_remote_class(Class c) {
    if (!c) return 0; twins_load(); RLProxy *p = rl_as_proxy((id)c); if (p) return p.remote;
    twin_t *t = twin_exact(c); if (t) return twin_make(t) ? 0 : c == t->local ? t->remote : t->rmeta;
    uint64_t rc = rl_class(class_getName(c)); return rc && class_isMetaClass(c) ? rl_c("object_getClass", 1, rc) : rc;
}
Class rl_local_class(uint64_t rc) {
    if (!rc) return Nil; caches(); twin_t *t = twin_by_remote(rc); if (t) return rc == t->remote ? t->local : t->lmeta;
    __block id c; LOCKED(c = g_clsbyptr[@(rc)]); if (c) return c;
    int meta = rl_c("class_isMetaClass", 1, rc) & 1; NSString *name = rl_string(rl_c("class_getName", 1, rc)); if (!name) return Nil;
    RLProxy *p = meta ? nil : [RLProxy proxyForClassNamed:name];
    if (p && !p->_r) p->_r = rc;
    if (!p || p->_r != rc) { p = [RLProxy rl_rawAlloc]; p->_r = rc; p->_cname = name; p->_flags = F_CLASS | F_NOOWN | (meta ? F_META : 0); }       // a metaclass, or a second class of that name
    LOCKED(if (!g_clsbyptr[@(rc)]) g_clsbyptr[@(rc)] = p; c = g_clsbyptr[@(rc)]); return c;
}
Class rl_getClass(const char *name) {
    if (!name) return Nil; Class lc = objc_lookUpClass(name);
    if (lc && (rl_is_tweak_class(lc) || rl_is_local_class_name(name))) return lc;
    if (g_rl_ready && !rl_class(name)) return Nil;
    return (Class)[RLProxy proxyForClassNamed:@(name)];
}

// ---------------- import: remote object -> local object ----------------
enum { K_OBJ, K_STR, K_NUM, K_ARR, K_DICT, K_SET, K_DATA, K_DATE, K_NULL, K_VAL, K_CLASS };
static int kind_of(uint64_t rc, uint64_t r) {       // by the class of r; asked once per class
    __block NSNumber *k; LOCKED(k = g_kinds[@(rc)]); if (k) return k.intValue; int kind = K_OBJ;
    if (rl_c("class_isMetaClass", 1, rc) & 1) kind = K_CLASS;
    else if (!twin_by_remote(rc) && (rl_c("class_respondsToSelector", 2, rc, rl_sel("_cfTypeID")) & 1)) { CFTypeID t = (CFTypeID)rl_c("CFGetTypeID", 1, r);
        kind = t == CFStringGetTypeID() ? K_STR : t == CFNumberGetTypeID() || t == CFBooleanGetTypeID() ? K_NUM : t == CFArrayGetTypeID() ? K_ARR : t == CFDictionaryGetTypeID() ? K_DICT :
               t == CFSetGetTypeID() ? K_SET : t == CFDataGetTypeID() ? K_DATA : t == CFDateGetTypeID() ? K_DATE : t == CFNullGetTypeID() ? K_NULL : K_OBJ; }
    if (kind == K_OBJ && !twin_by_remote(rc) && (rl_m(rc, "isSubclassOfClass:", 1, rl_class("NSValue")) & 1)) kind = K_VAL;        // (NSNumber is K_NUM)
    LOCKED(g_kinds[@(rc)] = @(kind)); return kind;
}
static id existing_for(uint64_t r) { __block id o; LOCKED(o = g_exp_r2l[@(r)] ?: [g_proxies objectForKey:@(r)]); return o; }
static RLProxy *proxy_make(uint64_t r, uint64_t rc, int owned) {
    twin_t *t = rc ? twin_by_remote(rc) : NULL; RLProxy *p = t && t->remote_rooted ? [t->local rl_rawAlloc] : [RLProxy rl_rawAlloc]; p->_r = r; p->_rcls = rc;
    if (t && t->remote_rooted) p->_flags |= F_SHADOW;
    __block RLProxy *have = nil; LOCKED(have = [g_proxies objectForKey:@(r)]; if (!have) { [g_proxies setObject:p forKey:@(r)]; if (p->_flags & F_SHADOW) CFSetAddValue(g_pinned, (__bridge void *)p); });
    if (have) { p->_flags |= F_NOOWN; if (owned) rl_release_later(r); return have; }
    if (!owned) rl_c("objc_retain", 1, r);
    // The last few hundred proxies stay alive: a hook that gets the same icon view again a moment later finds its
    // proxy (and what is cached in it) instead of asking SpringBoard for its class and retaining it once more.
    if (!(p->_flags & F_SHADOW)) { static id ring[512]; static unsigned at; id old; LOCKED(old = ring[at & 511]; ring[at++ & 511] = p); old = nil; }
    return p;
}
// An object of a tweak class that an EARLIER run of this app left in SpringBoard (a label still in a view, the target
// of a timer) has no state here: its ivars were in the process that is gone. Hook.m asks before it runs tweak code
// for a receiver of a tweak class: 1 = an object of this run, 0 = a leftover (or not a tweak object at all).
int rl_tweak_object_is_live(id o) { RLProxy *p = rl_as_proxy(o); return p && (p->_flags & F_SHADOW) && (p->_flags & F_BORN); }
int rl_tweak_object_born(id o) { RLProxy *p = rl_as_proxy(o); if (!p || !(p->_flags & F_SHADOW)) return 0; p->_flags |= F_BORN; return 1; }      // SpringBoard made it and is initializing it now
int rl_remote_class_is_tweak(uint64_t rc) { twin_t *t = rc ? twin_by_remote(rc) : NULL; return t && t->remote_rooted; }
int rl_remote_class_is_standin(uint64_t rc) { twin_t *t = rc ? twin_by_remote(rc) : NULL; return t && !t->remote_rooted; }     // stands for a local object of a tweak class (observer, target, data source)
// Associated objects a tweak puts on an object of SpringBoard (%property) are kept there, where they live and die
// with their object - and a copy of the reference is kept in the proxy, so that reading one back is a local matter.
// Only tweak code uses these keys, so the copy cannot go stale; it goes with the proxy.
id rl_assoc_cached(id proxy, const void *key, BOOL *hit) {
    RLProxy *p = rl_as_proxy(proxy); __block id v = nil; *hit = NO; if (!p) return nil;
    LOCKED(v = p->_assoc[@((uintptr_t)key)]); if (!v) return nil; *hit = YES; return v == (id)kCFNull ? nil : v;
}
void rl_assoc_store(id proxy, const void *key, id value) {
    RLProxy *p = rl_as_proxy(proxy); if (!p) return;
    LOCKED(if (!p->_assoc) p->_assoc = [NSMutableDictionary dictionary]; p->_assoc[@((uintptr_t)key)] = value ?: (id)kCFNull);
}
static id import_array(uint64_t r) {
    uint64_t n = rl_m(r, "count", 0); if (n > 20000) return nil; if (!n) return @[];
    uint64_t t; uint64_t *l = rl_scratch(8 * n, &t); rl_m(r, "getObjects:range:", 3, t, 0ull, n); NSData *ptrs = [NSData dataWithBytes:l length:8 * n]; const uint64_t *p = ptrs.bytes;
    NSMutableArray *a = [NSMutableArray arrayWithCapacity:n]; for (uint64_t i = 0; i < n; i++) [a addObject:rl_import(p[i], 0, 0) ?: [NSNull null]]; return a;
}
id rl_import(uint64_t r, int keep, int owned) {
    if (!r) return nil; caches(); twins_load();
    id o = existing_for(r); if (o) { if (owned) rl_release_later(r); return o; }
    o = rl_block_local(r); if (o) return o;                         // a block this app exported comes back as itself
    // A constant string of a system library (SBIconLocationRoot, ...): the shared cache is mapped at the same address
    // in both processes, so the object SpringBoard names is this very object here. No call at all.
    { extern const void *_dyld_get_shared_cache_range(size_t *length); static uint64_t lo, hi; static Class cstr; static dispatch_once_t once;
      dispatch_once(&once, ^{ size_t len = 0; lo = (uint64_t)_dyld_get_shared_cache_range(&len); hi = lo + len; cstr = object_getClass(@"constant"); });
      uint64_t m = inj_here(r);       // (the same object in this app)
      if (!keep && m && m >= lo && m + 32 <= hi && !(m & 7) && cstr && *(void **)(uintptr_t)m && object_getClass((__bridge id)(void *)m) == cstr) return (__bridge id)(void *)m; }
    uint64_t rc = rl_c("object_getClass", 1, r); int k = kind_of(rc, r);
    if (k == K_CLASS) return (id)rl_local_class(r);
    if (!keep) switch (k) {
        case K_STR: { uint64_t t; uint64_t len = rl_c("CFStringGetLength", 1, r), cap = len * 4 + 8;
            if (cap <= 0x40000) { char *l = rl_scratch(cap, &t); if (rl_c("CFStringGetCString", 4, r, t, cap, 0x08000100ull) & 1) o = [NSString stringWithUTF8String:l] ?: @""; } break; }
        case K_NUM: o = r == (uint64_t)kCFBooleanTrue ? @YES : r == (uint64_t)kCFBooleanFalse ? @NO : (rl_c("CFNumberIsFloatType", 1, r) & 1) ? @(m_ret_d(r, "doubleValue")) : @((long long)rl_m(r, "longLongValue", 0)); break;
        case K_ARR: o = import_array(r); break;
        case K_SET: { uint64_t all = rl_m_retained(r, "allObjects", 0); NSArray *a = all ? import_array(all) : nil; rl_release_later(all); if (a) o = [NSSet setWithArray:a]; break; }
        case K_DICT: { uint64_t n = rl_m(r, "count", 0); if (n > 10000) break; if (!n) { o = @{}; break; }
            uint64_t t; uint64_t *l = rl_scratch(16 * n, &t); rl_m(r, "getObjects:andKeys:count:", 3, t, t + 8 * n, n); NSData *ptrs = [NSData dataWithBytes:l length:16 * n]; const uint64_t *p = ptrs.bytes;
            NSMutableDictionary *d = [NSMutableDictionary dictionaryWithCapacity:n];
            for (uint64_t i = 0; i < n; i++) { id key = rl_import(p[n + i], 0, 0), val = rl_import(p[i], 0, 0); if (key && val) d[key] = val; }
            o = d; break; }
        case K_DATA: { uint64_t n = rl_m(r, "length", 0); if (n > 0x40000) break; if (!n) { o = [NSData data]; break; } uint64_t t; void *l = rl_scratch(n, &t); rl_m(r, "getBytes:length:", 2, t, n); o = [NSData dataWithBytes:l length:n]; break; }
        case K_DATE: o = [NSDate dateWithTimeIntervalSinceReferenceDate:m_ret_d(r, "timeIntervalSinceReferenceDate")]; break;
        case K_NULL: o = [NSNull null]; break;
        // A value object (a struct, a BOOL, ...: what Logos keeps a non-object %property in) is a local value like a
        // number. As a proxy its -getValue: would hand SpringBoard a buffer of this app (SpringBoard crash 15:40).
        case K_VAL: { NSString *type = rl_string(rl_m(r, "objCType", 0)); NSUInteger size = 0; if (!type.length) break;
            @try { NSGetSizeAndAlignment(type.UTF8String, &size, NULL); } @catch (id e) { size = 0; } if (!size || size > 4096) break;
            uint64_t t; void *l = rl_scratch(size, &t); memset(l, 0, size); rl_m(r, "getValue:size:", 2, t, (uint64_t)size); o = [NSValue valueWithBytes:l objCType:type.UTF8String]; break; }
    }
    if (o) { if (owned) rl_release_later(r); return o; }
    return proxy_make(r, rc, owned);
}

// ---------------- export: local object -> remote object ----------------
void rl_release_owned(NSMutableArray *owned) { for (NSNumber *n in owned) { uint64_t r = n.unsignedLongLongValue; if (!rl_block_unuse(r)) rl_release_later(r); } [owned removeAllObjects]; }
static uint64_t export_depth(id o, NSMutableArray *owned, int depth);
static uint64_t export_many(NSArray *items, NSMutableArray *tmp, int depth, uint64_t *t_out, uint64_t extra) {      // remote buffer of object pointers (and room for `extra` more)
    NSUInteger n = items.count; NSMutableData *vals = [NSMutableData dataWithLength:8 * n]; uint64_t *v = vals.mutableBytes;
    for (NSUInteger i = 0; i < n; i++) { v[i] = export_depth(items[i], tmp, depth + 1); if (!v[i]) v[i] = (uint64_t)kCFNull; }
    uint64_t *l = rl_scratch(8 * (n + extra), t_out); memcpy(l, v, 8 * n); return n;
}
static uint64_t export_depth(id o, NSMutableArray *owned, int depth) {
    if (!o) return 0; twins_load();
    RLProxy *px = rl_as_proxy(o); if (px) return px.remote;
    if (object_isClass(o)) return rl_remote_class((Class)o);
    uint64_t r = 0; int temp = 1;
    if ([o isKindOfClass:NSClassFromString(@"NSBlock")]) { r = rl_block_export(o); if (!r) rl_log(@"[BRIDGE] a block could not be passed to SpringBoard (nil sent instead)"); }
    else if ([o isKindOfClass:NSString.class]) {
        NSData *d = [(NSString *)o dataUsingEncoding:NSUTF8StringEncoding]; uint64_t t; void *l = rl_scratch(d.length + 1, &t); memcpy(l, d.bytes, d.length);
        r = rl_c("CFStringCreateWithBytes", 5, 0ull, t, (uint64_t)d.length, 0x08000100ull, 0ull);
    } else if (o == (id)kCFBooleanTrue || o == (id)kCFBooleanFalse || o == (id)kCFNull) { r = inj_there((uint64_t)(__bridge void *)o); temp = 0; }         // constants of the shared cache
    else if ([o isKindOfClass:NSNumber.class]) { NSNumber *n = o; const char *ty = n.objCType;
        if (CFNumberIsFloatType((CFNumberRef)n)) r = m_arg_d(rl_class("NSNumber"), "numberWithDouble:", n.doubleValue);
        else r = rl_m_retained(rl_class("NSNumber"), ty && *ty == 'Q' ? "numberWithUnsignedLongLong:" : "numberWithLongLong:", 1, (uint64_t)n.longLongValue);
    } else if (([o isKindOfClass:NSArray.class] || [o isKindOfClass:NSSet.class]) && depth < 16 && [o count] <= 8000) {
        BOOL set = [o isKindOfClass:NSSet.class]; NSArray *items = set ? [(NSSet *)o allObjects] : o; NSMutableArray *tmp = [NSMutableArray array]; uint64_t t, n = export_many(items, tmp, depth, &t, 0);
        const char *cn = set ? ([o isKindOfClass:NSMutableSet.class] ? "NSMutableSet" : "NSSet") : [o isKindOfClass:NSMutableArray.class] ? "NSMutableArray" : "NSArray";
        r = rl_m_retained(rl_class(cn), set ? "setWithObjects:count:" : "arrayWithObjects:count:", 2, t, n); rl_release_owned(tmp);
    } else if ([o isKindOfClass:NSDictionary.class] && depth < 16 && [o count] <= 4000) {
        NSArray *keys = [(NSDictionary *)o allKeys]; NSMutableArray *vals = [NSMutableArray array], *tmp = [NSMutableArray array]; for (id key in keys) [vals addObject:[(NSDictionary *)o objectForKey:key]];
        uint64_t n = keys.count; NSMutableData *kv = [NSMutableData dataWithLength:16 * n]; uint64_t *v = kv.mutableBytes;
        for (uint64_t i = 0; i < n; i++) { v[i] = export_depth(vals[i], tmp, depth + 1) ?: (uint64_t)kCFNull; v[n + i] = export_depth(keys[i], tmp, depth + 1) ?: (uint64_t)kCFNull; }
        uint64_t t; void *l = rl_scratch(16 * n + 16, &t); memcpy(l, v, 16 * n);
        r = rl_m_retained(rl_class([o isKindOfClass:NSMutableDictionary.class] ? "NSMutableDictionary" : "NSDictionary"), "dictionaryWithObjects:forKeys:count:", 3, t, t + 8 * n, n); rl_release_owned(tmp);
    } else if ([o isKindOfClass:NSDate.class]) r = m_arg_d(rl_class("NSDate"), "dateWithTimeIntervalSinceReferenceDate:", [(NSDate *)o timeIntervalSinceReferenceDate]);
    else if ([o isKindOfClass:NSValue.class] && ![o isKindOfClass:NSNumber.class] && !rl_as_proxy(o)) {       // (numbers are handled above)
        const char *type = [(NSValue *)o objCType]; NSUInteger size = 0; @try { NSGetSizeAndAlignment(type, &size, NULL); } @catch (id e) { size = 0; }
        if (size && size <= 4096) { uint64_t t; void *l = rl_scratch(size, &t); [(NSValue *)o getValue:l size:size]; r = rl_m_retained(rl_class("NSValue"), "valueWithBytes:objCType:", 2, t, rl_cstr(type)); }
        else rl_log(@"[BRIDGE] cannot send an NSValue of type %s to SpringBoard; nil sent instead", type ?: "?");
    }
    else if ([o isKindOfClass:NSData.class] && [(NSData *)o length] <= 0x40000) { NSData *d = o; uint64_t t; void *l = rl_scratch(d.length + 1, &t); memcpy(l, d.bytes, d.length); r = rl_c("CFDataCreate", 3, 0ull, t, (uint64_t)d.length); }
    else {
        twin_t *t = twin_nearest(object_getClass(o));
        if (t && !t->remote_rooted) {       // an object of a tweak class: a stand-in there, whose methods call back into this object
            __block NSNumber *have; LOCKED(have = [g_exp_l2r objectForKey:o]); if (have) return have.unsignedLongLongValue;
            if (twin_make(t)) return 0; r = rl_c("class_createInstance", 2, t->remote, 0ull); if (!r) return 0;
            LOCKED([g_exp_l2r setObject:@(r) forKey:o]; g_exp_r2l[@(r)] = o); return r;
        }
        NSData *d = nil; @try { d = [NSKeyedArchiver archivedDataWithRootObject:o requiringSecureCoding:NO error:nil]; } @catch (id e) { }
        if (!d || d.length > 0x30000) { rl_log(@"[BRIDGE] cannot send a %@ to SpringBoard (not archivable); nil sent instead", NSStringFromClass([o class])); return 0; }
        uint64_t tt; void *l = rl_scratch(d.length, &tt); memcpy(l, d.bytes, d.length);
        uint64_t rd = rl_c("CFDataCreate", 3, 0ull, tt, (uint64_t)d.length);
        r = rl_m_retained(rl_class("NSKeyedUnarchiver"), "unarchiveObjectWithData:", 1, rd); rl_release_later(rd);
        if (!r) rl_log(@"[BRIDGE] SpringBoard could not unarchive a %@", NSStringFromClass([o class]));
    }
    if (r && temp && owned) [owned addObject:@(r)];
    return r;
}
uint64_t rl_export(id o, NSMutableArray *owned) { return export_depth(o, owned, 0); }

// ---------------- calls on behalf of local code ----------------
void rl_args_out(const rl_layout *L, int first, uint8_t *f, rl_conv *cv) {
    for (int i = first; i < L->nargs; i++) { const rl_slot *s = &L->arg[i]; uint64_t *x = &RL_X(f, s->reg); if (s->kind != RL_INT) continue;
        if (s->type == '@') *x = rl_export((__bridge id)(void *)*x, cv->owned);
        else if (s->type == '#') *x = rl_remote_class((__bridge Class)(void *)*x);
        else if (s->type == ':') *x = *x ? rl_sel(sel_getName((SEL)(void *)*x)) : 0; }
    for (int i = first; i < L->nargs; i++) { const rl_slot *s = &L->arg[i]; uint64_t *x = &RL_X(f, s->reg);         // scratch memory last: the conversions above use it too
        if (s->kind == RL_INDIRECT) { uint64_t t; void *l = rl_scratch(s->size, &t); memcpy(l, (void *)*x, s->size); *x = t; continue; }
        if (s->kind != RL_INT || !*x) continue;
        if (s->type == '*') *x = rl_cstr((const char *)*x);
        else if (s->type == '^' && s->psize && cv->nio < 8) { uint64_t t; void *l = rl_scratch(s->pobj ? RL_FRAME : s->psize, &t); if (!s->pobj) memcpy(l, (void *)*x, s->psize);
            cv->io[cv->nio].local = (void *)*x; cv->io[cv->nio].scr = l; cv->io[cv->nio].rem = t; cv->io[cv->nio].size = s->psize; cv->io[cv->nio].isobj = s->pobj; cv->nio++; *x = t; } }
}
int rl_raw_conv(uint64_t fn, const void *frame, void *ret, int retain, rl_conv *cv) {      // objects stored through pointer arguments are retained with the call
    uint64_t cells[8]; void *lcells[8]; int n = 0; for (int i = 0; i < cv->nio; i++) if (cv->io[i].isobj) { cells[n] = cv->io[i].rem; lcells[n++] = cv->io[i].scr; }
    int cap = n < 2 ? n : 2, e = rl_raw2(fn, frame, RL_FRAME, ret, retain, cells, lcells, cap);          // one pump turn has room for two of them
    for (int i = 0; i < n; i++) if (e || i >= cap) *(uint64_t *)lcells[i] = 0;                             // not retained: not used
    return e;
}
void rl_args_out_done(rl_conv *cv, int ok) {        // what the callee stored through pointer arguments comes back
    for (int i = 0; ok && i < cv->nio; i++) {
        if (cv->io[i].isobj) { uint64_t rr = *(uint64_t *)cv->io[i].scr; id o = rr ? rl_import(rr, 0, 1) : nil; *(void **)cv->io[i].local = o ? (void *)CFAutorelease(CFBridgingRetain(o)) : NULL; }
        else memcpy(cv->io[i].local, cv->io[i].scr, cv->io[i].size); }
    rl_release_owned(cv->owned);
}
void rl_call_from_local(const rl_layout *L, int first, uint64_t fn, uint64_t x0, uint64_t x1, uint64_t supercls, const uint8_t *frame, uint8_t *ret, int fam, id selfobj, const char *what) {
    memset(ret, 0, RL_FRAME); const rl_slot *s = &L->ret; int isobj = s->kind == RL_INT && s->type == '@', e = 0; id result = nil; uint64_t rv = 0; NSString *cstr = nil;
    @autoreleasepool {
        uint8_t f[RL_FRAME], rr[RL_FRAME] = {0}; memcpy(f, frame, RL_FRAME); rl_conv cv = { [NSMutableArray array] };
        rl_args_out(L, first, f, &cv);
        if (supercls) { uint64_t t; uint64_t *l = rl_scratch(16, &t); l[0] = x0; l[1] = supercls; RL_X(f, 0) = t; } else RL_X(f, 0) = x0;
        if (first >= 2) RL_X(f, 1) = x1;
        uint64_t stret_t = 0; void *stret_l = NULL; if (s->kind == RL_INDIRECT) { stret_l = rl_scratch(s->size, &stret_t); RL_X(f, 8) = stret_t; }
        e = rl_raw_conv(fn, f, rr, isobj && !fam, &cv);          // a +0 result is retained in the same turn; the alloc / init families return +1 anyway
        if (e) rl_log(@"[BRIDGE] call %s failed", what);
        else if (isobj) { rv = RL_X(rr, 0); if (rv && !(fam == 2 && rv == x0)) result = s->sub == '?' ? rl_block_import(rv, 1) : rl_import(rv, 0, 1); }
        else if (s->kind == RL_INT && s->type == '#') RL_X(ret, 0) = (uint64_t)(__bridge void *)rl_local_class(RL_X(rr, 0));
        else if (s->kind == RL_INT && s->type == ':') RL_X(ret, 0) = (uint64_t)(void *)rl_local_sel(RL_X(rr, 0));
        else if (s->kind == RL_INT && s->type == '*') cstr = rl_string(RL_X(rr, 0));
        else if (s->kind == RL_INT) memcpy(ret, rr, 16);
        else if (s->kind == RL_FP) memcpy(ret + 0x50, rr + 0x50, 64);
        else if (s->kind == RL_INDIRECT) memcpy((void *)RL_X(frame, 8), stret_l, s->size);
        rl_args_out_done(&cv, !e);
    }
    if (cstr) { RL_X(ret, 0) = (uint64_t)cstr.UTF8String; CFAutorelease(CFBridgingRetain(cstr)); }
    if (!isobj || e) return;
    if (fam == 2) {         // init: consumes the receiver, returns +1
        if (rv == x0 && selfobj) { RL_X(ret, 0) = (uint64_t)(__bridge void *)selfobj; return; }        // the reference passes through
        // The target has released the old object. Its proxy must not be found again under that address: the
        // allocator hands the address out again (the next alloc of the same class), and a proxy found for it would
        // be taken for a second reference to the new object, which then got one release too many (2026-12-30:
        // -[SBReachabilityController initWithWindowScene:] returning nil every 4 s crashed SpringBoard in objc_release).
        RLProxy *sp = rl_as_proxy(selfobj); if (sp) { sp->_flags |= F_NOOWN; LOCKED(if ([g_proxies objectForKey:@(sp->_r)] == sp) [g_proxies removeObjectForKey:@(sp->_r)]); CFRelease((__bridge CFTypeRef)selfobj); }
        RL_X(ret, 0) = result ? (uint64_t)CFBridgingRetain(result) : 0;
    } else if (fam == 1) RL_X(ret, 0) = result ? (uint64_t)CFBridgingRetain(result) : 0;
    else RL_X(ret, 0) = result ? (uint64_t)CFAutorelease(CFBridgingRetain(result)) : 0;
}

// ---------------- RLProxy ----------------
// ---------------- views a tweak leaves behind ----------------
// A view a tweak makes (a label on a home screen page, ...) stays in SpringBoard's view tree when this app ends, and
// the next run of the tweak adds its own on top (2026-11-20: "Good afternoon, user" under "Good afternoon, Huy").
// So every view of a tweak class is written down when it is made - with the SpringBoard process it lives in, and kept
// alive there by one extra reference - and the next run starts by taking the views of that same SpringBoard process
// out of their superviews and giving the reference back.
static NSString *leftover_path(void) { return [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"rl_leftovers.txt"]; }
static NSString *leftover_key(void) {       // this SpringBoard process: boot time and pid
    struct timeval bt = {0}; size_t n = sizeof bt; sysctlbyname("kern.boottime", &bt, &n, NULL, 0); return [NSString stringWithFormat:@"%ld:%llu", (long)bt.tv_sec, g_inj_sbpid];
}
static void leftover_note(uint64_t r) {
    if (g_inj_local || !r) return; rl_c("objc_retain", 1, r);
    FILE *f = fopen(leftover_path().fileSystemRepresentation, "a"); if (f) { fprintf(f, "%s %llx\n", leftover_key().UTF8String, r); fclose(f); }
}
void rl_leftovers_clean(void) {
    if (g_inj_local) return; NSString *all = [NSString stringWithContentsOfFile:leftover_path() encoding:NSUTF8StringEncoding error:nil], *key = leftover_key(); int n = 0;
    for (NSString *line in [all componentsSeparatedByString:@"\n"]) { NSArray<NSString *> *p = [line componentsSeparatedByString:@" "]; if (p.count != 2 || ![p[0] isEqualToString:key]) continue;
        uint64_t r = strtoull(p[1].UTF8String, NULL, 16); if (!r) continue; rl_m(r, "removeFromSuperview", 0); rl_c("objc_release", 1, r); n++; }
    [@"" writeToFile:leftover_path() atomically:YES encoding:NSUTF8StringEncoding error:nil];          // (lines of other SpringBoard processes: those are gone)
    if (n) rl_log(@"[TWEAK] %d view(s) an earlier run of this app had left in SpringBoard were removed", n);
}
static void shadow_bind(RLProxy *p, Class c) {      // +alloc of a tweak class that lives in the target: make the twin instance
    twins_load(); twin_t *t = twin_nearest(c); p->_flags |= F_SHADOW | F_BORN; LOCKED(CFSetAddValue(g_pinned, (__bridge void *)p));
    if (!t || twin_make(t)) { rl_log(@"[TWEAK] an object of class %s cannot be made in SpringBoard", class_getName(c)); return; }
    uint64_t r = rl_m(t->remote, "alloc", 0); if (!r) return; p->_r = r; p->_rcls = t->remote; LOCKED([g_proxies setObject:p forKey:@(r)]);
    if (t->is_window) rl_deadman_message(r, "setHidden:", 1);       // a window of the tweak must not stay on screen without this app
    else if (t->is_view) leftover_note(r);
}
static void forward(NSInvocation *inv, id receiver, uint64_t r, uint64_t rcls, uint64_t supercls) {
    static ptrdiff_t off_frame; static dispatch_once_t once; dispatch_once(&once, ^{ off_frame = ivar_getOffset(class_getInstanceVariable(NSInvocation.class, "_frame")); });
    SEL sel = inv.selector; const char *types = types_for(rcls, sel); const rl_layout *L = types ? rl_layout_for(types) : NULL;
    if (!L || !L->ok || !r || inv.methodSignature.frameLength != RL_FRAME) { rl_log(@"[BRIDGE] cannot forward %s (%s)", sel_getName(sel), types ?: "no type encoding"); return; }
    void *lframe = *(void **)((uint8_t *)(__bridge void *)inv + off_frame); uint8_t f[RL_FRAME], ret[RL_FRAME]; memcpy(f, lframe, RL_FRAME);
    NSMutableData *sret = nil; if (L->ret.kind == RL_INDIRECT) { sret = [NSMutableData dataWithLength:L->ret.size]; RL_X(f, 8) = (uint64_t)sret.mutableBytes; }
    rl_call_from_local(L, 2, rl_fn(supercls ? "objc_msgSendSuper2" : "objc_msgSend"), r, rl_sel(sel_getName(sel)), supercls, f, ret, rl_sel_family(sel_getName(sel)), receiver, sel_getName(sel));
    if (L->ret.kind == RL_INT) [inv setReturnValue:ret];
    else if (L->ret.kind == RL_FP) { uint8_t val[64] = {0}; for (int k = 0; k < L->ret.n; k++) memcpy(val + k * L->ret.elem, RL_Q(ret, k), L->ret.elem); [inv setReturnValue:val]; }
    else if (L->ret.kind == RL_INDIRECT) [inv setReturnValue:sret.mutableBytes];
}

static ptrdiff_t g_flags_off; static IMP g_np_release, g_np_allows;
static BOOL proxy_allows_weak(void *p, SEL c) { *(uint32_t *)((char *)p + g_flags_off) |= F_WEAK; return ((BOOL (*)(void *, SEL))g_np_allows)(p, c); }
static void proxy_release(void *p, SEL c) { uint32_t *fl = (uint32_t *)((char *)p + g_flags_off); if ((*fl & (F_WEAK | F_KEPT | F_CLASS)) == F_WEAK) { *fl |= F_KEPT; return; } ((void (*)(void *, SEL))g_np_release)(p, c); }
typedef id (*alloc_fn)(Class, SEL, void *) __attribute__((ns_returns_retained));
static id np_alloc(Class c) __attribute__((ns_returns_retained));
static id np_alloc(Class c) { static IMP imp; SEL s = sel_registerName("allocWithZone:"); if (!imp) imp = method_getImplementation(class_getClassMethod(NSProxy.class, s)); return ((alloc_fn)imp)(c, s, NULL); }     // +[NSProxy allocWithZone:]
@implementation RLProxy
+ (instancetype)rl_rawAlloc { return np_alloc(self); }
+ (instancetype)allocWithZone:(NSZone *)z { RLProxy *p = np_alloc(self); if (self != RLProxy.class) shadow_bind(p, self); return p; }      // (+alloc of NSProxy comes here)
+ (instancetype)new { return [[self alloc] init]; }
+ (instancetype)proxyWithRemote:(uint64_t)r owned:(BOOL)owned { if (!r) return nil; caches(); id o = existing_for(r); if (o) { if (owned) rl_release_later(r); return rl_as_proxy(o); } return proxy_make(r, 0, owned); }
+ (instancetype)proxyWithRemote:(uint64_t)r { return [self proxyWithRemote:r owned:NO]; }
+ (instancetype)proxyForClassNamed:(NSString *)name {
    caches(); __block RLProxy *p; LOCKED(p = g_clsproxies[name]; if (!p) { p = [RLProxy rl_rawAlloc]; p->_cname = [name copy]; p->_flags = F_CLASS | F_NOOWN; g_clsproxies[name] = p; }); return p;
}
- (void)dealloc { if (_r && !(_flags & (F_NOOWN | F_CLASS))) rl_release_later(_r); }
// A weak reference to a proxy (a weak table of views, a __weak variable) means "that object of SpringBoard": such a
// proxy stays for good, with its object. The runtime asks -allowsWeakReference when a weak reference is made (inside
// its own lock: only a flag is set there); the next -release is then swallowed, which leaves one reference for ever.
+ (void)initialize {
    if (self != RLProxy.class) return; SEL rel = sel_registerName("release"), allows = sel_registerName("allowsWeakReference");
    g_flags_off = ivar_getOffset(class_getInstanceVariable(self, "_flags"));
    if (!class_respondsToSelector(NSProxy.class, rel) || !class_respondsToSelector(NSProxy.class, allows)) return;
    g_np_release = class_getMethodImplementation(NSProxy.class, rel); g_np_allows = class_getMethodImplementation(NSProxy.class, allows);
    class_addMethod(self, allows, (IMP)proxy_allows_weak, "B@:"); class_addMethod(self, rel, (IMP)proxy_release, "Vv@:");
}
- (NSString *)className { return _cname; }
- (uint64_t)remote {
    if (!_r && _cname && g_rl_ready) { _r = rl_class(_cname.UTF8String); if (!_r) rl_log(@"[BRIDGE] class %@ does not exist in SpringBoard", _cname); else LOCKED(if (!g_clsbyptr[@(_r)]) g_clsbyptr[@(_r)] = self); }
    return _r;
}
- (uint64_t)rcls { uint64_t r = self.remote; if (r && !_rcls) _rcls = rl_c("object_getClass", 1, r); return _rcls; }
- (twin_t *)twin { return (_flags & F_SHADOW) ? twin_nearest(object_getClass(self)) : NULL; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    const char *t = types_for([self rcls], sel); if (!t && ![self twin]) t = types_forwarded(self.remote, [self rcls], sel);
    if (!t) { uint64_t rc = [self rcls]; const char *own = sel_getName(sel);
        static NSMutableSet *said; static dispatch_once_t once; dispatch_once(&once, ^{ said = [NSMutableSet set]; });       // once for a class and a method: a tweak may ask many times a second
        NSString *what = [NSString stringWithFormat:@"%llx %s", rc, own]; @synchronized (said) { if ([said containsObject:what]) return nil; if (said.count < 2000) [said addObject:what]; }
        rl_log(@"[BRIDGE] %@ (class %@%s) has no method %s", self, rc ? rl_string(rl_c("class_getName", 1, rc)) : @"?", rc && !rooted_in_nsobject(rc) ? ", not an NSObject" : "", own); return nil; }
    return [NSMethodSignature signatureWithObjCTypes:t];
}
// A message that arrives here was not implemented by the tweak class itself, or it is the tweak's [super ...]:
// both mean "the implementation above the tweak's classes".
- (void)forwardInvocation:(NSInvocation *)inv { twin_t *t = [self twin];
    // a method the tweak itself added to this class (%new, the accessors of a %property): its code is here - run it
    // here, instead of asking SpringBoard to call back into this app for it
    if (!t && !rl_remote_class_is_tweak([self rcls])) { IMP imp = rl_local_method([self rcls], inv.selector); if (imp) { [inv invokeUsingIMP:imp]; return; } }
    forward(inv, self, self.remote, [self rcls], t ? twin_top(t)->remote : 0); }
+ (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    twins_load(); twin_t *t = twin_nearest(self); if (!t || twin_make(t)) return nil; const char *ty = types_for(t->rmeta, sel); return ty ? [NSMethodSignature signatureWithObjCTypes:ty] : nil;
}
+ (void)forwardInvocation:(NSInvocation *)inv { twin_t *t = twin_nearest(self); if (t && !twin_make(t)) forward(inv, (id)self, t->remote, t->rmeta, twin_top(t)->rmeta); }
+ (BOOL)respondsToSelector:(SEL)sel { if (class_respondsToSelector(object_getClass((id)self), sel)) return YES; twins_load(); twin_t *t = twin_nearest(self); return t && !twin_make(t) && types_for(t->rmeta, sel) != NULL; }
+ (BOOL)instancesRespondToSelector:(SEL)sel { if (class_respondsToSelector(self, sel)) return YES; twins_load(); twin_t *t = twin_nearest(self); return t && !twin_make(t) && types_for(t->remote, sel) != NULL; }
- (BOOL)respondsToSelector:(SEL)sel {
    if ((_flags & F_SHADOW) && class_respondsToSelector(object_getClass(self), sel)) return YES;
    uint64_t r = self.remote; if (!r) return NO; if (types_for([self rcls], sel)) return YES;
    return (rl_m(r, "respondsToSelector:", 1, rl_sel(sel_getName(sel))) & 1) != 0;
}
- (Class)class {
    if (_flags & F_SHADOW) return object_getClass(self); if ((_flags & F_CLASS) && !(_flags & F_META)) return (Class)self;
    if (!_cls) { uint64_t r = self.remote; _cls = r ? rl_local_class(rl_m(r, "class", 0)) : Nil; } return _cls;
}
- (Class)superclass { uint64_t r = self.remote; return r ? rl_local_class(rl_m(r, "superclass", 0)) : Nil; }
- (BOOL)isKindOfClass:(Class)c { uint64_t rc = rl_remote_class(c), r = self.remote; return rc && r && (rl_m(r, "isKindOfClass:", 1, rc) & 1); }
- (BOOL)isMemberOfClass:(Class)c { uint64_t rc = rl_remote_class(c), r = self.remote; return rc && r && (rl_m(r, "isMemberOfClass:", 1, rc) & 1); }
- (BOOL)conformsToProtocol:(Protocol *)pr { uint64_t r = self.remote, rp = pr ? rl_c("objc_getProtocol", 1, rl_cstr(protocol_getName(pr))) : 0; return r && rp && (rl_m(r, "conformsToProtocol:", 1, rp) & 1); }
- (NSString *)description { uint64_t r = self.remote; if (!r) return [NSString stringWithFormat:@"<class %@ (not in SpringBoard)>", _cname];
    id d = rl_import(rl_m_retained(r, "description", 0), 0, 1); return [d isKindOfClass:NSString.class] ? d : @"<remote object>"; }
- (NSString *)debugDescription { return [self description]; }
- (NSUInteger)hash { if (_flags & F_CLASS) return _cname.hash; if (!_hashed) { _hash = (NSUInteger)rl_m(self.remote, "hash", 0); _hashed = YES; } return _hash; }
- (BOOL)isEqual:(id)o {
    if (o == self) return YES; RLProxy *p = rl_as_proxy(o); if (!p) return NO; uint64_t a = self.remote, b = p.remote; if (!a || !b) return NO; if (a == b) return YES;
    if ((_flags | p->_flags) & F_CLASS) return NO; return (rl_m(a, "isEqual:", 1, b) & 1) != 0;
}
- (id)copyWithZone:(NSZone *)z { return self; }       // as a key of a local dictionary; -copy itself is forwarded
// for (x in proxy): the remote collection's objects are fetched once
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state objects:(id __unsafe_unretained [])buffer count:(NSUInteger)len {
    if (state->state) return 0; uint64_t r = self.remote; id items = nil;
    if (r && [self respondsToSelector:@selector(allObjects)]) items = rl_import(rl_m_retained(r, "allObjects", 0), 0, 1);
    else if (r && [self respondsToSelector:@selector(allKeys)]) items = rl_import(rl_m_retained(r, "allKeys", 0), 0, 1);
    if (![items isKindOfClass:NSArray.class] || ![(NSArray *)items count]) return 0;
    NSUInteger n = [(NSArray *)items count]; NSMutableData *buf = [NSMutableData dataWithLength:n * sizeof(id)]; [(NSArray *)items getObjects:(__unsafe_unretained id *)buf.mutableBytes range:NSMakeRange(0, n)];
    CFAutorelease(CFBridgingRetain(items)); CFAutorelease(CFBridgingRetain(buf));
    state->state = 1; state->itemsPtr = (__unsafe_unretained id *)buf.mutableBytes; state->mutationsPtr = &state->extra[0]; return n;
}
@end

// ---------------- start ----------------
int rl_start(void) {
    if (!g_inj_ready) return -1; caches(); twins_load();
    static pthread_t t; pthread_create(&t, NULL, rl_hook_thread_main, NULL);
    g_rl_ready = 1;
#ifdef RL_APP_ENGINE        // only scripts run in an app; the compiled tweaks are SpringBoard's
    rl_hooks_install_pending();
#else
    rl_leftovers_clean(); rl_hooks_install_pending(); rl_tweaks_start();
#endif
    script_start_all(); return 0;
}

// ---------------- helpers ----------------
@interface NSObject (RLPrivateSelectors)
- (id)initWithPID:(int)pid flags:(unsigned)flags reason:(unsigned)reason name:(NSString *)name withHandler:(id)handler;
- (BOOL)acquire; - (BOOL)valid;
+ (id)grantWithResistance:(unsigned char)resistance; + (id)grantWithBand:(NSUInteger)band;
+ (id)targetWithPid:(int)pid; + (id)attributeWithDomain:(NSString *)domain name:(NSString *)name;
- (id)initWithExplanation:(NSString *)e target:(id)target attributes:(id)attributes; - (BOOL)acquireWithError:(void *)error; - (BOOL)isValid;
@end
// SpringBoard takes a process assertion on this app (it may do that for any process): the app keeps running in the
// background, which every installed hook depends on.
static id g_assertion, g_guard; int g_rl_keepalive;
// The process assertion below keeps the app running, but not safe: iOS still ranks it as a background app ("termination
// resistance: none") and ends it first when memory runs short; the tweaks are gone then. SpringBoard may grant more:
// resistance as for the app on screen (the user, an update or a respring can still close it) and a memory
// rank just below that app.
static void keep_from_being_ended(int pid) {
    @try {
        if (!rl_class("RBSAssertion") || !rl_class("RBSResistTerminationGrant") || !rl_class("RBSJetsamPriorityGrant")) return;
        id target = [(id)rl_getClass("RBSTarget") targetWithPid:pid], stay = [(id)rl_getClass("RBSResistTerminationGrant") grantWithResistance:40], band = [(id)rl_getClass("RBSJetsamPriorityGrant") grantWithBand:90];
        if (!target || !stay || !band) return;
        id a = [[(id)rl_getClass("RBSAssertion") alloc] initWithExplanation:@"jinsb" target:target attributes:@[stay, band]]; BOOL ok = a && [a acquireWithError:NULL];
        rl_log(@"[BRIDGE] keep-alive: protection against being ended in the background -> %s", ok ? "granted" : "refused"); if (ok) g_guard = a;
    } @catch (id e) { rl_log(@"[BRIDGE] keep-alive: no protection against being ended: %@", e); }
}
int rl_keepalive(void) {
    @autoreleasepool {
        keep_from_being_ended(getpid());
        int pid = getpid();
        if (rl_class("RBSAssertion") && rl_class("RBSDomainAttribute")) {
            for (NSArray *dn in @[ @[@"com.apple.common", @"FinishTaskUninterruptable"], @[@"com.apple.underlying", @"DefaultUnderlyingAppAssertion"] ]) {
                id target = [(id)rl_getClass("RBSTarget") targetWithPid:pid]; id attr = [(id)rl_getClass("RBSDomainAttribute") attributeWithDomain:dn[0] name:dn[1]];
                if (!target || !attr) continue;
                id a = [[(id)rl_getClass("RBSAssertion") alloc] initWithExplanation:@"rl keep-alive" target:target attributes:@[attr]];
                BOOL ok = a && [a acquireWithError:NULL];
                rl_log(@"[BRIDGE] keep-alive: RunningBoard assertion %@/%@ -> %s", dn[0], dn[1], ok ? "held by SpringBoard" : "refused");
                if (ok) { g_assertion = a; g_rl_keepalive = 1; return 0; }
            }
        }
        if (rl_class("BKSProcessAssertion")) {
            id a = [[(id)rl_getClass("BKSProcessAssertion") alloc] initWithPID:pid flags:0xF reason:7 name:@"rl keep-alive" withHandler:nil];
            BOOL ok = a && [a acquire]; rl_log(@"[BRIDGE] keep-alive: BKSProcessAssertion -> %s", ok ? "held by SpringBoard" : "refused");
            if (ok) { g_assertion = a; g_rl_keepalive = 1; return 0; }
        }
        rl_log(@"[BRIDGE] keep-alive: no assertion - keep this app in the foreground"); return -1;
    }
}
static uint64_t c_retained(const char *fn, uint64_t a0, uint64_t a1) { uint8_t f[RL_FRAME] = {0}, r[RL_FRAME] = {0}; RL_X(f, 0) = a0; RL_X(f, 1) = a1; return rl_raw(pump_fn(fn), f, RL_FRAME, r, 1) ? 0 : RL_X(r, 0); }
#ifndef RL_APP_ENGINE
// An app's icon as SpringBoard has it, written as PNG (this app's own request gets the blank icon).
int rl_app_icon(NSString *bundle, NSString *path) {
    if (!g_rl_ready || !pump_sym("UIImagePNGRepresentation") || !(rl_m(rl_class("UIImage"), "respondsToSelector:", 1, rl_sel("_applicationIconImageForBundleIdentifier:format:")) & 1)) return -1;
    NSMutableArray *owned = [NSMutableArray array]; uint64_t ok = 0;
    uint64_t img = rl_m_retained(rl_class("UIImage"), "_applicationIconImageForBundleIdentifier:format:", 2, rl_export(bundle, owned), 2ull), data = img ? c_retained("UIImagePNGRepresentation", img, 0) : 0;
    if (data) { ok = rl_m(data, "writeToFile:atomically:", 2, rl_export(path, owned), 1ull) & 1; rl_release_later(data); }
    if (img) rl_release_later(img); rl_release_owned(owned); return ok ? 0 : -1;
}
#endif
int rl_screenshot(NSString *path) {
    if (!pump_sym("_UICreateScreenUIImage") || !pump_sym("UIImagePNGRepresentation")) { rl_log(@"[BRIDGE] screenshot: UIKit functions missing"); return -1; }
    uint64_t img = rl_c("_UICreateScreenUIImage", 0); if (!img) { rl_log(@"[BRIDGE] screenshot: no image"); return -1; }
    uint64_t data = c_retained("UIImagePNGRepresentation", img, 0), ok = 0;
    if (data) { NSMutableArray *owned = [NSMutableArray array]; ok = rl_m(data, "writeToFile:atomically:", 2, rl_export(path, owned), 1ull) & 1; rl_release_owned(owned); rl_release_later(data); }
    rl_release_later(img); rl_log(@"[BRIDGE] screenshot %s: %@", ok ? "written" : "failed", path); return ok ? 0 : -1;
}
// A named display (see +[CADisplay displays]) rendered by the render server into an IOSurface, written as PNG by
// SpringBoard: _UICreateScreenUIImage only knows the main screen (on a two-display phone: the cover display).
int rl_screenshot_display(NSString *display, int width, int height, NSString *path) {
    if (!pump_sym("CARenderServerRenderDisplay") || !pump_sym("UICreateCGImageFromIOSurface") || !pump_sym("IOSurfaceCreate")) { rl_log(@"[BRIDGE] display capture: functions missing"); return -1; }
    NSMutableArray *owned = [NSMutableArray array]; uint64_t ok = 0;
    NSDictionary *props = @{ @"IOSurfaceWidth": @(width), @"IOSurfaceHeight": @(height), @"IOSurfaceBytesPerElement": @4, @"IOSurfacePixelFormat": @(0x42475241), @"IOSurfaceBytesPerRow": @(width * 4), @"IOSurfaceAllocSize": @(width * 4 * height) };
    uint64_t surf = rl_c("IOSurfaceCreate", 1, rl_export(props, owned)); if (!surf) { rl_release_owned(owned); rl_log(@"[BRIDGE] display capture: no surface"); return -1; }
    rl_c("CARenderServerRenderDisplay", 5, 0ull, rl_export(display, owned), surf, 0ull, 0ull);
    uint64_t cg = rl_c("UICreateCGImageFromIOSurface", 1, surf), img = cg ? rl_m(rl_m(rl_class("UIImage"), "alloc", 0), "initWithCGImage:", 1, cg) : 0;
    uint64_t data = img ? c_retained("UIImagePNGRepresentation", img, 0) : 0;
    if (data) { ok = rl_m(data, "writeToFile:atomically:", 2, rl_export(path, owned), 1ull) & 1; rl_release_later(data); }
    if (img) rl_release_later(img); if (cg) rl_c("CGImageRelease", 1, cg); rl_c("CFRelease", 1, surf); rl_release_owned(owned);
    rl_log(@"[BRIDGE] display %@ %s: %@", display, ok ? "written" : "failed", path); return ok ? 0 : -1;
}
// One screen ([UIScreen screens][index]) the way the screenshot service takes it.
int rl_screenshot_screen(int index, NSString *path) {
    // (+[UIScreen screens] is a new autoreleased array: it must be retained in the call that returns it, the
    // target's autorelease pool is drained before the next call arrives)
    uint64_t screens = rl_m_retained(rl_class("UIScreen"), "screens", 0), W = rl_class("UIWindow"), ok = 0; NSMutableArray *owned = [NSMutableArray array];
    if (!screens) { rl_log(@"[BRIDGE] screen capture: no screens"); return -1; }
    if (index < 0 || (uint64_t)index >= rl_m(screens, "count", 0) || !pump_sym("UICreateCGImageFromIOSurface") || !(rl_m(W, "respondsToSelector:", 1, rl_sel("createIOSurfaceFromScreen:")) & 1)) { rl_release_later(screens); rl_log(@"[BRIDGE] screen capture: not available"); return -1; }
    uint64_t surf = rl_m(W, "createIOSurfaceFromScreen:", 1, rl_m(screens, "objectAtIndex:", 1, (uint64_t)index)); rl_release_later(screens);      // (the screen itself is kept by UIKit)
    if (!surf) { rl_log(@"[BRIDGE] screen capture: no surface"); return -1; }
    uint64_t cg = rl_c("UICreateCGImageFromIOSurface", 1, surf), img = cg ? rl_m(rl_m(rl_class("UIImage"), "alloc", 0), "initWithCGImage:", 1, cg) : 0;
    uint64_t data = img ? c_retained("UIImagePNGRepresentation", img, 0) : 0;
    if (data) { ok = rl_m(data, "writeToFile:atomically:", 2, rl_export(path, owned), 1ull) & 1; rl_release_later(data); }
    if (img) rl_release_later(img); if (cg) rl_c("CGImageRelease", 1, cg); rl_c("CFRelease", 1, surf); rl_release_owned(owned);
    rl_log(@"[BRIDGE] screen %d %s: %@", index, ok ? "written" : "failed", path); return ok ? 0 : -1;
}
static int g_poke; static uint64_t g_first, g_all[64]; static int g_quiet, g_nall;
static void walk(uint64_t v, uint64_t cls, int depth, int *seen, int *found) {
    if (!v || depth > 60 || ++*seen > 20000) return;
    if (g_quiet) { if (rl_m(v, "isKindOfClass:", 1, cls) & 1) { if (!g_first) g_first = v; if (g_nall < 64) g_all[g_nall++] = v; ++*found; } }
    else if (rl_m(v, "isKindOfClass:", 1, cls) & 1) {
        UILabel *p = (UILabel *)[RLProxy proxyWithRemote:v]; CGRect fr = p.frame; ++*found;
        if (![p respondsToSelector:@selector(attributedText)]) { rl_log(@"[VIEW] %@ window=%d hidden=%d frame={%.0f,%.0f,%.0f,%.0f} subviews=%lu", rl_string(rl_c("object_getClassName", 1, v)), p.window != nil, (int)p.hidden, fr.origin.x, fr.origin.y, fr.size.width, fr.size.height, (unsigned long)p.subviews.count); }
        else {
        rl_log(@"[VIEW] %@ lines=%ld window=%d frame={%.0f,%.0f,%.0f,%.0f} text=\"%@\"", rl_string(rl_c("object_getClassName", 1, v)), (long)p.numberOfLines, p.window != nil, fr.origin.x, fr.origin.y, fr.size.width, fr.size.height,
               [[p.attributedText string] stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"]);
        if (g_poke) { NSString *tx = p.text; if ([tx containsString:@":"]) { [p setText:tx]; rl_log(@"[VIEW]   setText: sent again -> text=\"%@\" lines=%ld", [[p.attributedText string] stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"], (long)p.numberOfLines); } }
        }
    }
    uint64_t subs = rl_m_retained(v, "subviews", 0), n = rl_m(subs, "count", 0);
    for (uint64_t i = 0; i < n && i < 500; i++) walk(rl_m(subs, "objectAtIndex:", 1, i), cls, depth + 1, seen, found);
    rl_release_later(subs);
}
void rl_poke_views(const char *cname) { g_poke = 1; rl_dump_views(cname); g_poke = 0; }
NSArray *rl_find_views(const char *cname) {     // the views of that class in SpringBoard's windows (at most 64), as proxies
    uint64_t cls = rl_class(cname); if (!cls) return @[]; g_first = 0; g_nall = 0; g_quiet = 1; int seen = 0, found = 0; NSMutableArray *out = [NSMutableArray array];
    uint64_t wins = rl_m_retained(rl_class("UIWindow"), "allWindowsIncludingInternalWindows:onlyVisibleWindows:", 2, 1ull, 0ull), n = rl_m(wins, "count", 0);
    for (uint64_t i = 0; i < n; i++) walk(rl_m(wins, "objectAtIndex:", 1, i), cls, 0, &seen, &found);
    for (int i = 0; i < g_nall; i++) { id o = rl_import(g_all[i], 1, 0); if (o) [out addObject:o]; }
    rl_release_later(wins); g_quiet = 0; return out;
}
uint64_t rl_find_view(const char *cname) { NSArray *a = rl_find_views(cname); return a.count ? rl_export(a[0], nil) : 0; }
void rl_dump_views(const char *cname) {
    @autoreleasepool {
        uint64_t cls = rl_class(cname); if (!cls) { rl_log(@"[VIEW] class %s is not loaded in SpringBoard", cname); return; }
        uint64_t wins = rl_m_retained(rl_class("UIWindow"), "allWindowsIncludingInternalWindows:onlyVisibleWindows:", 2, 1ull, 0ull), n = rl_m(wins, "count", 0); int seen = 0, found = 0;
        for (uint64_t i = 0; i < n; i++) walk(rl_m(wins, "objectAtIndex:", 1, i), cls, 0, &seen, &found);
        rl_release_later(wins);
        rl_log(@"[VIEW] %d %s among %d views in %llu windows", found, cname, seen, n);
    }
}
