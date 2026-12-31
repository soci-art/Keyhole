// Hook.m - Objective-C method hooks in SpringBoard without code of ours inside it (CydiaSubstrate / ElleKit API).
//
// MSHookMessageEx(class, selector, replacement, &original):
//   * the original IMP is kept in SpringBoard under an alias selector ("rl_orig_<n>_<selector>"),
//   * the method's IMP becomes an entry of "the gate" (below): real code of SpringBoard that jumps through a pointer
//     slot of ours. While this app is there the slot cannot be read, so calling the method faults - with every
//     register of the call intact.
// iOS 27 lets a hardened process change a thread's registers in one way only: the state returned in an exception
// reply sent by the process itself (thread_set_state is refused, and so is a reply state from another pid -
// "policy 15"). So SpringBoard is its own exception server: the main thread's EXC_BAD_ACCESS port belongs to
// SpringBoard (Inject.m, behavior EXCEPTION_STATE), and the background pump runs mach_msg() there - receive an
// exception into shared memory, send the reply this app has written. This app only decides what the registers in
// the reply are:
//   1. entry: the registers of the message are the method's arguments. The replacement function of the tweak - a
//      normal local C function - is called with self and the object arguments converted (Bridge.m).
//   2. every call the replacement makes into SpringBoard (messages to proxies, %orig) is executed by that same
//      waiting thread: reply state = ___invoking___(fn, return registers, frame) with a faulting return address;
//      the next exception is the return (or a nested hook).
//   3. return: reply state = ___invoking___(`ret`, scratch, frame holding x0/x1/d0-d3), lr = the caller. That loads
//      the result registers and returns to the caller of the hooked method.
// So hook code runs "on" SpringBoard's main thread as far as SpringBoard can tell. Only the main thread has that
// exception port: a hooked method must not be called on another thread of SpringBoard.
// The original implementation (%orig) is objc_msgSend(self, alias selector, ...). `*original` is one of a fixed set
// of local trampolines that capture the argument registers and do that remote call.
// The same entries serve the methods of tweak-defined classes (their twins in SpringBoard, Bridge.m), %new methods
// and blocks passed to SpringBoard.
#include <os/lock.h>
#import "Bridge.h"
#import "Inject.h"
#include <mach/mach.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <ptrauth.h>
#include <sys/mman.h>
#include <mach-o/loader.h>
#include <stddef.h>

#define USTRIP 0x7fffffffffull
#ifndef RL_EP                                           // prefix of this engine's symbols (AppEngine/: the engine is compiled once more for each app it can enter)
#define RL_EP ""
#endif
#define RL_MAXENT 2048
#define RL_MAXSTUB 256
#define FA_RET     0x801ull                             // misaligned on purpose (see Inject.m, FA_SLOW): the return address of calls on the parked thread
#define PARK(d)    (0x8000u + 0x800u * (d))             // per nesting level in the background pump's file: frame +0, return registers +0x400
#define MAXDEPTH   12
#define NEON_OFF   0xF200u                              // NEON state scratch in the same file
#define XBUF       0xF800u                              // exception message / reply buffer of the in-SpringBoard server
#define XBUFSZ     0x700u
#define XSND       0xF000u                              // its reply buffer
#define DM_BUF     0xE800u                              // dead-man switch: receive buffer, two replies, "fired" mark
#define DM_REP     0xEB00u
#define DM_REP2    0xEC80u
#define DM_MARK    0xEE00u
#define DM_HELD    0xEE80u                              // the answer "run on unchanged" to the exception this app is working on (see deadman_setup)
#define BLK_OFF    0x18000u                             // block objects for SpringBoard, in the same file
#define BLK_SIZE   0x100u
#define BLK_MAX    96

typedef struct { uint64_t x[29], fp, lr, sp, pc; uint32_t cpsr, flags; } rstate;
typedef struct { __uint128_t v[32]; uint32_t fpsr, fpcr; } rneon;
#pragma pack(push, 4)
typedef struct { mach_msg_header_t h; NDR_record_t ndr; int32_t exc; uint32_t ncode; int64_t code[2]; int32_t flavor; uint32_t cnt; rstate st; } xmsg;   // mach_exception_raise_state
typedef struct { mach_msg_header_t h; NDR_record_t ndr; kern_return_t ret; int32_t flavor; uint32_t cnt; rstate st; } xrep;
#pragma pack(pop)

// One entry per fault address: a hook (MSHookMessageEx), a method whose implementation is local code (a method of a
// tweak class's twin, %new), or a block handed to SpringBoard.
enum { E_HOOK, E_METHOD, E_BLOCK };
typedef struct { uint8_t kind, meta, installed, fam; int stub, hits, off_main, slot, gk; char cname[64], sel[768], types[224]; IMP repl; rl_generic_hook gfn; void *gctx; uint64_t rcls, rsel, alias, orig, rmethod, fimp; const rl_layout *lay;
                 __unsafe_unretained id clsobj; void *blk; uint64_t pred; int parg; volatile int pon; } rl_ent;      // pred: a filter (rl_hook_filter)
static rl_ent *g_ent; static int g_nent, g_nstub, g_stub_ent[RL_MAXSTUB], g_armed = 1; static pthread_mutex_t g_entlock = PTHREAD_MUTEX_INITIALIZER;
static pthread_t g_owner; static int g_depth; static rstate g_entry[MAXDEPTH + 1];
static xmsg g_cur; static int g_have;                   // the exception SpringBoard's main thread is waiting in
static xrep g_reply; static int g_reply_pending;        // its answer, sent together with the next receive
static NSMutableDictionary *g_sigcache;
static volatile int g_pb_waiters;        // threads waiting for the background pump (the idle hook thread makes room)
static int g_retk[MAXDEPTH + 1]; static uint64_t g_rettgt[MAXDEPTH + 1]; static volatile int g_dm_gen, g_lost;   // see rl_parked_call
static void ents(void) { static dispatch_once_t once; dispatch_once(&once, ^{ g_ent = calloc(RL_MAXENT, sizeof(rl_ent)); g_sigcache = [NSMutableDictionary dictionary]; for (int i = 0; i < RL_MAXSTUB; i++) g_stub_ent[i] = -1; }); }
static int ent_new(void) { ents(); pthread_mutex_lock(&g_entlock); int i = g_nent < RL_MAXENT ? g_nent++ : -1; if (i >= 0) { g_ent[i].gk = -1; g_ent[i].stub = -1; } pthread_mutex_unlock(&g_entlock); if (i < 0) rl_log(@"[HOOK] out of hook entries"); return i; }
#define NST 1024
typedef struct { uint64_t x, slot; uint64_t *lslot; int ent; } stub_t;      // one gate entry: address of the stub, address of its pointer slot, our view of the slot
static stub_t g_st[NST]; static int g_nst, g_stused; static volatile int g_frozen;

