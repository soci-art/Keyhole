// Pump.m - "call pump": lets this app run function calls inside SpringBoard without touching the kernel again.
//
// SpringBoard cannot load code of ours (TXM library validation), so the pump is assembled from code it already has:
//   * a file mapped by both processes (SH),
//   * a dispatch VNODE source on that file whose handler is -[NSInvocation invoke] on the invocation invM,
//   * invM = [slots makeObjectsPerformSelector:@selector(invokeUsingIMP:) withObject:___invoking___],
//   * slot i = an NSInvocation with the constant arguments {___invoking___, R0_i, VAR_i, 0xE0}.
// CoreFoundation's ___invoking___(fn, retbuf, frame, size) loads x0-x8 / q0-q7 (and stack arguments) from `frame`,
// calls fn (A-key signed, zero modifier) and stores the result registers into retbuf. Called through
// invokeUsingIMP: it runs ___invoking___(___invoking___, R0_i, VAR_i, 0xE0), and that inner call takes fn, retbuf and
// frame from VAR_i - shared memory. The invocations themselves never change, so the integrity hash iOS 27 keeps over
// an NSInvocation (cookie + PACGA chain over the first 8 frame slots) stays valid.
// One turn: fill the slots, pwrite one byte into the file (NOTE_WRITE fires the source), wait until the last slot's
// return buffer changes. A later slot can take its argument registers from an earlier slot's return registers
// (frame alias): that is how an autoreleased result is retained before the turn ends.
//
// Building the pump takes 16 + 5 * PUMP_K calls in the target; they are made through `pump_caller` (the slow
// exception channel of Inject.m for the first pump, an existing pump for the next ones).
#import "Pump.h"
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <stddef.h>
#include <fcntl.h>
#include <dlfcn.h>
#include <pthread.h>
#include <objc/runtime.h>
#include <stdarg.h>
#include <os/os_sync_wait_on_address.h>

extern void app_log(const char *line);
static void L(NSString *f, ...) { va_list ap; va_start(ap, f); NSString *s = [[NSString alloc] initWithFormat:f arguments:ap]; va_end(ap); 
#ifdef RL_APP_ENGINE
    s = [s stringByReplacingOccurrencesOfString:@"SpringBoard" withString:@"the app"];
#endif
    app_log(s.UTF8String); }

#define USTRIP 0x7fffffffffull
#define SLOT(i) (0x1000u + 0x1000u * (i))       // +0 VAR {fn, retbuf, frame, size}, +0x100 R0, +0x200 frame, +0x800 return registers
#define O_VAR 0
#define O_R0  0x100
#define O_FR  0x200
#define O_RET 0x800
#define PTRS  0x400
#define SENT  0x5e17a11e15c0ffeeull
#define TOK_FR  0xC00u      // frame of the token call read(fd, TOK_BUF, 1)
#define TOK_RET 0xD00u
#define RQ_FR   0xE00u      // loop mode: frame and return registers of the call that queues the next turn
#define RQ_RET  0xF00u
#define KQ_FR   0x5000u     // loop mode: frame and return registers of the wait, kevent(kq, NULL, 0, events, 1, NULL)
#define KQ_RET  0x5100u

uint64_t (*g_pump_sign)(uint64_t addr); int g_pump_loop;       // launch argument "pumploop": the background pump as a loop (measured 2026-11-20: no faster than the dispatch source, so it is off)
extern const void *_dyld_get_shared_cache_range(size_t *length);
int64_t inj_delta;
static uint64_t cache_lo(uint64_t *len) { static uint64_t lo; static size_t n; static dispatch_once_t once; dispatch_once(&once, ^{ lo = (uint64_t)_dyld_get_shared_cache_range(&n); }); *len = n; return lo; }
uint64_t inj_there(uint64_t own) { uint64_t n, lo = cache_lo(&n), a = own & USTRIP; return lo && a >= lo && a < lo + n ? own + (uint64_t)inj_delta : own; }
uint64_t inj_here(uint64_t theirs) { uint64_t n, lo = cache_lo(&n), a = theirs - (uint64_t)inj_delta; return lo && a >= lo && a < lo + n ? a : 0; }
uint64_t pump_own(const char *name) { return (uint64_t)dlsym(RTLD_DEFAULT, name) & USTRIP; }
uint64_t pump_sym(const char *name) { return inj_there(pump_own(name)); }
uint64_t pump_fn(const char *name) {
    static NSMutableDictionary *c; static dispatch_once_t once; dispatch_once(&once, ^{ c = [NSMutableDictionary dictionary]; });
    static int64_t with; @synchronized (c) { if (with != inj_delta) { [c removeAllObjects]; with = inj_delta; } NSNumber *v = c[@(name)]; if (v) return v.unsignedLongLongValue;
        uint64_t a = pump_sym(name); if (!a) { L(@"[PUMP] symbol %s not found", name); return 0; }
        uint64_t s = g_pump_sign(a); c[@(name)] = @(s); return s; }
}
// ___invoking___ is not exported: it is the BL target inside -[NSInvocation invokeUsingIMP:] that starts with
// pacibsp ... str x1, [sp]
uint64_t pump_invoking(void) {
    static uint64_t r; if (r) return inj_there(r);
    const uint32_t *imp = (const uint32_t *)((uint64_t)class_getMethodImplementation(NSInvocation.class, NSSelectorFromString(@"invokeUsingIMP:")) & USTRIP);
    for (int i = 0; i < 0x100; i++) { uint32_t w = imp[i]; if ((w & 0xfc000000) != 0x94000000) continue;
        int32_t off = (int32_t)(w << 6) >> 6; const uint32_t *t = imp + i + off;
        if (t[0] == 0xd503237f && t[4] == 0xf90003e1) { if (r && r != (uint64_t)t) return 0; r = (uint64_t)t; } }
    return r ? inj_there(r) : 0;
}

