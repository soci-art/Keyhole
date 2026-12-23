#ifndef KEYHOLE_HOOK_H
#define KEYHOLE_HOOK_H

#include <stdbool.h>
#include <stdint.h>
#include <sys/socket.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Installs the libc connect() hook with fishhook. Idempotent.
bool KHInstallConnectHook(void);

/// True after KHInstallConnectHook succeeded.
bool KHIsConnectHookInstalled(void);

/// Runtime master gate. The hook ships disabled; even after installation it
/// passes every call straight through until this is enabled.
void KHSetConnectHookEnabled(bool enabled);
bool KHIsConnectHookEnabled(void);

/// Shape that the probe found working, so the hook tries it first.
/// 0 = lo0 + source + ::ffff:0.0.0.0
/// 1 = lo0 + ::ffff:<if-IP> (no source bind)
/// 2 = <if> + source + destination ::ffff:<if-IP>
/// 3 = <if> + destination ::ffff:<if-IP> (no source bind)
/// 4 = <if> + source + destination ::ffff:0.0.0.0
void KHSetPreferredConnectShape(int shape);
int KHGetPreferredConnectShape(void);

/// Always calls the original libc connect(), never the hook. Used by the probe
/// so negative controls cannot be affected by an installed hook.
int KHRealConnect(int fd, const struct sockaddr *address, socklen_t length);

uint64_t KHHookAttemptCount(void);
uint64_t KHHookSuccessCount(void);
uint64_t KHHookFallbackCount(void);
uint64_t KHHookRerouteFailureCount(void);

#ifdef __cplusplus
}
#endif

#endif /* KEYHOLE_HOOK_H */