// ---------------- the exception server inside SpringBoard (driven through the background pump) ----------------
// One turn = one mach_msg() there: send `rep` (the answer to g_cur) if given, then wait for the next exception.
// 0 = g_cur holds a new exception, 1 = nothing arrived in time (the answer was sent), -1 = failed.
// One turn of the background pump: [send `rep`] + receive the next exception (timeout_ms). *skr = result of the send.
// 0 = an exception was received (g_cur), 1 = none within the time, 2 = a message that is no exception, -1 = the pump
// itself did not answer. A turn is never given up early: it may carry a reply or take an exception off the port, and
// either would be lost with it.
static int g_quiet_turns;              // receive turns of the hook thread's main loop that ended without a message, in a row
static int xchg_turn(const xrep *rep, int timeout_ms, uint32_t *skr) {
    Pump *p = &g_pumpB; uint8_t *buf = p->L + XBUF; int k = 0; uint64_t *f; *skr = 0;
    pump_begin(p);
    if (rep) { memcpy(p->L + XSND, rep, rep->h.msgh_size); f = pump_frame(p, k); memset(f, 0, PUMP_FRAME); f[0] = p->T + XSND; f[1] = MACH_SEND_MSG; f[2] = rep->h.msgh_size; pump_set(p, k++, pump_fn("mach_msg"), -1, PUMP_FRAME); g_have = 0; }
    f = pump_frame(p, k); memset(f, 0, PUMP_FRAME); f[0] = p->T + XBUF; f[1] = MACH_RCV_MSG | MACH_RCV_TIMEOUT; f[3] = XBUFSZ; f[4] = g_inj_excname; f[5] = (uint64_t)timeout_ms; pump_set(p, k, pump_fn("mach_msg"), -1, PUMP_FRAME);
    p->patient = rep ? 0 : g_quiet_turns;      // a plain wait after waits in which nothing came: see pump_run
    int e = pump_run(p, k + 1, timeout_ms + 60000); p->patient = 0; uint32_t kr = e ? 0xffffffffu : *(uint32_t *)pump_ret(p, k); if (!e && rep) *skr = *(uint32_t *)pump_ret(p, 0);
    int r = e ? -1 : !kr ? 0 : kr == MACH_RCV_TIMED_OUT ? 1 : -1;
    if (!e) {        // what SpringBoard has to send by itself should this app end before it answers
        xrep *held = (xrep *)(p->L + DM_HELD); int got = !kr && ((xmsg *)buf)->h.msgh_id == 2406; if (got || rep) held->h.msgh_remote_port = MACH_PORT_NULL;
        if (got) { const xmsg *m = (const xmsg *)buf; memset(held, 0, sizeof *held); held->h.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0); held->h.msgh_size = sizeof *held; held->h.msgh_id = 2506; held->ndr = NDR_record; held->flavor = 6; held->cnt = 68;
            held->st = m->st; __sync_synchronize(); held->h.msgh_remote_port = m->h.msgh_remote_port; } }
    if (!e && !kr) { memcpy(&g_cur, buf, sizeof g_cur); if (g_cur.h.msgh_id == 2406) g_have = 1; else r = 2;      // 2406 = mach_exception_raise_state
        // From here on this exception is ours to answer. The dead-man switch answers what it finds in this buffer (an
        // exception the pump received but a dead app never read): taking the reply port out of the buffer keeps it
        // away from an exchange that is under way, should the switch ever fire while this app is only slow.
        if (!g_frozen) ((mach_msg_header_t *)buf)->msgh_remote_port = MACH_PORT_NULL; }
    pump_end(p);
    if (r == -1 && !e) { static int said; if (said++ < 5) rl_log(@"[HOOK] exception server: mach_msg 0x%x", kr); }
    if (r == 2) { static int n; if (n++ < 5) rl_log(@"[HOOK] exception server: dropped a message that is not an exception (id %d, %u bytes)", g_cur.h.msgh_id, g_cur.h.msgh_size); }
    return r;
}
static uint64_t sg(uint64_t addr, uint32_t flags, int lr);
static int hook_of(const xmsg *m);
static void mkrep(xrep *r, kern_return_t ret, const rstate *st);
static int same_fault(const xmsg *a, const xmsg *b) {      // the same thread state raising the same exception again
    return a->exc == b->exc && a->code[0] == b->code[0] && a->code[1] == b->code[1] && ((a->st.pc ^ b->st.pc) & USTRIP) == 0 && a->st.sp == b->st.sp && a->st.fp == b->st.fp && !memcmp(a->st.x, b->st.x, sizeof a->st.x);
}
// Send `rep` (the answer to the exception in g_cur) and receive the next exception.  0 = received, 1 = none yet, -1 = failed.
//
// A reply can be refused (MACH_SEND_INVALID_DEST) although the thread is alive: the kernel gave up waiting for the
// answer (its exception RPC was aborted, the reply port is gone) and let the thread run into the same fault again.
// That thread then waits with a NEW exception - same state, new reply port, new signing diversifier - and the answer
// it needs is the one that was refused. Until 2026-11-20 this case returned -1 and the newly received exception was
// dropped: SpringBoard's main thread waited for ever and its watchdog killed SpringBoard a minute later (four times
// on the iPhone, always after "a reply was not accepted").
#ifdef RL_APP_ENGINE
// In an app the exception port is the whole task's: its methods are also called on other threads, and a hook is code
// for the main thread. A call on another thread is answered at once with the original method (or, for a block, with
// a function that returns 0), whatever the main thread is waiting for meanwhile.
static uint64_t g_main_lo, g_main_hi, retzero(void);
static int foreign(void) { uint64_t sp = g_cur.st.sp & USTRIP; return g_main_hi && !(sp > g_main_lo && sp <= g_main_hi); }
static int filter_step(xrep *a);
static int turn(const xrep *rep, int timeout_ms, uint32_t *skr) {
    int r = xchg_turn(rep, timeout_ms, skr);
    for (int flt = 0; r == 0; ) {
        xrep a; uint32_t ignored; flt = filter_step(&a); if (flt) { r = xchg_turn(&a, timeout_ms, &ignored); continue; } if (!foreign()) break; int i = hook_of(&g_cur);
        if (i >= 0) { rl_ent *h = &g_ent[i]; rstate st = g_cur.st; uint32_t fl = st.flags; uint64_t to = h->orig ? h->orig : retzero();
            if (!h->off_main++) rl_log(@"[HOOK] %c[%s %s] is also called on other threads: the original runs there", h->meta ? '+' : '-', h->cname, h->sel);
            st.pc = sg(to & USTRIP, fl, 0); st.lr = sg(st.lr & USTRIP, fl, 1); st.flags = inj_state_flags(fl); mkrep(&a, KERN_SUCCESS, &st); }
        else { rl_log(@"[HOOK] exception %d (codes 0x%llx 0x%llx) at pc 0x%llx on another thread is not a hook - passing it on", g_cur.exc, g_cur.code[0], g_cur.code[1], g_cur.st.pc & USTRIP); mkrep(&a, KERN_FAILURE, NULL); }
        r = xchg_turn(&a, timeout_ms, &ignored);
    }
    return r;
}
// A filter: before the original runs, one array argument is replaced by [array filteredArrayUsingPredicate:pred]. The
// thread that called the method does that itself, whichever it is: its fault is answered with a call to
// ___invoking___(objc_msgSend, ...), which "returns" to FA_FLT; that second fault is answered with the registers of the
// first one, the new array in its place and pc at the original. No local code and no other thread takes part.
#define FA_FLT 0x805ull
#define NFLT 4
static struct { int used, ent; uint64_t sp; rstate E; } g_flt[NFLT]; static uint64_t g_flt_send, g_flt_sel;
static int filter_step(xrep *a) {
    if (g_cur.exc != EXC_BAD_ACCESS) return 0; uint8_t *L = g_pumpB.L + PARK(0); uint64_t T = g_pumpB.T + PARK(0); uint32_t fl = g_cur.st.flags; rstate st;
    if ((uint64_t)g_cur.code[1] == FA_FLT) {
        for (int k = 0; k < NFLT; k++) { if (!g_flt[k].used || g_flt[k].sp != g_cur.st.sp) continue; rl_ent *h = &g_ent[g_flt[k].ent]; g_flt[k].used = 0;
            st = g_flt[k].E; st.x[h->parg] = RL_X(L + 0x200 * k + 0x100, 0); st.pc = sg(h->orig & USTRIP, fl, 0); st.lr = sg(st.lr & USTRIP, fl, 1); st.flags = inj_state_flags(fl); mkrep(a, KERN_SUCCESS, &st); return 1; }
        return 0; }
    int i = hook_of(&g_cur); if (i < 0 || !g_ent[i].pred) return 0; rl_ent *h = &g_ent[i]; h->hits++; int k = 0; while (k < NFLT && g_flt[k].used) k++;
    st = g_cur.st;
    if (!h->pon || k == NFLT || !st.x[h->parg]) { st.pc = sg(h->orig & USTRIP, fl, 0); st.lr = sg(st.lr & USTRIP, fl, 1); }
    else { g_flt[k].used = 1; g_flt[k].ent = i; g_flt[k].sp = st.sp; g_flt[k].E = st;
        uint8_t *f = L + 0x200 * k; memset(f, 0, 0x200); RL_X(f, 0) = st.x[h->parg]; RL_X(f, 1) = g_flt_sel; RL_X(f, 2) = h->pred;
        st.x[0] = g_flt_send; st.x[1] = T + 0x200 * k + 0x100; st.x[2] = T + 0x200 * k; st.x[3] = RL_FRAME; st.pc = sg(pump_invoking(), fl, 0); st.lr = sg(FA_FLT, fl, 1); }
    st.flags = inj_state_flags(fl); mkrep(a, KERN_SUCCESS, &st); return 1;
}
static void main_stack(void) {      // the main thread's stack tells its exceptions from those of the other threads
    uint64_t mt = rl_c("pthread_main_thread_np", 0); if (!mt) return;
    uint64_t hi = rl_c("pthread_get_stackaddr_np", 1, mt) & USTRIP, size = rl_c("pthread_get_stacksize_np", 1, mt); if (hi && size) { g_main_lo = hi - size; g_main_hi = hi; }
}
#else
#define turn xchg_turn
#endif
static int g_resent; int g_test_abort_next; int rl_test_resent(void) { return g_resent; }
static int xchg(const xrep *rep, int timeout_ms) {
    xmsg prev = g_cur; xrep r2; uint32_t skr = 0;
    for (int attempt = 0;; attempt++) {
        int r = turn(rep, timeout_ms, &skr);
        if (!skr) return r == 2 ? 1 : r;
        static int n; int say = n++ < 20;
        if (say) rl_log(@"[HOOK] a reply was not accepted (0x%x): answered exception %d code 0x%llx 0x%llx pc 0x%llx%s", skr, prev.exc, prev.code[0], prev.code[1], prev.st.pc & USTRIP, *(volatile uint8_t *)(g_pumpB.L + DM_MARK) ? " [the dead-man switch has fired]" : "");
        if (attempt >= 5) { rl_log(@"[HOOK] giving up on that reply after %d attempts", attempt); return -1; }
        for (int w = 0; r != 0 && w < 6; w++) { r = turn(NULL, 500, &skr); if (r < 0) return -1; }      // the thread has not come back yet: wait for it (3 s)
        if (r) { rl_log(@"[HOOK] the thread that was waiting did not raise an exception again"); return -1; }
        if (!same_fault(&prev, &g_cur)) {        // something else happened first: hand it to the caller, it is waiting for an answer
            rl_log(@"[HOOK] after the refused reply the thread raised a different exception (%d code 0x%llx 0x%llx pc 0x%llx) - handling that one", g_cur.exc, g_cur.code[0], g_cur.code[1], g_cur.st.pc & USTRIP); return 0; }
        // the same fault again: the same answer, addressed and signed for the new exception
        r2 = *rep; r2.h.msgh_remote_port = g_cur.h.msgh_remote_port; r2.h.msgh_id = g_cur.h.msgh_id + 100; r2.ndr = g_cur.ndr;
        if (r2.h.msgh_size > 36) { uint32_t fl = g_cur.st.flags; r2.st.pc = sg(rep->st.pc & USTRIP, fl, 0); r2.st.lr = sg(rep->st.lr & USTRIP, fl, 1); r2.st.flags = inj_state_flags(fl); }
        rep = &r2; prev = g_cur; g_resent++;
        if (say) rl_log(@"[HOOK] the thread raised the same exception again - reply sent again (%d so far)", g_resent);
    }
}
static void mkrep(xrep *r, kern_return_t ret, const rstate *st) {
    memset(r, 0, sizeof *r); r->h.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0); r->h.msgh_size = st ? sizeof *r : 36;
    r->h.msgh_remote_port = g_cur.h.msgh_remote_port; r->h.msgh_id = g_cur.h.msgh_id + 100; r->ndr = g_cur.ndr; r->ret = ret;
    if (st) { r->flavor = 6; r->cnt = 68; r->st = *st; }
}
// NEON registers of the waiting thread (thread_get_state is allowed; only needed for floating-point arguments)
static int neon_get(rneon *n) {
    Pump *p = &g_pumpB; *(uint32_t *)(p->L + NEON_OFF) = sizeof(rneon) / 4; uint64_t a[8] = { g_inj_main_thread_port, 17, p->T + NEON_OFF + 16, p->T + NEON_OFF };
    uint32_t kr = (uint32_t)pump_callv(p, pump_fn("thread_get_state"), a, 0); if (kr) { rl_log(@"[HOOK] thread_get_state(NEON) 0x%x", kr); return -1; }
    memcpy(n, p->L + NEON_OFF + 16, sizeof *n); return 0;
}
// pc / lr of a reply state: A key, modifier = discriminator blended with the diversifier the kernel put into the
// flags of the state it sent (new for every exception)
static uint64_t sg(uint64_t addr, uint32_t flags, int lr) {
    uint64_t disc = lr ? 0x77D3 : 0x7481, div = flags & 0xff000000u, mod = div ? (disc << 48) | div : disc;
    NSString *k = [NSString stringWithFormat:@"%llx %llx", addr, mod]; NSNumber *c;
    @synchronized (g_sigcache) { c = g_sigcache[k]; } if (c) return c.unsignedLongLongValue;
    uint64_t s = inj_sign(1, addr & USTRIP, mod); @synchronized (g_sigcache) { if (g_sigcache.count > 4096) [g_sigcache removeAllObjects]; g_sigcache[k] = @(s); } return s;
}
static uint64_t ret_gadget(void) {      // signed pointer (A key, zero modifier) to a plain `ret` in the shared cache
    static uint64_t g; if (g) return g; const uint32_t *p = (const uint32_t *)pump_own("getpid");
    for (int i = 0; i < 16; i++) if (p[i] == 0xd65f03c0) { g = inj_sign(1, inj_there((uint64_t)(p + i)), 0); break; } return g;
}
static int hook_of(const xmsg *m) {     // index of the entry an exception belongs to, -1 = FA_RET, -2 = something else
    uint64_t a = (uint64_t)m->code[1]; if (m->exc != EXC_BAD_ACCESS) return -2; if (a == FA_RET) return -1;
    for (int k = 0; k < g_stused; k++) if (g_st[k].slot == a) return (m->st.pc & USTRIP) == g_st[k].x + 8 ? g_st[k].ent : -2;        // the stub's load of its slot
    return -2;
}

static void handle_hook(int idx); static int gate_set(int k, uint64_t target);
// g_owner = the local thread that is running hook code right now; it alone drives the parked SpringBoard thread
int rl_parked(void) { return g_depth > 0 && pthread_equal(pthread_self(), g_owner); }
// one call on the parked thread: ___invoking___(fn, return registers, frame, size). Its return address is a gate entry
// (one per nesting level) whose slot holds the return address of the hooked method: while this app is there the return
// faults and comes back here; once the gate is open it goes on to the caller of the hooked method. (Until 1.0.13 it was
// the invalid address FA_RET: a call that returned after this app had ended left SpringBoard's main thread waiting
// there for ever, and its watchdog restarted it a minute later.)
int rl_parked_call(uint64_t fn, const void *frame, uint32_t flen, void *ret) {
    int d = g_depth; Pump *p = &g_pumpB; if (g_lost && g_lost == d) return -1; if (d < 1 || d > MAXDEPTH || flen > 0x400 || !g_have) return -1;
    memcpy(p->L + PARK(d), frame, flen); if (flen < RL_FRAME) flen = RL_FRAME;
    rstate st = g_entry[d]; uint32_t fl = g_cur.st.flags;
    st.x[0] = fn; st.x[1] = p->T + PARK(d) + 0x400; st.x[2] = p->T + PARK(d); st.x[3] = (flen + 15) & ~15u;
    uint64_t back = FA_RET, to = st.lr & USTRIP; int k = g_retk[d] - 1;
    if (k >= 0) { if (g_rettgt[d] != to) { if (gate_set(k, to)) return -1; g_rettgt[d] = to; } back = g_st[k].x; }
    st.pc = sg(pump_invoking(), fl, 0); st.lr = sg(back, fl, 1); st.flags = inj_state_flags(fl);
    xrep rep; mkrep(&rep, KERN_SUCCESS, &st); const xrep *send = &rep; int waited = 0, gen = g_dm_gen;
    for (;;) {
        // short turns: the background pump also carries the dead-man switch's heartbeat, which must get its turn
        // while a long call is running in SpringBoard (a 5 s receive here once kept it out for longer than the deadline)
        int r = xchg(send, 500); send = NULL;
        if (r < 0) { rl_log(@"[HOOK] lost the parked thread during a call"); return -1; }
        if (r == 1 && k >= 0 && (gen != g_dm_gen || *(volatile uint8_t *)(p->L + DM_MARK))) {       // SpringBoard had opened the gate meanwhile: the call may have returned to the caller without this app
            rl_log(@"[HOOK] SpringBoard ran on by itself during a call: this hook is given up"); g_lost = d; return -1; }
        if (r == 1) { if (g_pb_waiters) usleep(2000); if (++waited >= 240) { rl_log(@"[HOOK] a call on the parked thread did not return within 2 minutes"); return -1; } continue; }
        int i = hook_of(&g_cur); if (i == -1) break;
        if (i >= 0) { handle_hook(i); send = g_reply_pending ? &g_reply : NULL; g_reply_pending = 0; continue; }
        rl_log(@"[HOOK] SpringBoard crashed inside a call (exception %d at 0x%llx) - passing it on", g_cur.exc, g_cur.code[1]);
        mkrep(&g_reply, KERN_FAILURE, NULL); xchg(&g_reply, 100); return -1;
    }
    memcpy(ret, p->L + PARK(d) + 0x400, RL_FRAME); return 0;
}