int pump_local_create(Pump *p, const char *path, const char *name) {
    memset(p, 0, sizeof *p); strlcpy(p->path, path, sizeof p->path); p->name = name; pthread_mutex_init(&p->lock, NULL); p->scratch = PUMP_SCRATCH;
    unlink(path); p->fd = open(path, O_RDWR | O_CREAT, 0666); if (p->fd < 0) { L(@"[PUMP] cannot create %s: errno %d", path, errno); return -1; }
    if (ftruncate(p->fd, PUMP_SIZE + PUMP_EXTRA)) return -1; fchmod(p->fd, 0666); p->end = PUMP_SIZE + PUMP_EXTRA;
    p->L = mmap(NULL, PUMP_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, p->fd, 0); return p->L == MAP_FAILED ? -1 : 0;
}
void *pump_scratch(Pump *p, size_t n, uint64_t *t) {
    n = (n + 15) & ~15ull; if (p->scratch + n > PUMP_SIZE - 0x100) p->scratch = PUMP_SCRATCH;
    void *l = p->L + p->scratch; if (t) *t = p->T + p->scratch; p->scratch += n; return l;
}
void pump_scratch_reset(Pump *p) { p->scratch = PUMP_SCRATCH; }
uint64_t pump_cstr(Pump *p, const char *s) { uint64_t t; char *l = pump_scratch(p, strlen(s) + 1, &t); strcpy(l, s); return t; }

static uint64_t C(pump_caller call, void *ctx, uint64_t fn, int retain, int n, ...) {
    uint64_t a[8] = {0}; va_list ap; va_start(ap, n); for (int i = 0; i < n && i < 8; i++) a[i] = va_arg(ap, uint64_t); va_end(ap);
    return call(ctx, fn, a, retain);
}
#define SEL_(s) inj_there((uint64_t)(void *)sel_registerName(s))
#define CLS_(s) inj_there((uint64_t)(__bridge void *)objc_getClass(s))

