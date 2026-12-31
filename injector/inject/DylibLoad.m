//  DylibLoad.m - runs inside the target app (one copy per engine): dlopen a dylib in the app process.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <string.h>
#include <fcntl.h>
#include <errno.h>
#include <unistd.h>
#include <sys/mman.h>
#include <ptrauth.h>
#include <sys/stat.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/vm_region.h>
#import "Bridge.h"

#ifndef MAP_JIT
#define MAP_JIT 0x800
#endif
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

// Probe for the log: what the kernel says about the file's code signature, the step dyld does with
// fcntl(F_ADDFILESIGS_RETURN) before it maps a shared library. Read-only: no kernel memory is changed.
// Return: the fcntl result (-1 with errno on failure), `out` describes it.
int rl_probe_dylib(const char *path, char *out, size_t outlen) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) { snprintf(out, outlen, "open errno %d (%s)", errno, strerror(errno)); return -1; }
    fsignatures_t fs; memset(&fs, 0, sizeof fs);
    fs.fs_file_start = 0; fs.fs_blob_start = NULL; fs.fs_blob_size = 0; fs.fs_fsignatures_size = sizeof fs;
    errno = 0;
    int r = fcntl(fd, F_ADDFILESIGS_RETURN, &fs); int e = errno;
    snprintf(out, outlen, "fcntl(F_ADDFILESIGS_RETURN) = %d errno %d (%s); blob 0x%llx size 0x%llx hash_type %d cdhash %02x%02x%02x%02x%02x%02x%02x%02x...",
             r, e, strerror(e), (unsigned long long)(uintptr_t)fs.fs_blob_start, (unsigned long long)fs.fs_blob_size, fs.fs_hash_type,
             (unsigned char)fs.fs_cdhash[0], (unsigned char)fs.fs_cdhash[1], (unsigned char)fs.fs_cdhash[2], (unsigned char)fs.fs_cdhash[3],
             (unsigned char)fs.fs_cdhash[4], (unsigned char)fs.fs_cdhash[5], (unsigned char)fs.fs_cdhash[6], (unsigned char)fs.fs_cdhash[7]);
    close(fd);
    // second question: would the kernel let the file be mapped executable (dyld maps the text right after
    // the fcntl), and is an anonymous executable page allowed at all (for a loader of our own)?
    int fdx = open(path, O_RDONLY); struct stat st; void *fm = MAP_FAILED, *am = MAP_FAILED; int fe = 0, ae = 0;
    if (fdx >= 0 && !fstat(fdx, &st)) { errno = 0; fm = mmap(NULL, (size_t)st.st_size, PROT_READ | PROT_EXEC, MAP_PRIVATE, fdx, 0); fe = errno; if (fm != MAP_FAILED) munmap(fm, (size_t)st.st_size); }
    if (fdx >= 0) close(fdx);
    errno = 0; am = mmap(NULL, 0x4000, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); ae = errno;
    if (am != MAP_FAILED) munmap(am, 0x4000);
    size_t n = strlen(out);
    snprintf(out + n, outlen > n ? outlen - n : 0, "; mmap(READ|EXEC, file) = %p errno %d (%s); mmap(RWX, anon) = %p errno %d (%s)",
             fm, fe, strerror(fe), am, ae, strerror(ae));
    return r;
}

// What the region around p really is: the crash report showed "rw-/rwx" - mmap(PROT_EXEC) succeeds but X is
// not kept. Read-only question about our own task, nothing is written.
static void rl_log_region(const char *what, void *p) {
    vm_address_t a = (vm_address_t)p; vm_size_t sz = 0; vm_region_basic_info_data_64_t bi;
    mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t obj = 0;
    kern_return_t k = vm_region_64(mach_task_self(), &a, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&bi, &cnt, &obj);
    if (k == KERN_SUCCESS) rl_log(@"[APPS] exec test: %s region 0x%llx+0x%llx protection %x max %x", what,
                                  (unsigned long long)a, (unsigned long long)sz, (unsigned)bi.protection, (unsigned)bi.max_protection);
    else rl_log(@"[APPS] exec test: %s region query failed (%d)", what, (int)k);
}