// ---------------- running a hook ----------------
extern void rl_local_invoke(void *fn, void *retbuf, void *frame, uint64_t size);
typedef struct { void *isa; int32_t flags, reserved; void *invoke; void *desc; } blk_hdr;
// g_cur = the fault at the entry's address: the registers are the arguments SpringBoard passed. They are converted
// to local values, the local function runs, and the answer (in g_reply) returns its result to the caller.
static void handle_hook(int idx) {
    rl_ent *h = &g_ent[idx]; int d = ++g_depth; rneon nn; Pump *p = &g_pumpB;
    if (!h->hits++ && h->kind == E_HOOK) rl_log(@"[HOOK] first call of %c[%s %s] (hook code on %s thread)", h->meta ? '+' : '-', h->cname, h->sel, rl_on_tweak_thread() ? "the tweak" : "the hook");
    if (d > MAXDEPTH) { rl_log(@"[HOOK] hooks nested too deep"); g_depth--; mkrep(&g_reply, KERN_FAILURE, NULL); g_reply_pending = 1; return; }
    rstate E = g_cur.st; g_entry[d] = E; const rl_layout *L = h->lay; uint8_t f[RL_FRAME] = {0}, ret[RL_FRAME] = {0}, out[RL_FRAME] = {0}; memcpy(f, E.x, 72);     // x0-x8
    uint64_t x0 = 0, x1 = 0; int first = h->kind == E_BLOCK ? 1 : 2, orphan = 0;
    @autoreleasepool {
        int fp = 0; for (int i = 0; i < L->nargs; i++) if (L->arg[i].kind == RL_FP) fp = 1;
        if (fp && !neon_get(&nn)) memcpy(f + 0x50, nn.v, 128);
        NSMutableArray *keep = [NSMutableArray array]; struct { uint64_t rem; void *loc; uint16_t size; uint8_t isobj; } io[8]; int nio = 0;
        uint64_t stret_remote = 0; NSMutableData *stret_local = nil; id selfobj = nil; void *fn = (void *)h->repl;
        if (L->ret.kind == RL_INDIRECT) { stret_remote = RL_X(f, 8); stret_local = [NSMutableData dataWithLength:L->ret.size]; RL_X(f, 8) = (uint64_t)stret_local.mutableBytes; }
        if (h->kind == E_BLOCK) { blk_hdr *bh = h->blk; selfobj = (__bridge id)h->blk; [keep addObject:selfobj]; RL_X(f, 0) = (uint64_t)h->blk; fn = ptrauth_auth_and_resign(bh->invoke, ptrauth_key_asia, &bh->invoke, ptrauth_key_asia, 0); }
        else { selfobj = h->meta ? (id)rl_local_class(RL_X(f, 0)) : rl_import(RL_X(f, 0), 1, 0); if (selfobj) [keep addObject:selfobj]; RL_X(f, 0) = (uint64_t)(__bridge void *)selfobj; RL_X(f, 1) = (uint64_t)(void *)sel_registerName(h->sel); }
        // A method of a tweak class, called on an object that an earlier run of this app left in SpringBoard: there is
        // no state for it here (the tweak's code would read ivars that do not exist). It gets what the method is
        // without this app: the implementation above the tweak's class, or nothing and 0.
        if (h->kind == E_METHOD && !h->meta && ((rl_remote_class_is_tweak(h->rcls) && !rl_tweak_object_is_live(selfobj) && !(h->fam == 2 && rl_tweak_object_born(selfobj))) ||
                                                 (rl_remote_class_is_standin(h->rcls) && rl_as_proxy(selfobj)))) {       // (a stand-in of this run comes back as its local object)
            static int said; if (said++ < 5) rl_log(@"[HOOK] -[%s %s] called on an object left by an earlier run of this app: answered by %s", h->cname, h->sel, h->orig ? "the class above" : "nothing");
            orphan = 1;
            if (h->orig) { rstate st = E; uint32_t fl = g_cur.st.flags; st.pc = sg(h->orig & USTRIP, fl, 0); st.lr = sg(E.lr & USTRIP, fl, 1); st.flags = inj_state_flags(fl);
                g_depth--; mkrep(&g_reply, KERN_SUCCESS, &st); g_reply_pending = 1; return; }
        }
        for (int i = first; i < L->nargs; i++) { const rl_slot *s = &L->arg[i]; uint64_t *x = &RL_X(f, s->reg);
            if (s->kind == RL_INDIRECT) { uint64_t t; void *l = rl_scratch(s->size, &t); rl_c("memcpy", 3, t, *x, (uint64_t)s->size);
                NSData *c = [NSData dataWithBytes:l length:s->size]; [keep addObject:c]; *x = (uint64_t)c.bytes; continue; }
            if (s->kind != RL_INT) continue;
            if (s->type == '@') { id o = s->sub == '?' ? rl_block_import(*x, 0) : rl_import(*x, 0, 0); if (o) [keep addObject:o]; *x = (uint64_t)(__bridge void *)o; }
            else if (s->type == '#') *x = (uint64_t)(__bridge void *)rl_local_class(*x);
            else if (s->type == ':') *x = (uint64_t)(void *)rl_local_sel(*x);
            else if (s->type == '*' && *x) { NSString *c = rl_string(*x); [keep addObject:c ?: @""]; *x = (uint64_t)c.UTF8String; }
            else if (s->type == '^' && *x && s->psize && nio < 8) {         // a pointer the callee reads or writes through: a local copy, written back afterwards
                NSMutableData *b = [NSMutableData dataWithLength:s->psize]; [keep addObject:b];
                if (!s->pobj) { uint64_t t; void *l = rl_scratch(s->psize, &t); rl_c("memcpy", 3, t, *x, (uint64_t)s->psize); memcpy(b.mutableBytes, l, s->psize); }
                io[nio].rem = *x; io[nio].loc = b.mutableBytes; io[nio].size = s->psize; io[nio].isobj = s->pobj; nio++; *x = (uint64_t)b.mutableBytes; } }
        if (h->fam == 2 && selfobj) CFRetain((__bridge CFTypeRef)selfobj);         // an init method consumes its receiver
        @try { if (orphan) {} else if (h->gfn) h->gfn(h->gctx, h->types, h->stub, f, ret); else rl_local_invoke(fn, ret, f, RL_FRAME); }
        @catch (id e) { rl_log(@"[HOOK] exception in the local code of %s: %@", h->sel, e); memset(ret, 0, sizeof ret); }
        const rl_slot *s = &L->ret; x0 = RL_X(ret, 0); x1 = RL_X(ret, 1);
        if (s->kind == RL_INT && s->type == '@') { id res = (__bridge id)(void *)x0; NSMutableArray *owned = [NSMutableArray array]; x0 = rl_export(res, owned);
            if (h->fam) {       // the caller expects +1 (and, for init, has given up the receiver)
                if (owned.count) [owned removeAllObjects]; else if (x0 && !(h->fam == 2 && res == selfobj)) rl_c("objc_retain", 1, x0);
                if (h->fam == 2 && res != selfobj) rl_release_later(E.x[0]);
                if (res) CFRelease((__bridge CFTypeRef)res); }
            else for (NSNumber *n in owned) { uint64_t r = n.unsignedLongLongValue; if (!rl_block_unuse(r)) rl_c("objc_autorelease", 1, r); } }      // lands in the parked thread's pool
        else if (s->kind == RL_INT && s->type == '#') x0 = rl_remote_class((__bridge Class)(void *)x0);
        else if (s->kind == RL_INT && s->type == ':') x0 = x0 ? rl_sel(sel_getName((SEL)(void *)x0)) : 0;
        else if (s->kind == RL_INT && s->type == '*') x0 = x0 ? rl_c("strdup", 1, rl_cstr((const char *)x0)) : 0;
        else if (s->kind == RL_FP) memcpy(out + 0x50, ret + 0x50, 64);
        else if (s->kind == RL_INDIRECT && stret_remote) { uint64_t t; void *l = rl_scratch(s->size, &t); memcpy(l, stret_local.bytes, s->size); rl_c("memcpy", 3, stret_remote, t, (uint64_t)s->size); }
        for (int i = 0; i < nio; i++) { uint64_t t; void *l = rl_scratch(io[i].size, &t);
            if (io[i].isobj) { id o = (__bridge id)*(void **)io[i].loc; if (!o) continue; NSMutableArray *owned = [NSMutableArray array]; *(uint64_t *)l = rl_export(o, owned);
                for (NSNumber *n in owned) rl_c("objc_autorelease", 1, n.unsignedLongLongValue); }
            else memcpy(l, io[i].loc, io[i].size);
            rl_c("memcpy", 3, io[i].rem, t, (uint64_t)io[i].size); }
    }
    if (g_test_abort_next && g_inj_local && d == 1) {      // self test: the kernel gives this exception exchange up while the hook code runs
        g_test_abort_next = 0; kern_return_t k = thread_abort((thread_act_t)g_inj_main_thread_port); usleep(100000);
        rl_log(@"[TEST] thread_abort of the thread that waits in the hook: 0x%x", k); }
    if (g_lost == d) { g_lost = 0; g_depth--; g_reply_pending = 0; return; }        // nobody waits for this answer any more
    // back to the caller: ___invoking___(ret, scratch, frame) loads x0 / x1 / d0-d3 from the frame and returns to lr
    RL_X(out, 0) = x0; RL_X(out, 1) = x1; RL_X(out, 8) = E.x[8]; memcpy(p->L + PARK(d), out, RL_FRAME);
    rstate st = E; uint32_t fl = g_cur.st.flags;
    st.x[0] = ret_gadget(); st.x[1] = p->T + PARK(d) + 0x400; st.x[2] = p->T + PARK(d); st.x[3] = RL_FRAME;
    st.pc = sg(pump_invoking(), fl, 0); st.lr = sg(E.lr & USTRIP, fl, 1); st.flags = inj_state_flags(fl);
    g_depth--; mkrep(&g_reply, KERN_SUCCESS, &st); g_reply_pending = 1;
}
// local ___invoking___: calls fn (signed function pointer) with the registers of `frame`, stores the result registers
void rl_local_invoke(void *fn, void *retbuf, void *frame, uint64_t size) {
    void (*inv)(void *, void *, void *, uint64_t) = ptrauth_sign_unauthenticated((void *)pump_invoking(), ptrauth_key_function_pointer, 0); inv(fn, retbuf, frame, size);
}

