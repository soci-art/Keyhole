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

/// Replacement for connect() that reroutes loopback/ANY port-62078 AF_INET
/// connects through the mapped-IPv6 + IPV6_BOUND_IF=lo0 + non-P2P source path.
int KHConnectReplacement(int fd, const struct sockaddr *address, socklen_t length);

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
