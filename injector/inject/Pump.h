// Pump.h - "call pump": function calls inside SpringBoard without touching the kernel (see Pump.m).
#ifndef PUMP_H
#define PUMP_H
#import <Foundation/Foundation.h>
#include <pthread.h>

#define PUMP_K        4            // calls per turn
#define PUMP_FRAME    0xE0         // register part of a call frame: x0-x7 at +0, x8 at +0x40, q0-q7 at +0x50
#define PUMP_STACKMAX 0x300        // room for stack arguments behind the register part
#define PUMP_SIZE     0x80000      // shared file
#define PUMP_SCRATCH  0x10000      // scratch area [PUMP_SCRATCH, PUMP_SIZE)
#define PUMP_EXTRA    0x40000      // the file is this much longer than the part both sides map as a whole (pages mapped one by one: Hook.m)

typedef struct Pump {
    int fd; uint8_t *L; uint64_t T;         // shared file: descriptor, our mapping, address of the target's mapping
    uint64_t rfd;                           // the file's descriptor inside the target
    uint64_t nop;                           // signed pointer of a harmless one-argument function (objc_retain)
    uint32_t scratch;                       // bump pointer inside the scratch area
    off_t end;                              // end of the file: a turn is triggered by appending one byte (the token)
    int patient;                            // > 0: the next turn is a wait that is not expected to end soon (number of such waits in a row)
    pthread_mutex_t lock; char path[200]; const char *name;
} Pump;

// A caller used while a pump is being built: runs fn(a[0..7]) in the target. fn is a plain address. retain = 1: the
// result is an Objective-C object that must stay alive (+1).
typedef uint64_t (*pump_caller)(void *ctx, uint64_t fn, const uint64_t a[8], int retain);

int  pump_local_create(Pump *p, const char *path, const char *name);        // creates and maps the shared file
int  pump_build(Pump *p, pump_caller call, void *ctx, uint64_t path_in_target, uint64_t queue);
// The target can have the system libraries at another address than this app (WeChat: a shared cache of its own at every
// launch, #66). Every address of this app's shared cache that goes to the target passes inj_there(), one that comes
// back is looked at here through inj_here(). inj_delta is 0 for SpringBoard and most apps.
extern int64_t inj_delta;
uint64_t inj_there(uint64_t own); uint64_t inj_here(uint64_t theirs);      // inj_here: 0 = not an address of the target's shared cache
uint64_t pump_own(const char *name);                                         // the address in this app
uint64_t pump_sym(const char *name);                                         // dlsym, stripped; 0 = missing
uint64_t pump_invoking(void);                                                // CoreFoundation ___invoking___

// One turn: up to PUMP_K calls in order. pump_begin locks the pump, pump_end unlocks it.
void  pump_begin(Pump *p);
void *pump_frame(Pump *p, int slot);                                         // our view of the slot's frame (PUMP_FRAME + stack)
void  pump_set(Pump *p, int slot, uint64_t signed_fn, int alias, uint32_t framelen);   // alias >= 0: frame = return buffer of that slot
void  pump_set_at(Pump *p, int slot, uint64_t signed_fn, uint64_t frame_in_target);   // the registers come from memory of the target (0xE0 readable bytes)
int   pump_run(Pump *p, int nslots, int timeout_ms);                         // 0 = done
void *pump_ret(Pump *p, int slot);                                           // return registers (same layout as a frame)
void  pump_end(Pump *p);

// scratch memory inside the shared file (valid until pump_scratch_reset); returns our pointer, *t = target address
void *pump_scratch(Pump *p, size_t n, uint64_t *t);
void  pump_scratch_reset(Pump *p);
uint64_t pump_cstr(Pump *p, const char *s);                                  // target address of a copy of s

// convenience (integer/pointer arguments only). fn is a signed function pointer valid in the target.
uint64_t pump_call(Pump *p, uint64_t signed_fn, int nargs, ...);
uint64_t pump_callv(Pump *p, uint64_t signed_fn, const uint64_t a[8], int retain);

extern void (*g_pump_idle)(void);                   // polled by the tweak thread while it waits for a call (hooks, Hook.m)
extern int (*g_pump_is_tweak_thread)(void);         // 1 on the thread that runs tweak code (unset: the main thread)
extern uint64_t (*g_pump_sign)(uint64_t addr);      // function pointer signature for the target (key A, modifier 0)
uint64_t pump_fn(const char *name);                 // signed pointer of an exported function (cached)
#endif