// A tweak expects its hooks on the main thread, in step with its timers and main-queue blocks. So the hook thread
// only receives the exception and hands the hook to this app's main thread: through the main queue, or - when the
// main thread is itself waiting for a call into SpringBoard that triggered the hook - through the pump's idle poll.
// If the main thread does not pick it up within 0.3 s (it may itself be waiting for SpringBoard) the hook runs here,
// so that SpringBoard is never left waiting.
static pthread_mutex_t g_joblock = PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t g_jobcond = PTHREAD_COND_INITIALIZER;
static volatile int g_job; static int g_job_idx;        // 0 none, 1 posted, 2 running
static uint64_t g_ent_ns[RL_MAXENT];       // time spent in each entry's local code, calls made from inside it included (outermost entries only)
int g_local_handoff;
static void job_take(void) {
    pthread_mutex_lock(&g_joblock); if (g_job != 1) { pthread_mutex_unlock(&g_joblock); return; } g_job = 2; pthread_mutex_unlock(&g_joblock);
    g_owner = pthread_self(); int idx = g_job_idx; uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); handle_hook(idx); g_ent_ns[idx] += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;
    pthread_mutex_lock(&g_joblock); g_job = 0; pthread_cond_broadcast(&g_jobcond); pthread_mutex_unlock(&g_joblock);
}
static void main_idle(void) { if (g_job == 1) job_take(); }
static void run_hook(int idx) {
    if (g_inj_local && !g_local_handoff) { g_owner = pthread_self(); handle_hook(idx); return; }       // loopback: on this thread (launch argument "handoff": through the tweak queue, as with SpringBoard)
    pthread_mutex_lock(&g_joblock); g_job_idx = idx; g_job = 1; pthread_mutex_unlock(&g_joblock);
    dispatch_async(rl_tweak_queue(), ^{ job_take(); });
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_nsec += 300000000; if (ts.tv_nsec >= 1000000000) { ts.tv_nsec -= 1000000000; ts.tv_sec++; } int late = 0;
    pthread_mutex_lock(&g_joblock);
    while (g_job == 1 && !late) late = pthread_cond_timedwait(&g_jobcond, &g_joblock, &ts) != 0;
    int mine = g_job == 1; pthread_mutex_unlock(&g_joblock);
    if (mine) { static int said; if (!said++) rl_log(@"[HOOK] the main thread of this app is busy - running a hook on the hook thread"); job_take(); }
    pthread_mutex_lock(&g_joblock); while (g_job) pthread_cond_wait(&g_jobcond, &g_joblock); pthread_mutex_unlock(&g_joblock);
}
NSString *rl_hook_stats(void) {       // "class selector=calls/milliseconds ..." for the entries that were called, busiest first
    NSMutableArray *rows = [NSMutableArray array]; int methods = 0, blocks = 0; uint64_t total = 0, calls = 0;
    for (int i = 0; i < g_nent; i++) { rl_ent *h = &g_ent[i]; total += g_ent_ns[i]; calls += h->hits; if (h->kind == E_METHOD) methods += h->hits; else if (h->kind != E_HOOK) blocks += h->hits;
        if (h->kind == E_HOOK && h->hits) [rows addObject:@[@(g_ent_ns[i]), [NSString stringWithFormat:@"%s %s=%d/%.0fms", h->cname, h->sel, h->hits, g_ent_ns[i] / 1e6]]]; }
    [rows sortUsingComparator:^(NSArray *a, NSArray *b) { return [b[0] compare:a[0]]; }]; NSMutableString *s = [NSMutableString string];
    for (NSArray *r in rows) [s appendFormat:@"%@  ", r[1]];
    [s appendFormat:@"| tweak-class methods %d, blocks %d | all entries: %llu calls, %.1f s", methods, blocks, calls, total / 1e9]; return s;
}

void *rl_hook_thread_main(void *unused) {
#ifdef RL_APP_ENGINE
    main_stack();
#endif
    pthread_setname_np("rl.hooks"); if (!g_inj_local || g_local_handoff) { g_pump_is_tweak_thread = rl_on_tweak_thread; g_pump_idle = main_idle; }
    for (int fails = 0;;) {
        if (g_frozen && !g_reply_pending) { usleep(20000); continue; }      // (self test: this app plays dead)
        int r = xchg(g_reply_pending ? &g_reply : NULL, 1000); g_reply_pending = 0;
        if (r == 1) { if (g_quiet_turns < 100) g_quiet_turns++; } else g_quiet_turns = 0;
#ifdef RL_APP_ENGINE
        if (!inj_target_alive()) { g_rl_ready = 0; rl_log(@"[HOOK] SpringBoard has ended: its tweaks are gone until the next injection"); return NULL; }
#endif
        if (r < 0) { if (++fails == 3) rl_log(@"[HOOK] the exception server in SpringBoard does not answer (SpringBoard restarted?)"); usleep(fails > 3 ? 2000000 : 200000); continue; }
        fails = 0; if (r) { if (g_pb_waiters) usleep(2000); continue; }
        if (g_frozen) continue;                 // (self test: the exception stays unanswered, as if this app had been killed right now)
        int i = hook_of(&g_cur);
        if (i >= 0) { run_hook(i); continue; }
        if (i == -1) { int d = 0; for (int k = 1; k <= MAXDEPTH; k++) if (g_retk[k] && g_st[g_retk[k] - 1].slot == (uint64_t)g_cur.code[1]) d = k;       // the late return of a call that was given up: on to the caller
            if (d) { rstate st = g_cur.st; uint32_t fl = st.flags; st.pc = sg(g_rettgt[d], fl, 0); st.lr = sg(st.lr & USTRIP, fl, 1); st.flags = inj_state_flags(fl); mkrep(&g_reply, KERN_SUCCESS, &st); g_reply_pending = 1; continue; } }
        rl_log(@"[HOOK] exception %d (codes 0x%llx 0x%llx) on SpringBoard's main thread is not a hook - passing it on", g_cur.exc, g_cur.code[0], g_cur.code[1]);
        mkrep(&g_reply, KERN_FAILURE, NULL); g_reply_pending = 1;           // a real crash: let the system's handler have it
    }
    return NULL;
}

// ---------------- trampolines: %orig, and blocks of SpringBoard called by local code ----------------
// Every %orig stub loads its number and jumps to the common part, which saves the argument registers in the frame
// layout and calls rl_orig_c(number, frame, return registers). Number 0xffff is the invoke function of every
// imported block.
static void rl_orig_dispatch(uint64_t stub, uint8_t *frame, uint8_t *ret) {
    rl_ent *h = stub < RL_MAXSTUB && g_stub_ent[stub] >= 0 ? &g_ent[g_stub_ent[stub]] : NULL; memset(ret, 0, RL_FRAME);
    if (!h || !h->installed || !h->lay) { rl_log(@"[HOOK] %%orig of %s before the hook is installed", h ? h->sel : "?"); return; }
    id selfobj = (__bridge id)(void *)RL_X(frame, 0); uint64_t r = h->meta ? rl_remote_class((Class)selfobj) : rl_export(selfobj, nil);
    rl_call_from_local(h->lay, 2, rl_fn("objc_msgSend"), r, h->alias, 0, frame, ret, h->fam, selfobj, h->sel);
}
static void rl_blk_dispatch(uint8_t *frame, uint8_t *ret) {       // x0 = the local block made by rl_block_import
    void **cap = (void **)((uint8_t *)RL_X(frame, 0) + sizeof(blk_hdr)); RLProxy *p = nil; NSString *sig = nil; NSNumber *fn = nil; memset(ret, 0, RL_FRAME);
    for (int i = 0; i < 3; i++) { id o = (__bridge id)cap[i]; if (rl_as_proxy(o)) p = (RLProxy *)o; else if ([o isKindOfClass:NSString.class]) sig = o; else if ([o isKindOfClass:NSNumber.class]) fn = o; }
    const rl_layout *L = sig ? rl_layout_for(sig.UTF8String) : NULL; if (!p || !fn || !L || !L->ok) { rl_log(@"[HOOK] a block of SpringBoard cannot be called (signature %@)", sig); return; }
    rl_call_from_local(L, 1, fn.unsignedLongLongValue, p.remote, 0, 0, frame, ret, 0, nil, "a block of SpringBoard");
}
__attribute__((used)) static void rl_orig_c(uint64_t idx, uint8_t *frame, uint8_t *ret) { if (idx == 0xffff) rl_blk_dispatch(frame, ret); else rl_orig_dispatch(idx, frame, ret); }
__asm__(".text\n.p2align 2\n_" RL_EP "rl_orig_common:\n"
        "pacibsp\n sub sp, sp, #0x1e0\n stp x29, x30, [sp, #0x1d0]\n add x29, sp, #0x1d0\n"
        "stp x0, x1, [sp]\n stp x2, x3, [sp, #0x10]\n stp x4, x5, [sp, #0x20]\n stp x6, x7, [sp, #0x30]\n str x8, [sp, #0x40]\n"
        "stp q0, q1, [sp, #0x50]\n stp q2, q3, [sp, #0x70]\n stp q4, q5, [sp, #0x90]\n stp q6, q7, [sp, #0xb0]\n"
        "mov x0, x16\n mov x1, sp\n add x2, sp, #0xe0\n bl _" RL_EP "rl_orig_c\n"
        "ldp x0, x1, [sp, #0xe0]\n ldp q0, q1, [sp, #0x130]\n ldp q2, q3, [sp, #0x150]\n"
        "ldp x29, x30, [sp, #0x1d0]\n add sp, sp, #0x1e0\n retab\n"
        ".globl _" RL_EP "rl_blk_stub\n.p2align 2\n_" RL_EP "rl_blk_stub:\n mov x16, #0xffff\n b _" RL_EP "rl_orig_common\n");
extern void rl_blk_stub(void);
#define STUB(n) __asm__(".globl _" RL_EP "rl_orig_stub_" #n "\n.p2align 2\n_" RL_EP "rl_orig_stub_" #n ":\n mov x16, #" #n "\n b _" RL_EP "rl_orig_common\n"); extern void rl_orig_stub_##n(void) __asm__("_" RL_EP "rl_orig_stub_" #n);
STUB(0) STUB(1) STUB(2) STUB(3) STUB(4) STUB(5) STUB(6) STUB(7) STUB(8) STUB(9) STUB(10) STUB(11) STUB(12) STUB(13) STUB(14) STUB(15)
STUB(16) STUB(17) STUB(18) STUB(19) STUB(20) STUB(21) STUB(22) STUB(23) STUB(24) STUB(25) STUB(26) STUB(27) STUB(28) STUB(29) STUB(30) STUB(31)
STUB(32) STUB(33) STUB(34) STUB(35) STUB(36) STUB(37) STUB(38) STUB(39) STUB(40) STUB(41) STUB(42) STUB(43) STUB(44) STUB(45) STUB(46) STUB(47)
STUB(48) STUB(49) STUB(50) STUB(51) STUB(52) STUB(53) STUB(54) STUB(55) STUB(56) STUB(57) STUB(58) STUB(59) STUB(60) STUB(61) STUB(62) STUB(63)
STUB(64) STUB(65) STUB(66) STUB(67) STUB(68) STUB(69) STUB(70) STUB(71) STUB(72) STUB(73) STUB(74) STUB(75) STUB(76) STUB(77) STUB(78) STUB(79)
STUB(80) STUB(81) STUB(82) STUB(83) STUB(84) STUB(85) STUB(86) STUB(87) STUB(88) STUB(89) STUB(90) STUB(91) STUB(92) STUB(93) STUB(94) STUB(95)
STUB(96) STUB(97) STUB(98) STUB(99) STUB(100) STUB(101) STUB(102) STUB(103) STUB(104) STUB(105) STUB(106) STUB(107) STUB(108) STUB(109) STUB(110) STUB(111)
STUB(112) STUB(113) STUB(114) STUB(115) STUB(116) STUB(117) STUB(118) STUB(119) STUB(120) STUB(121) STUB(122) STUB(123) STUB(124) STUB(125) STUB(126) STUB(127)
STUB(128) STUB(129) STUB(130) STUB(131) STUB(132) STUB(133) STUB(134) STUB(135) STUB(136) STUB(137) STUB(138) STUB(139) STUB(140) STUB(141) STUB(142) STUB(143)
STUB(144) STUB(145) STUB(146) STUB(147) STUB(148) STUB(149) STUB(150) STUB(151) STUB(152) STUB(153) STUB(154) STUB(155) STUB(156) STUB(157) STUB(158) STUB(159)
STUB(160) STUB(161) STUB(162) STUB(163) STUB(164) STUB(165) STUB(166) STUB(167) STUB(168) STUB(169) STUB(170) STUB(171) STUB(172) STUB(173) STUB(174) STUB(175)
STUB(176) STUB(177) STUB(178) STUB(179) STUB(180) STUB(181) STUB(182) STUB(183) STUB(184) STUB(185) STUB(186) STUB(187) STUB(188) STUB(189) STUB(190) STUB(191)
STUB(192) STUB(193) STUB(194) STUB(195) STUB(196) STUB(197) STUB(198) STUB(199) STUB(200) STUB(201) STUB(202) STUB(203) STUB(204) STUB(205) STUB(206) STUB(207)
STUB(208) STUB(209) STUB(210) STUB(211) STUB(212) STUB(213) STUB(214) STUB(215) STUB(216) STUB(217) STUB(218) STUB(219) STUB(220) STUB(221) STUB(222) STUB(223)
STUB(224) STUB(225) STUB(226) STUB(227) STUB(228) STUB(229) STUB(230) STUB(231) STUB(232) STUB(233) STUB(234) STUB(235) STUB(236) STUB(237) STUB(238) STUB(239)
STUB(240) STUB(241) STUB(242) STUB(243) STUB(244) STUB(245) STUB(246) STUB(247) STUB(248) STUB(249) STUB(250) STUB(251) STUB(252) STUB(253) STUB(254) STUB(255)
#define S(n) rl_orig_stub_##n
static void (*const g_stubs[RL_MAXSTUB])(void) = { S(0), S(1), S(2), S(3), S(4), S(5), S(6), S(7), S(8), S(9), S(10), S(11), S(12), S(13), S(14), S(15), S(16), S(17), S(18), S(19), S(20), S(21), S(22), S(23),
    S(24), S(25), S(26), S(27), S(28), S(29), S(30), S(31), S(32), S(33), S(34), S(35), S(36), S(37), S(38), S(39), S(40), S(41), S(42), S(43), S(44), S(45), S(46), S(47),
    S(48), S(49), S(50), S(51), S(52), S(53), S(54), S(55), S(56), S(57), S(58), S(59), S(60), S(61), S(62), S(63), S(64), S(65), S(66), S(67), S(68), S(69), S(70), S(71),
    S(72), S(73), S(74), S(75), S(76), S(77), S(78), S(79), S(80), S(81), S(82), S(83), S(84), S(85), S(86), S(87), S(88), S(89), S(90), S(91), S(92), S(93), S(94), S(95),
    S(96), S(97), S(98), S(99), S(100), S(101), S(102), S(103), S(104), S(105), S(106), S(107), S(108), S(109), S(110), S(111), S(112), S(113), S(114), S(115), S(116), S(117), S(118), S(119),
    S(120), S(121), S(122), S(123), S(124), S(125), S(126), S(127), S(128), S(129), S(130), S(131), S(132), S(133), S(134), S(135), S(136), S(137), S(138), S(139), S(140), S(141), S(142), S(143),
    S(144), S(145), S(146), S(147), S(148), S(149), S(150), S(151), S(152), S(153), S(154), S(155), S(156), S(157), S(158), S(159), S(160), S(161), S(162), S(163), S(164), S(165), S(166), S(167),
    S(168), S(169), S(170), S(171), S(172), S(173), S(174), S(175), S(176), S(177), S(178), S(179), S(180), S(181), S(182), S(183), S(184), S(185), S(186), S(187), S(188), S(189), S(190), S(191),
    S(192), S(193), S(194), S(195), S(196), S(197), S(198), S(199), S(200), S(201), S(202), S(203), S(204), S(205), S(206), S(207), S(208), S(209), S(210), S(211), S(212), S(213), S(214), S(215),
    S(216), S(217), S(218), S(219), S(220), S(221), S(222), S(223), S(224), S(225), S(226), S(227), S(228), S(229), S(230), S(231), S(232), S(233), S(234), S(235), S(236), S(237), S(238), S(239),
    S(240), S(241), S(242), S(243), S(244), S(245), S(246), S(247), S(248), S(249), S(250), S(251), S(252), S(253), S(254), S(255) };