// The code-signing state of this process: flags and the two entitlements that would allow executable pages.
static void rl_log_cs(void) {
    uint32_t fl = 0; int r = csops(getpid(), 0, &fl, sizeof fl);
    rl_log(@"[APPS] exec test: csops status = %d, csflags 0x%x", r, fl);
    static char b[0x8000]; memset(b, 0, sizeof b);
    errno = 0; r = csops(getpid(), 7, b, sizeof b - 1);        // 7: CS_OPS_ENTITLEMENTS_BLOB
    if (r) { rl_log(@"[APPS] exec test: entitlements blob csops = %d errno %d (%s)", r, errno, strerror(errno)); return; }
    rl_log(@"[APPS] exec test: entitlements: dynamic-codesigning %s, get-task-allow %s", strstr(b, "dynamic-codesigning") ? "yes" : "no",
           strstr(b, "get-task-allow") ? "yes" : "no");
}

// Can the target run code we bring? A 0x4000-byte RWX page, two instructions (mov w0, #42 ; ret),
// called and freed. This is the first step of a loader of our own (C).
int rl_exec_test(char *out, size_t outlen) {
    const uint32_t code[] = { 0x52800540u, 0xd65f03c0u };      // mov w0, #42 ; ret
    rl_log_cs();
    void *jwp = dlsym(RTLD_DEFAULT, "pthread_jit_write_protect_np");
    rl_log(@"[APPS] exec test: pthread_jit_write_protect_np %s", jwp ? "present" : "absent");
    void *p = mmap(NULL, 0x4000, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) { snprintf(out, outlen, "mmap failed errno %d (%s)", errno, strerror(errno)); return -1; }
    rl_log(@"[APPS] exec test: rwx page at %p", p);
    rl_log_region("rwx", p);
    memcpy(p, code, sizeof code);
    __builtin___clear_cache((char *)p, (char *)p + sizeof code);
    // MAP_JIT: the kernel's JIT path (developer mode is on). Writes go through the thread's JIT window.
    errno = 0; void *j = mmap(NULL, 0x4000, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS | MAP_JIT, -1, 0);
    int je = errno;
    rl_log(@"[APPS] exec test: map_jit page = %p (errno %d %s)", j, j == MAP_FAILED ? je : 0, j == MAP_FAILED ? strerror(je) : "ok");
    int jr = -1;
    if (j != MAP_FAILED) {
        rl_log_region("map_jit", j);
        if (jwp) ((void (*)(int))jwp)(0);
        memcpy(j, code, sizeof code);
        __builtin___clear_cache((char *)j, (char *)j + sizeof code);
        if (jwp) ((void (*)(int))jwp)(1);
        int (*jf)(void) = ptrauth_sign_unauthenticated((void *)j, ptrauth_key_function_pointer, 0);
        rl_log(@"[APPS] exec test: signed jit fn %p, calling", (void *)jf);
        jr = jf();
        rl_log(@"[APPS] exec test: map_jit returned %d (want 42)", jr);
        munmap(j, 0x4000);
    }
    // arm64e: a function pointer is signed; sign the page address the way C does for code pointers
    int (*fn)(void) = ptrauth_sign_unauthenticated((void *)p, ptrauth_key_function_pointer, 0);
    rl_log(@"[APPS] exec test: signed fn %p, calling", (void *)fn);
    int r = fn();
    rl_log(@"[APPS] exec test: returned %d", r);
    munmap(p, 0x4000);
    snprintf(out, outlen, "rwx code returned %d (want 42); map_jit %d", jr == 42 ? 42 : r, jr);
    return jr == 42 ? 42 : r;
}