int pump_build(Pump *p, pump_caller call, void *ctx, uint64_t path_in_target, uint64_t queue) {
    uint64_t msg = pump_sym("objc_msgSend"), inv = pump_invoking(); if (!inv) { L(@"[PUMP] ___invoking___ not found"); return -1; }
    uint64_t fd = C(call, ctx, pump_sym("open"), 0, 3, path_in_target, (uint64_t)O_RDWR, 0ull);
    if (fd > 100000) { L(@"[PUMP] %s: the target cannot open the shared file (0x%llx)", p->name, fd); return -1; }
    p->rfd = fd;
    uint64_t T = p->T = C(call, ctx, pump_sym("mmap"), 0, 6, 0ull, (uint64_t)PUMP_SIZE, 3ull, 1ull, fd, 0ull);
    if (!T || T == ~0ull) { L(@"[PUMP] %s: mmap failed in the target", p->name); return -1; }
    uint64_t inv_s = g_pump_sign(inv), setarg = SEL_("setArgument:atIndex:");
    uint64_t sig = C(call, ctx, msg, 1, 3, CLS_("NSMethodSignature"), SEL_("signatureWithObjCTypes:"), pump_cstr(p, "QQQQQQQQQ")); if (!sig) return -1;
    // The trigger. A turn must run exactly once, and never without a trigger: a run on its own repeats the previous
    // turn - a call made twice, an object released twice (SpringBoard crash in objc_release, 12:32), and for the
    // exception exchange a second reply plus a receive that swallows the next exception (SpringBoard's main thread
    // waits for ever). A VNODE source could not guarantee that: with WRITE | EXTEND | ATTRIB it ran 3002 times for
    // 3000 triggers (file-attribute events of a file that is written through its mappings all the time), with WRITE
    // alone still now and then inside SpringBoard. So the trigger is a token: this app appends one byte to the file,
    // a READ source in the target fires while its descriptor is not at the end of the file, and the first call of
    // every run reads exactly one byte. No unread byte, no run.
    if ((int64_t)C(call, ctx, pump_sym("lseek"), 0, 3, fd, 0ull, 2ull /* SEEK_END */) < 0) { L(@"[PUMP] %s: lseek failed in the target", p->name); return -1; }
    uint64_t slots[PUMP_K + 3]; uint64_t *tab = (uint64_t *)(p->L + PTRS);
    // Loop mode (every queue but the main queue): the dispatch source costs a trip through libdispatch's event thread
    // and a hand-over to a worker per turn. Instead the turn list ends by queueing itself again, and its first call
    // waits in kevent() for the same condition the source waited for (the descriptor is not at the end of the file):
    // the queue's thread sits in that kevent() between turns and is woken directly by this app's write. The second
    // call reads the token as before. No byte, no return from kevent(), no run - also when this app is gone.
    int loop = 0; uint64_t kq = 0, evbuf = 0;
    if (queue != pump_sym("_dispatch_main_q") && g_pump_loop) {
        kq = C(call, ctx, pump_sym("kqueue"), 0, 0); evbuf = C(call, ctx, pump_sym("malloc"), 0, 1, 128ull);
        struct kevent ch; EV_SET(&ch, fd, EVFILT_READ, EV_ADD | EV_ENABLE, 0, 0, NULL); uint64_t tch; void *lch = pump_scratch(p, sizeof ch, &tch); memcpy(lch, &ch, sizeof ch);
        int e = kq < 100000 && evbuf ? (int32_t)C(call, ctx, pump_sym("kevent"), 0, 6, kq, tch, 1ull, 0ull, 0ull, 0ull) : -1;
        if (!e) loop = 1; else L(@"[PUMP] %s: no kqueue in the target (0x%llx, %d) - dispatch source instead", p->name, kq, e);
    }
    int nel = PUMP_K + 1 + 2 * loop;        // (loop mode: the wait) token call, PUMP_K slots, (loop mode: the call that queues the next turn)
    // The byte is read into memory of the target's heap, NOT into the shared file's own mapping: a read() whose
    // buffer is a page of the file it reads holds the file's lock while the copy faults on that page, and when the
    // page has to come from the file again the fault waits for that lock for ever. Seen 2026-11-20 15:54: the pump's
    // thread stuck in read(), the dead-man's thread behind it, SpringBoard killed by its watchdog after 60 s.
    uint64_t tokbuf = C(call, ctx, pump_sym("malloc"), 0, 1, 64ull); if (!tokbuf) { L(@"[PUMP] %s: no token buffer in the target", p->name); return -1; }
    { uint64_t *f = (uint64_t *)(p->L + TOK_FR); memset(f, 0, PUMP_FRAME); f[0] = fd; f[1] = tokbuf; f[2] = 1; }
    { uint64_t *f = (uint64_t *)(p->L + KQ_FR); memset(f, 0, PUMP_FRAME); f[0] = kq; f[3] = evbuf; f[4] = 1; }          // kevent(kq, NULL, 0, evbuf, 1, NULL)
    uint64_t invoke_s = g_pump_sign(inj_there((uint64_t)class_getMethodImplementation(NSInvocation.class, @selector(invoke)) & USTRIP));
    for (int i = 0; i < nel + 1; i++) {         // the elements of the list, then the master invocation that runs them
        uint64_t iv = C(call, ctx, msg, 1, 3, CLS_("NSInvocation"), SEL_("invocationWithMethodSignature:"), sig); if (!iv) return -1;
        uint64_t *v = tab + 8 * i, arr = 0;
        int j = i - loop;                       // position without the wait: 0 token, 1..PUMP_K slots
        if (loop && i == 0) { v[0] = g_pump_sign(pump_sym("kevent")); v[1] = T + KQ_RET; v[2] = T + KQ_FR; v[3] = PUMP_FRAME; slots[i] = iv; }
        else if (j == 0) { v[0] = g_pump_sign(pump_sym("read")); v[1] = T + TOK_RET; v[2] = T + TOK_FR; v[3] = PUMP_FRAME; slots[i] = iv; }
        else if (j <= PUMP_K) { v[0] = inv_s; v[1] = T + SLOT(j - 1) + O_R0; v[2] = T + SLOT(j - 1) + O_VAR; v[3] = PUMP_FRAME; slots[i] = iv; }
        else if (i < nel) { v[0] = g_pump_sign(pump_sym("dispatch_async_f")); v[1] = T + RQ_RET; v[2] = T + RQ_FR; v[3] = PUMP_FRAME; slots[i] = iv; }      // (its frame is filled in below, when the master exists)
        else {
            memcpy(tab + 60, slots, 8 * nel);
            arr = C(call, ctx, msg, 0, 4, C(call, ctx, msg, 0, 2, CLS_("NSArray"), SEL_("alloc")), SEL_("initWithObjects:count:"), T + PTRS + 8 * 60, (uint64_t)nel); if (!arr) return -1;
            v[0] = arr; v[1] = SEL_("makeObjectsPerformSelector:withObject:"); v[2] = SEL_("invokeUsingIMP:"); v[3] = inv_s;
        }
        for (uint64_t k = 0; k < 4; k++) C(call, ctx, msg, 0, 4, iv, setarg, T + PTRS + 8 * (8 * i + k), k);
        if (i == nel && loop) {
            uint64_t *f = (uint64_t *)(p->L + RQ_FR); memset(f, 0, PUMP_FRAME); f[0] = queue; f[1] = iv; f[2] = invoke_s;
            C(call, ctx, pump_sym("dispatch_async_f"), 0, 3, queue, iv, invoke_s);          // the first turn: from now on the queue's thread waits in read()
        } else if (i == nel) {
            uint64_t src = C(call, ctx, pump_sym("dispatch_source_create"), 0, 4, pump_sym("_dispatch_source_type_read"), fd, 0ull, queue); if (!src) return -1;
            C(call, ctx, pump_sym("dispatch_set_context"), 0, 2, src, iv);
            C(call, ctx, pump_sym("dispatch_source_set_event_handler_f"), 0, 2, src, invoke_s);
            C(call, ctx, pump_sym("dispatch_resume"), 0, 1, src);
        }
    }
    p->nop = pump_fn("objc_retain"); return 0;
}