// ---------------- the gate ----------------
// The IMP of a hooked method (and the invoke pointer of an exported block) is real code: an import stub
//     adrp x17, slot@page ; add x17, x17, slot@pageoff ; ldr x16, [x17] ; braa x16, x17
// - a jump through a pointer slot at a fixed distance from the code. SpringBoard maps a page of such stubs from a
// system binary on disk (any large Apple daemon: its file is in the trust cache, so its pages may be mapped
// executable; shared-cache pages cannot be mapped a second time), and pages of our shared file where that copy's
// slots lie. So every stub of the page jumps where this app says, with all argument registers intact. A slot
// holds the implementation that takes over when this app is gone (the original method, the superclass's, a
// function returning 0), signed for the slot. While the app is there the slot pages have no access rights: the
// stub's load faults and the exception reaches the hook thread. Opening the gate is mprotect(): from then on every
// stub is a plain jump, and a thread that was waiting in the fault runs on when it is resumed with its state
// unchanged. That is what the dead-man switch does.
#define GOT_PAGES 16
typedef struct { uint64_t page, gp[2]; int n, ngp; uint16_t off[1024]; uint64_t slot[1024]; } stubpage;
static uint64_t g_gotpage[GOT_PAGES]; static int g_ngot, g_gate_ok, g_gate_failed; static uint8_t *g_gotL; static pthread_mutex_t g_gatelock = PTHREAD_MUTEX_INITIALIZER;
static const char *const g_stubfiles[] = {      // tried in this order; the first one whose stub page may be mapped executable is used. Loadable bundles first, then daemons.
    "/System/Library/PreferenceBundles/AccessibilitySettings.bundle/AccessibilitySettings", "/System/Library/Messages/iMessageBalloons/ASMessagesProvider.bundle/ASMessagesProvider",
    "/System/Library/Assistant/FlowDelegatePlugins/PhoneCallFlowDelegatePlugin.bundle/PhoneCallFlowDelegatePlugin", "/System/Library/Assistant/FlowDelegatePlugins/AudioFlowDelegatePlugin.bundle/AudioFlowDelegatePlugin",
    "/System/Library/Assistant/FlowDelegatePlugins/InformationFlowPlugin.bundle/InformationFlowPlugin",
    "/System/Library/PrivateFrameworks/MediaRemote.framework/Support/mediaremoted", "/System/Library/PrivateFrameworks/PassKitCore.framework/passd", "/usr/libexec/sharingd", "/usr/libexec/locationd", NULL };
// the usable stubs of one page of code whose address (as linked) is pv: at most two slot pages, no slot twice
static void decode_page(const uint32_t *w, uint64_t pv, stubpage *cur) {
    cur->page = pv; cur->n = cur->ngp = 0;
    for (int o = 0; o + 16 <= 0x4000 && cur->n < 1024; o += 4) { const uint32_t *q = w + o / 4;
        if ((q[0] & 0x9f00001f) != 0x90000011 || (q[1] & 0xffc003ff) != 0x91000231 || q[2] != 0xf9400230 || q[3] != 0xd71f0a11) continue;
        int64_t imm = (int64_t)((uint64_t)((((q[0] >> 5) & 0x7ffff) << 2) | ((q[0] >> 29) & 3)) << 43) >> 43;
        uint64_t slot = ((pv + o) & ~0xfffull) + (uint64_t)(imm << 12) + ((q[1] >> 10) & 0xfff), gp = slot & ~0x3fffull; int j = 0, dup = 0;
        for (j = 0; j < cur->ngp && cur->gp[j] != gp; j++) { } if (j == cur->ngp) { if (j == 2) continue; cur->gp[cur->ngp++] = gp; }
        for (int k = 0; k < cur->n; k++) if (cur->slot[k] == slot) dup = 1; if (dup) continue;
        cur->off[cur->n] = (uint16_t)o; cur->slot[cur->n++] = slot; o += 12; }
}
static int rpread(uint64_t fd, uint64_t off, void *out, uint32_t n) {         // pread in the target
    while (n) { uint32_t c = n > 0x4000 ? 0x4000 : n; uint64_t t; void *l = rl_scratch(c, &t); if ((int64_t)(int32_t)rl_c("pread", 4, fd, t, (uint64_t)c, off) != (int64_t)c) return -1; memcpy(out, l, c); out = (uint8_t *)out + c; off += c; n -= c; }
    return 0;
}
// Maps the text segment of that file executable - from the start of the file, the way dyld maps an image: the code
// signing monitor only accepts a region that begins with the Mach-O header - and our slot pages at the distance
// the stubs expect; registers the entries of up to two stub pages. Returns the number of stub pages used.
static int gate_from_file(const char *path, int *why) {
    const char *nm = strrchr(path, '/') ? strrchr(path, '/') + 1 : path;
    uint64_t fd = rl_c("open", 3, rl_cstr(path), 0ull /* O_RDONLY */, 0ull); if ((uint32_t)fd > 100000) { *why = -10; return 0; }
    int pages = 0; uint8_t *hdr = malloc(0x10000), *pg = malloc(0x4000); stubpage *P = calloc(2, sizeof *P), *cur = malloc(sizeof *cur); *why = -11;
    do {
        if (rpread(fd, 0, hdr, 0x4000)) break; const struct mach_header_64 *mh = (const void *)hdr; if (mh->magic != MH_MAGIC_64 || mh->sizeofcmds > 0xff00) { *why = -12; break; }
        if (mh->sizeofcmds + sizeof *mh > 0x4000 && rpread(fd, 0x4000, hdr + 0x4000, 0xc000)) break;
        uint64_t tvm = 0, tsize = 0, saddr = 0, ssize = 0, soff = 0, sigoff = 0, sigsize = 0; int thave = 0; const struct load_command *lc = (const void *)(mh + 1);
        for (uint32_t i = 0; i < mh->ncmds && (const uint8_t *)lc + sizeof *lc <= hdr + sizeof *mh + mh->sizeofcmds; i++, lc = (const void *)((const uint8_t *)lc + lc->cmdsize)) {
            if (lc->cmd == LC_CODE_SIGNATURE) { const struct linkedit_data_command *c = (const void *)lc; sigoff = c->dataoff; sigsize = c->datasize; }
            if (lc->cmd != LC_SEGMENT_64) continue; const struct segment_command_64 *sg = (const void *)lc; const struct section_64 *sec = (const void *)(sg + 1);
            if (!strcmp(sg->segname, "__TEXT")) { tvm = sg->vmaddr; tsize = (sg->filesize + 0x3fff) & ~0x3fffull; thave = sg->fileoff == 0; }
            for (uint32_t j = 0; j < sg->nsects; j++) if (!strncmp(sec[j].sectname, "__auth_stubs", 16) && sec[j].reserved2 == 16) { saddr = sec[j].addr; ssize = sec[j].size; soff = sec[j].offset; } }
        if (!thave || !tsize || !ssize || !sigsize || saddr - tvm != soff || (tvm & 0x3fff)) { *why = -13; break; }
        // the two pages with the most usable stubs
        for (uint64_t fo = soff & ~0x3fffull; fo < soff + ssize; fo += 0x4000) { if (rpread(fd, fo, pg, 0x4000)) break; decode_page((const uint32_t *)pg, tvm + fo, cur);
            int at = P[0].n <= P[1].n ? 0 : 1; if (cur->n > P[at].n) P[at] = *cur; }
        if (P[0].n < P[1].n) { *cur = P[0]; P[0] = P[1]; P[1] = *cur; } if (P[0].n < 64) { *why = -14; break; } int np = P[1].n >= 64 ? 2 : 1;
        uint64_t gpv[4]; int ngp = 0; for (int k = 0; k < np; k++) for (int j = 0; j < P[k].ngp; j++) { int have = 0; for (int q = 0; q < ngp; q++) if (gpv[q] == P[k].gp[j]) have = 1; if (!have) gpv[ngp++] = P[k].gp[j]; }
        uint64_t hi = tvm + tsize; for (int j = 0; j < ngp; j++) { if (gpv[j] < tvm + tsize) ngp = -1; else if (gpv[j] + 0x4000 > hi) hi = gpv[j] + 0x4000; }
        uint64_t span = hi - tvm; if (ngp < 1 || g_ngot + ngp > GOT_PAGES || span > 0x40000000) { *why = -15; break; }
        // the kernel knows the file's code signature only if it is loaded somewhere right now: hand it over like dyld does (fcntl takes its argument on the stack)
        uint8_t f[RL_FRAME + 0x10] = {0}, r[RL_FRAME] = {0}; uint64_t t; uint64_t *fs = rl_scratch(64, &t); fs[0] = 0; fs[1] = sigoff; fs[2] = sigsize;
        RL_X(f, 0) = fd; RL_X(f, 1) = 97 /* F_ADDFILESIGS_RETURN */; *(uint64_t *)(f + RL_FRAME) = t; rl_raw(rl_fn("fcntl"), f, RL_FRAME + 0x10, r, 0); int fc = (int)RL_X(r, 0);
        // one reservation for the text and the slot pages at their linked distances; what is not used is given back
        uint64_t B = rl_c("mmap", 6, 0ull, span, 0ull /* PROT_NONE */, 0x1002ull /* MAP_ANON | MAP_PRIVATE */, ~0ull, 0ull); if (!B || B == ~0ull || (B & 0x3fff)) { *why = -16; break; }
        uint64_t m = rl_c("mmap", 6, B, tsize, 5ull /* PROT_READ | PROT_EXEC */, 0x12ull /* MAP_PRIVATE | MAP_FIXED */, fd, 0ull); int bad = m != B ? -2 : 0;
        if (!bad && (uint32_t)rl_c("mprotect", 3, B, tsize, 5ull)) bad = -5;        // the kernel drops the execute right of a mapping whose code signature it does not accept: such a page must never be run
        for (int j = 0; j < ngp && !bad; j++) { uint64_t want = B + (gpv[j] - tvm); m = rl_c("mmap", 6, want, 0x4000ull, 0ull /* PROT_NONE */, 0x11ull /* MAP_SHARED | MAP_FIXED */, g_pumpB.rfd, (uint64_t)PUMP_SIZE + 0x4000ull * (g_ngot + j)); if (m != want) bad = -3; }
        if (bad) { rl_c("munmap", 2, B, span); *why = bad - 20; rl_log(@"[HOOK] gate: %s cannot be used (code signature call %d, mapping %d)", nm, fc, bad); break; }
        uint64_t srt[4]; memcpy(srt, gpv, sizeof srt);          // (a sorted copy: gpv[j] stays the page that file page g_ngot + j is mapped at)
        for (int a = 0; a < ngp; a++) for (int c = a + 1; c < ngp; c++) if (srt[c] < srt[a]) { uint64_t tmp = srt[a]; srt[a] = srt[c]; srt[c] = tmp; }
        uint64_t end = tvm + tsize; for (int j = 0; j < ngp; j++) { if (srt[j] > end) rl_c("munmap", 2, B + (end - tvm), srt[j] - end); end = srt[j] + 0x4000; }
        for (int k = 0; k < np; k++) for (int i = 0; i < P[k].n && g_nst < NST; i++) { int j = 0; while (gpv[j] != (P[k].slot[i] & ~0x3fffull)) j++; stub_t *st = &g_st[g_nst++];
            st->x = B + (P[k].page - tvm) + P[k].off[i]; st->slot = B + (P[k].slot[i] - tvm); st->lslot = (uint64_t *)(g_gotL + 0x4000 * (g_ngot + j) + (P[k].slot[i] & 0x3fff)); st->ent = -1; }
        for (int j = 0; j < ngp; j++) g_gotpage[g_ngot++] = B + (gpv[j] - tvm);
        pages = np;
    } while (0);
    rl_c("close", 1, fd); free(hdr); free(pg); free(P); free(cur); return pages;
}
static int gate_setup(void) {
    pthread_mutex_lock(&g_gatelock); if (g_gate_ok || g_gate_failed) { int e = g_gate_ok ? 0 : -1; pthread_mutex_unlock(&g_gatelock); return e; } g_gate_failed = 1;
    int pages = 0, why = 0; const char *used = NULL;
    g_gotL = mmap(NULL, 0x4000 * GOT_PAGES, PROT_READ | PROT_WRITE, MAP_SHARED, g_pumpB.fd, PUMP_SIZE); if (g_gotL == MAP_FAILED) g_gotL = NULL;
    for (int i = 0; g_gotL && g_stubfiles[i] && !pages; i++) { why = 0; pages = gate_from_file(g_stubfiles[i], &why); used = g_stubfiles[i]; if (!pages && why > -20) rl_log(@"[HOOK] gate: %s is not usable (%d)", strrchr(used, '/') + 1, why); }
#ifndef RL_APP_ENGINE            // (an app from the App Store: its pages are encrypted on disk)
    if (!pages && g_gotL) { NSString *own = rl_string(rl_c("_dyld_get_image_name", 1, 0ull)); if (own) { pages = gate_from_file(own.UTF8String, &why); used = sel_getName(sel_registerName(own.UTF8String)); } }      // the target's own executable
#endif
    g_gate_ok = g_nst >= 64; g_gate_failed = !g_gate_ok;
    if (g_gate_ok) rl_log(@"[HOOK] gate: %d entries (%d page(s) of import stubs of %s mapped in SpringBoard, %d slot pages)", g_nst, pages, strrchr(used, '/') + 1, g_ngot);
    else rl_log(@"[HOOK] gate: not available (last result %d) - nothing can be hooked", why);
    int e = g_gate_ok ? 0 : -1; pthread_mutex_unlock(&g_gatelock); return e;
}
static int gate_alloc(int ent) { pthread_mutex_lock(&g_gatelock); int k = g_stused < g_nst ? g_stused : -1; if (k >= 0) { g_st[k].ent = ent; g_stused++; } pthread_mutex_unlock(&g_gatelock); if (k < 0) rl_log(@"[HOOK] out of gate entries"); return k; }
static void gate_returns(void) { for (int d = 1; d <= MAXDEPTH; d++) if (!g_retk[d]) g_retk[d] = gate_alloc(-1) + 1; }
static int gate_set(int k, uint64_t target) { uint64_t v = inj_sign(1, target & USTRIP, g_st[k].slot); if (!v) return -1; *g_st[k].lslot = v; return 0; }       // where the stub jumps once the gate is open

