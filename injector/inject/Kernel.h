// Kernel.h - the kernel side of the injector: one session of the Neural Engine read/write primitive (terminus/),
// wrapped in the few calls Inject.m needs.
#import <Foundation/Foundation.h>

// Opens kernel read/write, takes read-write sandbox extensions for the data volume (the call pumps are files in
// /private/var/tmp), runs `hook` with fast kernel I/O open, then closes everything again. 0 = the hook ran.
int kernel_run(void (*hook)(void));

int fc_kread(uint64_t address, void *out, uint32_t size);       // 0 = read
int fc_kernel_39bit(void);                                      // 1 = kernel addresses have 39 bits (A13 ... A17), 0 = 47 (M-series, iPhone 19)
uint64_t fc_strip(uint64_t pointer);                            // removes a pointer signature
uint64_t fc_proc(void);                                         // this process' proc
uint64_t fc_task(void);                                         // this process' task

// One aligned 64-bit store, read back afterwards. What other threads can see on the way:
//   new value above the old one   one atomic store (old -> new)
//   new value zero                one store (old -> 0)
//   otherwise                     old -> 0 -> new, two stores a few milliseconds apart
// The store also reads four bytes 0x40 past the target: they must lie in the same allocation.
// live = the owner may change the field at once (no read-back check).
int fc_kwrite64(const char *what, uint64_t address, uint64_t value, int live);
int kernel_selftest(void);                                      // launch argument "ktest": session, sandbox extensions, timed reads
int fc_cs_debug(pid_t pid);                                     // CS_DEBUGGED on another process: a copy of its proc_ro with the flag, p_proc_ro swapped
int fc_cs_restore(pid_t pid);                                   // put the original p_proc_ro back