// Called (main thread only) while a call waits for the target. A hook that fires in the target during that call has
// to run on this same thread (Hook.m), exactly as it would nest on SpringBoard's main thread in a real tweak.
void (*g_pump_idle)(void); int (*g_pump_is_tweak_thread)(void);
static int on_tweak_thread(void) { return g_pump_is_tweak_thread ? g_pump_is_tweak_thread() : pthread_main_np(); }
void pump_begin(Pump *p) {
    if (!g_pump_idle || !on_tweak_thread()) { pthread_mutex_lock(&p->lock); return; }
    while (pthread_mutex_trylock(&p->lock)) { g_pump_idle(); usleep(200); }
}
void pump_end(Pump *p) { pthread_mutex_unlock(&p->lock); }
void *pump_frame(Pump *p, int slot) { return p->L + SLOT(slot) + O_FR; }
void *pump_ret(Pump *p, int slot) { return p->L + SLOT(slot) + O_RET; }
void pump_set(Pump *p, int slot, uint64_t fn, int alias, uint32_t framelen) {
    uint64_t *var = (uint64_t *)(p->L + SLOT(slot) + O_VAR);
    var[0] = fn; var[1] = p->T + SLOT(slot) + O_RET; var[2] = alias >= 0 ? p->T + SLOT(alias) + O_RET : p->T + SLOT(slot) + O_FR;
    var[3] = framelen < PUMP_FRAME ? PUMP_FRAME : ((framelen + 15) & ~15u);
}
void pump_set_at(Pump *p, int slot, uint64_t fn, uint64_t frame) { uint64_t *var = (uint64_t *)(p->L + SLOT(slot) + O_VAR); var[0] = fn; var[1] = p->T + SLOT(slot) + O_RET; var[2] = frame; var[3] = PUMP_FRAME; }
// The end of a turn wakes this app: its last slot (when it is free) calls os_sync_wake_by_address_all() in the target on
// the result word of the last call, and pump_run() sleeps on that word in the shared file until then. Before 2.0.6 it
// looked every 0.5 ms instead: 2600 wake-ups a second with SpringBoard idle, which people saw as battery drain.
// g_nowake: the wake-up did not come although the answer was there, three times: back to looking.
static volatile int g_nowake;
int pump_run(Pump *p, int n, int timeout_ms) {
    for (int i = n; i < PUMP_K; i++) { memset(pump_frame(p, i), 0, PUMP_FRAME); pump_set(p, i, p->nop, -1, PUMP_FRAME); }
    volatile uint64_t *last = (volatile uint64_t *)pump_ret(p, PUMP_K - 1); *last = SENT;
    void (*idle)(void) = on_tweak_thread() ? g_pump_idle : NULL;        // (a thread that also has to look for work of its own does not sleep)
    volatile uint64_t *word = NULL; uint64_t wake = n > 0 && n < PUMP_K && !idle && g_nowake < 3 ? pump_fn("os_sync_wake_by_address_all") : 0;
    if (wake) { word = (volatile uint64_t *)pump_ret(p, n - 1); *word = SENT; uint64_t *f = pump_frame(p, PUMP_K - 1);
        f[0] = p->T + SLOT(n - 1) + O_RET; f[1] = 8; f[2] = OS_SYNC_WAKE_BY_ADDRESS_SHARED; pump_set(p, PUMP_K - 1, wake, -1, PUMP_FRAME); __sync_synchronize(); }
    char b = 1; if (pwrite(p->fd, &b, 1, p->end) != 1) { L(@"[PUMP] %s: trigger failed (errno %d)", p->name, errno); return -1; } p->end++;       // the token
    // Waiting for the answer. The target usually answers within a few tens of microseconds, and a usleep() of any
    // length costs 60-100 us here - more than the whole exchange. So: watch the shared word without sleeping for the
    // first 400 us, then in 50 us naps for 20 ms, then in 500 us naps (an idle receive turn of the exception exchange
    // lasts a second: that one must not burn a core).
    // p->patient (set by the exception exchange for a receive turn after turns in which nothing came): nothing is
    // expected soon - no watching at all and long naps, so that an idle SpringBoard costs this app next to nothing.
    // The first hook after such a pause is noticed up to 3 ms late; the turns after it are watched again.
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), now = t0, watch = p->patient ? 0 : 400000; unsigned spins = 0, patient = p->patient;
    while (*last == SENT) {
        if (idle) idle();
        if ((++spins & 31) && now - t0 < watch) { __asm__ volatile("yield"); continue; }
        now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - t0 < watch) continue;
        int slept = 0;
        if (word && *word == SENT && g_nowake < 3) {
            int w = os_sync_wait_on_address_with_timeout((void *)word, SENT, 8, OS_SYNC_WAIT_ON_ADDRESS_SHARED, OS_CLOCK_MACH_ABSOLUTE_TIME, 370000000ull), en = errno; slept = 1; now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (w >= 0) g_nowake = 0;           // (an answer in the same moment as the time limit now and then is no fault)
            if (w < 0 && en != EINTR && en != EFAULT && (en != ETIMEDOUT || *word != SENT)) { if (++g_nowake == 3) L(@"[PUMP] %s: the target's wake-up does not arrive (%d) - looking for the answers instead", p->name, en); }
        }