// ---------------- dead-man switch ----------------
// Hooks, tweak-class methods and exported blocks only work while this app answers. If it is killed or suspended,
// SpringBoard opens the gate by itself: a one-shot dispatch timer there (background queue) whose handler is
// -[NSInvocation invoke] on  [list makeObjectsPerformSelector:@selector(invoke)],  where `list` holds NSInvocations
// [inner invokeUsingIMP:function] with constant arguments:
//   * mprotect(slot page, readable) for every slot page - all entries are plain jumps to the originals now,
//   * a mark in shared memory (this app sees that the switch has fired),
//   * mach_msg(receive, no wait) on the exception port, then a reply with the received thread state unchanged: a
//     call that was already waiting in the gate runs on, into the original. The same for an exception that the
//     background pump had received but this app never read (xchg takes the reply port out of the buffer when it
//     reads one: an exchange this app has started is never answered by the switch - a lesson from a SpringBoard
//     crash when the switch fired while the app was only stalled for a few seconds).
//   * [window setHidden:YES] for the tweak's windows, handed to the main queue (UIKit aborts on any other thread).
// This app pushes the timer's deadline 4 s ahead every second; back after a pause it closes the gate again.
// rl_hooks_remove_all() runs the same list on purpose.
static uint64_t g_dm_sig, g_dm_list, g_dm_master, g_dm_timer; static pthread_t g_dm_thread; static pthread_mutex_t g_dmlock = PTHREAD_MUTEX_INITIALIZER;
typedef struct { uint64_t target, arg; char sel[40]; } dm_msg; static dm_msg g_dm_msgs[512]; static int g_dm_nmsgs;
typedef struct { int ent, busy; void *local; double last; uint64_t live; } blk_slot;
static blk_slot g_bs[BLK_MAX]; static pthread_mutex_t g_blklock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t mkinv(const uint64_t a[8]) {
    uint64_t iv = rl_m_retained(rl_class("NSInvocation"), "invocationWithMethodSignature:", 1, g_dm_sig); if (!iv) return 0;
    for (uint64_t k = 0; k < 8; k++) { if (!a[k] && k > 1) continue; uint64_t t; uint64_t *l = rl_scratch(8, &t); *l = a[k]; rl_m(iv, "setArgument:atIndex:", 2, t, k); }
    return iv;
}
static uint64_t pb(const char *fn, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3) {
    uint64_t a[8] = { a0, a1, a2, a3 }; __atomic_add_fetch(&g_pb_waiters, 1, __ATOMIC_SEQ_CST); uint64_t r = pump_callv(&g_pumpB, pump_fn(fn), a, 0); __atomic_sub_fetch(&g_pb_waiters, 1, __ATOMIC_SEQ_CST); return r;
}
static void rearm_all(void) {       // the gate is closed again, the tweak's windows come back
    for (int i = 0; i < g_ngot; i++) pb("mprotect", g_gotpage[i], 0x4000, 0, 0);
    g_dm_gen++; *(volatile uint8_t *)(g_pumpB.L + DM_MARK) = 0;
    for (int i = 0; i < g_dm_nmsgs; i++) if (!strcmp(g_dm_msgs[i].sel, "setHidden:")) rl_m(g_dm_msgs[i].target, "setHidden:", 1, (uint64_t)!g_dm_msgs[i].arg);
    g_armed = 1;
}
// The heartbeat goes through the background pump: it must not depend on SpringBoard's main thread, which may be
// waiting in a hook at that moment.
static void *deadman_main(void *unused) {
    pthread_setname_np("rl.deadman");
    // up: time this device was awake, all: the same plus the time it slept. They say why a beat came late: this thread
    // was not running (the app was held back, or the device slept), or it had to wait for the background pump.
    double up_prev = 0, all_prev = 0;
    for (;;) {
        if (g_frozen) { usleep(100000); up_prev = 0; continue; }
        double up0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
        pb("dispatch_source_set_timer", g_dm_timer, (uint64_t)dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), ~0ull, 0);
        double up1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9, all1 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9;
        if (g_armed && *(volatile uint8_t *)(g_pumpB.L + DM_MARK)) {
            if (up_prev) rl_log(@"[HOOK] SpringBoard had opened the gate while this app was not answering - closing it again (this beat %.1f s after the last one, %.1f s of them waiting for the pump; the device slept %.1f s in between)", up1 - up_prev, up1 - up0, (all1 - all_prev) - (up1 - up_prev));
            else rl_log(@"[HOOK] SpringBoard had opened the gate while this app was not answering - closing it again");
            rearm_all(); }
        up_prev = up1; all_prev = all1;
        sleep(1);
    }
    return NULL;
}
static int dm_call(const char *fn, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5, uint64_t a6) {        // the list runs fn(a0, ...)
    uint64_t a[8] = { a0, a1, a2, a3, a4, a5, a6, 0 }, inner = mkinv(a), b[8] = { inner, rl_sel("invokeUsingIMP:"), rl_fn(fn) }, w = inner ? mkinv(b) : 0; if (!w) return -1;      // `inner` stays retained: an invocation does not keep its arguments
    rl_m(g_dm_list, "addObject:", 1, w); rl_release_later(w); return 0;
}
static int deadman_setup(void) {
    if (gate_setup()) return -1;
    pthread_mutex_lock(&g_dmlock); if (g_dm_timer) { pthread_mutex_unlock(&g_dmlock); return 0; } int e = -1; Pump *p = &g_pumpB; uint64_t T = p->T;
    do {
        g_dm_sig = rl_m_retained(rl_class("NSMethodSignature"), "signatureWithObjCTypes:", 1, rl_sel("QQQQQQQQQ"));      // a selector name: a C string that stays
        g_dm_list = rl_m_retained(rl_class("NSMutableArray"), "array", 0); if (!g_dm_sig || !g_dm_list) break;
        uint64_t ma[8] = { g_dm_list, rl_sel("makeObjectsPerformSelector:"), rl_sel("invoke") }, master = mkinv(ma); if (!master) break;
        for (int k = 0; k < 2; k++) { xrep *r = (xrep *)(p->L + (k ? DM_REP2 : DM_REP)); memset(r, 0, sizeof *r); r->h.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0); r->h.msgh_size = sizeof *r; r->h.msgh_id = 2506; r->ndr = NDR_record; r->flavor = 6; r->cnt = 68; }
        int bad = 0; for (int i = 0; i < g_ngot; i++) bad |= dm_call("mprotect", g_gotpage[i], 0x4000, 1 /* PROT_READ */, 0, 0, 0, 0);
        bad |= dm_call("memset", T + DM_MARK, 1, 1, 0, 0, 0, 0) | dm_call("memset", T + DM_BUF, 0, 0x300, 0, 0, 0, 0);
#ifdef RL_APP_ENGINE        // several threads can be waiting there: each of them is let go
        for (int k = 0; k < 8; k++) { bad |= dm_call("memset", T + DM_BUF, 0, 0x300, 0, 0, 0, 0) | dm_call("mach_msg", T + DM_BUF, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, 0x300, g_inj_excname, 0, 0);
            bad |= dm_call("memcpy", T + DM_REP + offsetof(mach_msg_header_t, msgh_remote_port), T + DM_BUF + offsetof(mach_msg_header_t, msgh_remote_port), 4, 0, 0, 0, 0);
            bad |= dm_call("memcpy", T + DM_REP + offsetof(xrep, st), T + DM_BUF + offsetof(xmsg, st), sizeof(rstate), 0, 0, 0, 0) | dm_call("mach_msg", T + DM_REP, MACH_SEND_MSG, sizeof(xrep), 0, 0, 0, 0); }
        bad |= dm_call("memset", T + DM_BUF, 0, 0x300, 0, 0, 0, 0);
#endif
        bad |= dm_call("mach_msg", T + DM_BUF, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, 0x300, g_inj_excname, 0, 0);
        for (int k = 0; k < 2; k++) { uint64_t src = T + (k ? XBUF : DM_BUF), dst = T + (k ? DM_REP2 : DM_REP);         // first the one just received, then the one the pump had taken
            bad |= dm_call("memcpy", dst + offsetof(mach_msg_header_t, msgh_remote_port), src + offsetof(mach_msg_header_t, msgh_remote_port), 4, 0, 0, 0, 0);
            bad |= dm_call("memcpy", dst + offsetof(xrep, st), src + offsetof(xmsg, st), sizeof(rstate), 0, 0, 0, 0) | dm_call("mach_msg", dst, MACH_SEND_MSG, sizeof(xrep), 0, 0, 0, 0); }
        if (bad) break;
        uint64_t q = rl_c("dispatch_queue_create", 2, rl_cstr("rl.deadman"), 0ull), src = rl_c("dispatch_source_create", 4, pump_sym("_dispatch_source_type_timer"), 0ull, 0ull, q); if (!q || !src) break;
        rl_c("dispatch_set_context", 2, src, master);
        rl_c("dispatch_source_set_event_handler_f", 2, src, g_pump_sign(inj_there((uint64_t)class_getMethodImplementation(NSInvocation.class, @selector(invoke)) & USTRIP)));
        rl_c("dispatch_source_set_timer", 4, src, (uint64_t)dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), ~0ull, 0ull); rl_c("dispatch_resume", 1, src);
        // The end of this app is noticed at once: a process source runs the same list, then answers the exception this app
        // was working on (which the timer must not do: this app may only be slow, and its own answer still come).
        uint64_t gone = rl_m_retained(rl_class("NSMutableArray"), "array", 0), ps = gone ? rl_c("dispatch_source_create", 4, pump_sym("_dispatch_source_type_proc"), (uint64_t)getpid(), 0x80000000ull /* DISPATCH_PROC_EXIT */, q) : 0;
        if (ps) { uint64_t list = g_dm_list; g_dm_list = gone; rl_m(gone, "addObject:", 1, master); int no = dm_call("mach_msg", T + DM_HELD, MACH_SEND_MSG, sizeof(xrep), 0, 0, 0, 0); g_dm_list = list;
            uint64_t ga[8] = { gone, rl_sel("makeObjectsPerformSelector:"), rl_sel("invoke") }, gm = no ? 0 : mkinv(ga);
            if (gm) { rl_c("dispatch_set_context", 2, ps, gm); rl_c("dispatch_source_set_event_handler_f", 2, ps, g_pump_sign(inj_there((uint64_t)class_getMethodImplementation(NSInvocation.class, @selector(invoke)) & USTRIP))); rl_c("dispatch_resume", 1, ps); } }
        if (!ps) rl_log(@"[HOOK] SpringBoard cannot watch this app: if it ends inside a hook, SpringBoard stops");
        gate_returns();
        g_dm_master = master; g_dm_timer = src; pthread_create(&g_dm_thread, NULL, deadman_main, NULL); e = 0;
        rl_log(@"[HOOK] dead-man switch armed: SpringBoard opens the gate by itself 4 s after this app stops answering");
    } while (0);
    pthread_mutex_unlock(&g_dmlock); return e;
}
void rl_deadman_message(uint64_t target, const char *sel, uint64_t arg) {
    if (!target || deadman_setup()) return;
    pthread_mutex_lock(&g_dmlock); if (g_dm_nmsgs < 512) { dm_msg *m = &g_dm_msgs[g_dm_nmsgs++]; m->target = target; m->arg = arg; strlcpy(m->sel, sel, sizeof m->sel); } pthread_mutex_unlock(&g_dmlock);
    // the list runs on a background queue, the message (UIKit) belongs on the main thread: dispatch_async_f(main queue, invocation, -[NSInvocation invoke])
    uint64_t a[8] = { target, rl_sel(sel), arg }, inv = mkinv(a); if (!inv) return;
    dm_call("dispatch_async_f", pump_sym("_dispatch_main_q"), inv, g_pump_sign(inj_there((uint64_t)class_getMethodImplementation(NSInvocation.class, @selector(invoke)) & USTRIP)), 0, 0, 0, 0);
}
int rl_hooks_available(void) { return deadman_setup() == 0; }     // gate and dead-man switch are in place
void rl_test_freeze(int on) { g_frozen = on; }
void rl_test_dump(void) {       // self test: what the dead-man switch left behind
    Pump *p = &g_pumpB; xmsg *a = (xmsg *)(p->L + DM_BUF), *b = (xmsg *)(p->L + XBUF); xrep *r1 = (xrep *)(p->L + DM_REP), *r2 = (xrep *)(p->L + DM_REP2);
    rl_log(@"[TEST] dead-man state: fired mark %d; received by the switch: id %d port 0x%x code 0x%llx 0x%llx pc 0x%llx flags 0x%x; in the pump's buffer: id %d port 0x%x code 0x%llx 0x%llx pc 0x%llx flags 0x%x; reply ports 0x%x 0x%x",
           *(uint8_t *)(p->L + DM_MARK), a->h.msgh_id, a->h.msgh_remote_port, a->code[0], a->code[1], a->st.pc & USTRIP, a->st.flags, b->h.msgh_id, b->h.msgh_remote_port, b->code[0], b->code[1], b->st.pc & USTRIP, b->st.flags, r1->h.msgh_remote_port, r2->h.msgh_remote_port);
    { int r = xchg(NULL, 300); if (!r) rl_log(@"[TEST]   an exception is waiting on the port: type %d code 0x%llx 0x%llx pc 0x%llx lr 0x%llx x16 0x%llx x17 0x%llx flags 0x%x", g_cur.exc, g_cur.code[0], g_cur.code[1], g_cur.st.pc & USTRIP, g_cur.st.lr & USTRIP, g_cur.st.x[16], g_cur.st.x[17], g_cur.st.flags);
      else rl_log(@"[TEST]   no exception is waiting on the port (%d)", r);
      for (int k = 0; k < g_stused; k++) if (g_st[k].slot == (uint64_t)((xmsg *)(p->L + XBUF))->code[1] || g_st[k].slot == (uint64_t)g_cur.st.x[17]) rl_log(@"[TEST]   entry %d: stub 0x%llx slot 0x%llx holds 0x%llx", k, g_st[k].x, g_st[k].slot, *g_st[k].lslot); }
    for (int i = 0; i < g_ngot; i++) { vm_address_t addr = (vm_address_t)g_gotpage[i]; vm_size_t sz = 0; vm_region_basic_info_data_64_t info; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t obj = 0;
        kern_return_t kr = vm_region_64(mach_task_self(), &addr, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj); rl_log(@"[TEST]   slot page 0x%llx: region 0x%lx protection %d/%d (kr %d)", g_gotpage[i], (unsigned long)addr, info.protection, info.max_protection, kr); }
}      // self test: this app stops answering / comes back
static uint64_t retzero(void) {     // address of a function that takes anything and returns 0: -[NSObject isProxy]
    static uint64_t a; if (a) return a; const uint32_t *p = (const uint32_t *)((uint64_t)class_getMethodImplementation(NSObject.class, @selector(isProxy)) & USTRIP);
    a = p && p[0] == 0x52800000 && p[1] == 0xd65f03c0 ? inj_there((uint64_t)p) : pump_sym("sched_yield"); return a;
}

