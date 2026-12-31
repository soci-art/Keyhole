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

// Can the target run code we bring? A 0x4000-byte RWX page, two instructions (mov w0, #42 ; ret),
// called and freed. This is the first step of a loader of our own (C).
int rl_exec_test(char *out, size_t outlen) {
    void *p = mmap(NULL, 0x4000, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) { snprintf(out, outlen, "mmap failed errno %d (%s)", errno, strerror(errno)); return -1; }
    const uint32_t code[] = { 0x52800540u, 0xd65f03c0u };      // mov w0, #42 ; ret
    rl_log(@"[APPS] exec test: rwx page at %p", p);
    memcpy(p, code, sizeof code);
    __builtin___clear_cache((char *)p, (char *)p + sizeof code);
    // arm64e: a function pointer is signed; sign the page address the way C does for code pointers
    int (*fn)(void) = ptrauth_sign_unauthenticated((void *)p, ptrauth_key_function_pointer, 0);
    rl_log(@"[APPS] exec test: signed fn %p, calling", (void *)fn);
    int r = fn();
    rl_log(@"[APPS] exec test: returned %d", r);
    munmap(p, 0x4000);
    snprintf(out, outlen, "rwx code returned %d (want 42)", r);
    return r;
}