#ifdef RL_APP_ENGINE        // the app may be asleep in the background: a turn waits until it runs again, or has ended
        if (now - t0 > 1000000000ull) { extern int inj_target_alive(void); if (!inj_target_alive()) return -1; if (!slept) usleep(now - t0 > 10000000000ull ? 20000 : 2000); continue; }
#endif
        if (now - t0 > (uint64_t)timeout_ms * 1000000ull) { L(@"[PUMP] %s: no answer within %d ms", p->name, timeout_ms); return -1; }
        if (!slept) usleep(word && *word != SENT ? 50 : patient >= 5 ? 3000 : patient ? 1000 : now - t0 < 20000000 ? 50 : 500);
    }
    return 0;
}
uint64_t pump_callv(Pump *p, uint64_t fn, const uint64_t a[8], int retain) {
    pump_begin(p); uint64_t *f = pump_frame(p, 0); memset(f, 0, PUMP_FRAME); memcpy(f, a, 64); pump_set(p, 0, fn, -1, PUMP_FRAME);
    if (retain) pump_set(p, 1, pump_fn("objc_retain"), 0, PUMP_FRAME);
    uint64_t r = pump_run(p, retain ? 2 : 1, 10000) ? 0 : *(uint64_t *)pump_ret(p, 0); pump_end(p); return r;
}
uint64_t pump_call(Pump *p, uint64_t fn, int n, ...) {
    uint64_t a[8] = {0}; va_list ap; va_start(ap, n); for (int i = 0; i < n && i < 8; i++) a[i] = va_arg(ap, uint64_t); va_end(ap);
    return pump_callv(p, fn, a, 0);
}