// ---------------- blocks ----------------
// A local block passed to SpringBoard becomes a block object there: a heap-style block (reference counted; one
// reference is ours and never given up, so it is never freed) that lies in the shared file. Its invoke pointer is
// a gate entry - calling it runs the local block like a hook. A slot is used again once SpringBoard holds no
// reference to its block any more. The other way round, a block of SpringBoard that reaches local code becomes a
// local block whose invoke function calls the remote one (rl_blk_stub).
extern const char *_Block_signature(void *block); extern void *_NSConcreteMallocBlock[];
static NSString *clean_sig(const char *s) {     // without the class names and nested signatures of an extended encoding
    NSMutableString *o = [NSMutableString string]; int depth = 0, quote = 0;
    for (; s && *s; s++) { if (*s == '"') { quote = !quote; continue; } if (quote) continue; if (*s == '<') { depth++; continue; } if (*s == '>') { if (depth) depth--; continue; } if (!depth) [o appendFormat:@"%c", *s]; }
    return o.length ? o : @"v8@?0";
}
static int blk_index(uint64_t r) { uint64_t lo = g_pumpB.T + BLK_OFF; return g_pumpB.T && r >= lo && r < lo + BLK_MAX * BLK_SIZE && !((r - lo) % BLK_SIZE) ? (int)((r - lo) / BLK_SIZE) : -1; }
id rl_block_local(uint64_t r) { int k = blk_index(r); return k >= 0 && g_bs[k].local ? (__bridge id)g_bs[k].local : nil; }
int rl_block_unuse(uint64_t r) { int k = blk_index(r); if (k < 0) return 0; pthread_mutex_lock(&g_blklock); if (g_bs[k].busy > 0) g_bs[k].busy--; g_bs[k].last = CFAbsoluteTimeGetCurrent(); pthread_mutex_unlock(&g_blklock); return 1; }
uint64_t rl_block_export(id blk) {
    if (!g_rl_ready || !blk) return 0; ents(); blk_hdr *lb = (__bridge void *)blk;
    if (ptrauth_strip(lb->invoke, ptrauth_key_asia) == ptrauth_strip((void *)rl_blk_stub, ptrauth_key_asia)) {         // a block of SpringBoard goes back as itself
        void **cap = (void **)((uint8_t *)lb + sizeof(blk_hdr)); for (int i = 0; i < 3; i++) { RLProxy *p = rl_as_proxy((__bridge id)cap[i]); if (p) return p.remote; } return 0; }
    NSString *sig = clean_sig(_Block_signature((__bridge void *)blk)); const rl_layout *L = rl_layout_for(sig.UTF8String);
    if (!L->ok || sig.length >= 0xb0) { rl_log(@"[HOOK] a block with the signature %@ cannot be passed to SpringBoard", sig); return 0; }
    if (deadman_setup()) return 0;
    pthread_mutex_lock(&g_blklock); int k = -1; double now = CFAbsoluteTimeGetCurrent();
    for (int i = 0; i < BLK_MAX; i++) { blk_slot *b = &g_bs[i]; blk_hdr *rb = (blk_hdr *)(g_pumpB.L + BLK_OFF + i * BLK_SIZE);
        if (b->local && !b->busy && now - b->last > 2 && (rb->flags & 0xfffe) == 2) { CFRelease(b->local); b->local = NULL; g_ent[b->ent].blk = NULL; g_ent[b->ent].installed = 0; }     // SpringBoard has let go of it
        if (!b->local && k < 0) k = i; }
    if (k < 0) { pthread_mutex_unlock(&g_blklock); rl_log(@"[HOOK] all %d block slots are held by SpringBoard", BLK_MAX); return 0; }
    blk_slot *b = &g_bs[k]; uint64_t T = g_pumpB.T + BLK_OFF + k * BLK_SIZE; uint8_t *l = g_pumpB.L + BLK_OFF + k * BLK_SIZE; blk_hdr *rb = (blk_hdr *)l;
    if (!b->live) {     // first use of the slot: the parts that never change
        int e = ent_new(), gk = e < 0 ? -1 : gate_alloc(e); if (gk < 0 || gate_set(gk, retzero())) { pthread_mutex_unlock(&g_blklock); return 0; }
        b->ent = e; rl_ent *h = &g_ent[e]; h->kind = E_BLOCK; h->slot = k; h->gk = gk; strlcpy(h->sel, "(block)", sizeof h->sel); strlcpy(h->cname, "block", sizeof h->cname);
        b->live = inj_sign(1, g_st[gk].x, T + 16);
        rb->isa = (void *)inj_sign(3, inj_there((uint64_t)(void *)_NSConcreteMallocBlock & USTRIP), (T & 0xffffffffffffull) | (0x6AE1ull << 48)); rb->desc = (void *)(T + 0x20);
        uint64_t *desc = (uint64_t *)(l + 0x20); desc[0] = 0; desc[1] = 32; desc[2] = T + 0x48; desc[3] = 0;
        if (!b->live || !rb->isa) { b->live = 0; pthread_mutex_unlock(&g_blklock); return 0; } }
    strlcpy((char *)l + 0x48, sig.UTF8String, 0xb0); rb->reserved = 0; rb->invoke = (void *)b->live; rb->flags = (1 << 24) | (1 << 30) | 2;      // heap block, has a signature, one reference
    b->local = (void *)CFBridgingRetain([blk copy]); b->busy = 1; b->last = now; rl_ent *h = &g_ent[b->ent]; h->lay = L; h->blk = b->local; strlcpy(h->types, sig.UTF8String, sizeof h->types); h->installed = 1;
    pthread_mutex_unlock(&g_blklock); return T;
}
id rl_block_import(uint64_t r, int owned) {
    if (!r) return nil; id mine = rl_block_local(r); if (mine) return mine;
    RLProxy *p = [RLProxy proxyWithRemote:r owned:owned]; if (!p) return nil;
    NSString *s0 = rl_string(rl_c("_Block_signature", 1, r)), *sig = clean_sig(s0.UTF8String);
    uint64_t t; uint64_t *l = rl_scratch(8, &t); rl_c("memcpy", 3, t, r + 16, 8ull); uint64_t inv = *l & USTRIP; if (!inv) return nil;
    NSNumber *fn = @(inj_sign(1, inv, 0));
    void (^b)(void) = ^{ (void)p; (void)sig; (void)fn; }; id heap = [b copy]; blk_hdr *bh = (__bridge void *)heap;       // a real heap block keeps the three objects; only its invoke function is replaced
    bh->invoke = ptrauth_auth_and_resign((void *)rl_blk_stub, ptrauth_key_function_pointer, 0, ptrauth_key_asia, &bh->invoke);
    return heap;
}

// ---------------- hooks and methods ----------------
static int install(int i) {
    rl_ent *h = &g_ent[i]; if (h->installed || h->kind != E_HOOK) return 0;
    h->rcls = rl_remote_class((Class)h->clsobj); if (!h->rcls) { rl_log(@"[HOOK] %s: class not found in SpringBoard - hook skipped", h->sel); return -1; }
    h->meta = rl_c("class_isMetaClass", 1, h->rcls) & 1; NSString *cn = rl_string(rl_c("class_getName", 1, h->rcls)); strlcpy(h->cname, cn.UTF8String ?: "?", sizeof h->cname);
    h->rsel = rl_sel(h->sel); uint64_t m = rl_c("class_getInstanceMethod", 2, h->rcls, h->rsel);
    if (!m) { rl_log(@"[HOOK] %c[%s %s]: no such method in SpringBoard - hook skipped", h->meta ? '+' : '-', h->cname, h->sel); return -1; }
    uint64_t rtypes = rl_c("method_getTypeEncoding", 1, m); NSString *t = rl_string(rtypes); if (!t.length) return -1; strlcpy(h->types, t.UTF8String, sizeof h->types);
    h->lay = rl_layout_for(h->types); if (h->pred ? strpbrk(h->types, "fd{") != NULL : !h->lay->ok) { rl_log(@"[HOOK] %s: argument types \"%s\" are not supported - hook skipped", h->sel, h->types); return -1; }
    if (deadman_setup()) { rl_log(@"[HOOK] no dead-man switch - not hooking"); return -1; }
    // the current implementation is the original (after an earlier run of this app it is that run's gate entry, by now a plain jump to the real one)
    char an[200]; snprintf(an, sizeof an, "rl_orig_%d_%s", i, h->sel); h->alias = rl_c("sel_registerName", 1, rl_cstr(an)); h->orig = rl_c("method_getImplementation", 1, m);
    if (h->gk < 0) h->gk = gate_alloc(i);
    if (!h->orig || !h->alias || h->gk < 0 || gate_set(h->gk, h->orig)) { rl_log(@"[HOOK] %s: could not be prepared - hook skipped", h->sel); return -1; }
    rl_c("class_addMethod", 4, h->rcls, h->alias, h->orig, rtypes);
    h->fimp = g_pump_sign(g_st[h->gk].x); if (!h->fimp) return -1;
    h->installed = 1; rl_c("class_replaceMethod", 4, h->rcls, h->rsel, h->fimp, rtypes); h->rmethod = rl_c("class_getInstanceMethod", 2, h->rcls, h->rsel);
    rl_log(@"[HOOK] %c[%s %s] hooked (types %s)", h->meta ? '+' : '-', h->cname, h->sel, h->types); return 0;
}
// ---- methods a tweak added, looked up for a call that starts in this app (Bridge.m, -[RLProxy forwardInvocation:]) ----
static NSMutableDictionary *g_lm_cache, *g_lm_supers; static os_unfair_lock g_lm_lock = OS_UNFAIR_LOCK_INIT;
static NSArray *lm_chain(uint64_t rc) {       // the class and the classes above it
    os_unfair_lock_lock(&g_lm_lock); NSArray *a = g_lm_supers[@(rc)]; os_unfair_lock_unlock(&g_lm_lock); if (a) return a;
    NSMutableArray *m = [NSMutableArray array]; for (uint64_t c = rc; c && m.count < 64; c = rl_c("class_getSuperclass", 1, c)) [m addObject:@(c)];
    os_unfair_lock_lock(&g_lm_lock); if (!g_lm_supers) g_lm_supers = [NSMutableDictionary dictionary]; g_lm_supers[@(rc)] = m; os_unfair_lock_unlock(&g_lm_lock); return m;
}
IMP rl_local_method(uint64_t rcls, SEL sel) {
    if (!rcls || !sel || !g_ent) return NULL; const char *sn = sel_getName(sel);
    NSString *key = [NSString stringWithFormat:@"%llx %s", rcls, sn];
    os_unfair_lock_lock(&g_lm_lock); NSValue *have = g_lm_cache[key]; os_unfair_lock_unlock(&g_lm_lock); if (have) return (IMP)have.pointerValue;
    IMP imp = NULL; int any = 0; for (int i = 0; i < g_nent && !any; i++) any = g_ent[i].kind == E_METHOD && g_ent[i].repl && !strcmp(g_ent[i].sel, sn);
    if (any) for (NSNumber *c in lm_chain(rcls)) { uint64_t rc = c.unsignedLongLongValue;      // the nearest class wins, as in a method lookup
        for (int i = 0; i < g_nent && !imp; i++) { rl_ent *h = &g_ent[i]; if (h->kind == E_METHOD && h->rcls == rc && h->repl && h->installed && !strcmp(h->sel, sn)) imp = h->repl; }
        if (imp) break; }
    os_unfair_lock_lock(&g_lm_lock); if (!g_lm_cache) g_lm_cache = [NSMutableDictionary dictionary]; g_lm_cache[key] = [NSValue valueWithPointer:(void *)imp]; os_unfair_lock_unlock(&g_lm_lock);
    return imp;
}
int rl_method_add(uint64_t rcls, const char *cname, SEL sel, IMP imp, const char *types, uint64_t fallback_super) {
    os_unfair_lock_lock(&g_lm_lock); [g_lm_cache removeAllObjects]; os_unfair_lock_unlock(&g_lm_lock);
    if (!rcls || !g_rl_ready || !types) return -1; ents(); const rl_layout *L = rl_layout_for(types); const char *sn = sel_getName(sel);
    if (!L->ok) { rl_log(@"[TWEAK] %s %s: argument types \"%s\" are not supported - SpringBoard cannot call this method", cname, sn, types); return -1; }
    if (deadman_setup()) return -1;
    uint64_t rsel = rl_sel(sn); int i = -1;
    for (int k = 0; k < g_nent; k++) if (g_ent[k].kind == E_METHOD && g_ent[k].rcls == rcls && g_ent[k].rsel == rsel) i = k;
    if (i < 0) i = ent_new(); if (i < 0) return -1;
    rl_ent *h = &g_ent[i]; h->kind = E_METHOD; h->repl = imp; h->lay = L; h->rcls = rcls; h->rsel = rsel; h->fam = (uint8_t)rl_sel_family(sn);
    strlcpy(h->cname, cname ?: "?", sizeof h->cname); strlcpy(h->sel, sn, sizeof h->sel); strlcpy(h->types, types, sizeof h->types);
    static uint64_t lastcls; static int lastmeta; if (lastcls != rcls) { lastmeta = rl_c("class_isMetaClass", 1, rcls) & 1; lastcls = rcls; } h->meta = (uint8_t)lastmeta;
    // without this app the method is the superclass's, or does nothing and returns 0
    uint64_t sm = fallback_super ? rl_c("class_getInstanceMethod", 2, fallback_super, rsel) : 0, fb = sm ? rl_c("method_getImplementation", 1, sm) : 0;
    if (h->gk < 0) h->gk = gate_alloc(i); if (h->gk < 0 || gate_set(h->gk, fb ? fb : retzero())) return -1;
    h->orig = fb; h->fimp = g_pump_sign(g_st[h->gk].x); if (!h->fimp) return -1;
    h->installed = 1; rl_c("class_replaceMethod", 4, rcls, rsel, h->fimp, rl_cstr(types)); h->rmethod = rl_c("class_getInstanceMethod", 2, rcls, rsel);
    os_unfair_lock_lock(&g_lm_lock); [g_lm_cache removeAllObjects]; os_unfair_lock_unlock(&g_lm_lock);
    return 0;
}
void rl_hooks_install_pending(void) {
    ents(); int ok = 0, n = 0; for (int i = 0; i < g_nent; i++) if (g_ent[i].kind == E_HOOK) { n++; if (!install(i)) ok++; }
    if (!g_armed) rearm_all();
    if (n) rl_log(@"[HOOK] %d of %d hooks installed", ok, n);
}
void rl_hooks_remove_all(void) {
    if (!g_armed || !g_dm_master) return; g_armed = 0;
    rl_m(g_dm_master, "invoke", 0);                 // SpringBoard runs the dead-man list now: the gate is open
    rl_log(@"[HOOK] gate opened: SpringBoard runs its own code again");
}
void MSHookMessageEx(Class cls, SEL sel, IMP imp, IMP *result) {
    ents(); if (result) *result = NULL;
    if (!cls || !sel || !imp) { rl_log(@"[HOOK] %s: class not found in SpringBoard - hook skipped", sel ? sel_getName(sel) : "?"); return; }
    int i = ent_new(); if (i < 0) return; rl_ent *h = &g_ent[i]; h->kind = E_HOOK; h->clsobj = (id)cls; h->repl = imp; strlcpy(h->sel, sel_getName(sel), sizeof h->sel); h->fam = (uint8_t)rl_sel_family(h->sel);
    if (result) { pthread_mutex_lock(&g_entlock); if (g_nstub < RL_MAXSTUB) { h->stub = g_nstub++; g_stub_ent[h->stub] = i; *result = (IMP)g_stubs[h->stub]; } pthread_mutex_unlock(&g_entlock);
        if (h->stub < 0) rl_log(@"[HOOK] %s: no %%orig trampoline left (more than %d hooks with %%orig)", h->sel, RL_MAXSTUB); }
    if (g_rl_ready) install(i);
}
// See filter_step. arg = number of the argument (0 = the first one after the selector); the token turns the filter on and off.
int rl_hook_filter(Class cls, SEL sel, int arg, const char *format) {
#ifdef RL_APP_ENGINE
    if (!cls || arg < 0 || arg > 5 || !g_rl_ready) return -1; ents(); NSMutableArray *owned = [NSMutableArray array];
    if (!g_flt_send) { g_flt_sel = rl_sel("filteredArrayUsingPredicate:"); g_flt_send = rl_fn("objc_msgSend"); }
    uint64_t p = rl_m_retained(rl_class("NSPredicate"), "predicateWithFormat:", 1, rl_export(@(format), owned)); rl_release_owned(owned); if (!p || !g_flt_send) return -1;
    int i = ent_new(); if (i < 0) return -1; rl_ent *h = &g_ent[i]; h->kind = E_HOOK; h->clsobj = (id)cls; h->pred = p; h->parg = 2 + arg; h->pon = 1; strlcpy(h->sel, sel_getName(sel), sizeof h->sel);
    return install(i) ? -1 : i;
#else
    rl_log(@"[HOOK] filter works in an app, not in SpringBoard"); return -1;
#endif
}
void rl_filter_set(int token, int on) { if (token >= 0 && token < g_nent) g_ent[token].pon = on; }
// A hook whose code is not a function of its own (a script, Script.m): `fn` gets the method's type encoding and the
// argument registers as local values, and fills the result registers. The token calls the original (rl_hook_orig).
static void generic_never(void) {}
int rl_hook_generic(Class cls, SEL sel, rl_generic_hook fn, void *ctx) {
    IMP orig = NULL; int before = g_nent; MSHookMessageEx(cls, sel, (IMP)generic_never, &orig);
    if (g_nent == before || !orig) return -1;
    rl_ent *h = &g_ent[g_nent - 1]; for (int i = g_nent - 1; i >= before; i--) if (g_ent[i].repl == (IMP)generic_never && !g_ent[i].gfn && !strcmp(g_ent[i].sel, sel_getName(sel))) { h = &g_ent[i]; break; }
    h->gctx = ctx; h->gfn = fn;
    return g_rl_ready && !h->installed ? -1 : h->stub;
}
void rl_hook_orig(int token, uint8_t *frame, uint8_t *ret) { rl_orig_dispatch((uint64_t)token, frame, ret); }
void MSHookFunction(void *symbol, void *replace, void **result) {
    rl_log(@"[HOOK] MSHookFunction is not available: SpringBoard's code cannot be patched (the original is returned)"); if (result) *result = symbol;
}
