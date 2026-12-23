#import "KeyholeHook.h"

#import <arpa/inet.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <poll.h>
#import <pthread.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>

#import "fishhook.h"

// The upstream ldprobe technique, in one place:
//
//   socket(AF_INET6, SOCK_STREAM, 0)
//   IPV6_V6ONLY = 0
//   IPV6_BOUND_IF = lo0
//   bind(::ffff:<non-loopback, non-P2P IPv4 of en0 / bridge100>)
//   connect(::ffff:0.0.0.0:62078)
//
// This matches ldprobe's "LD map 0.0.0.0 <- src <if> lo0" attempt. The kernel
// then routes the peer through the interface address instead of the loopback
// address that lockdownd's iOS 26.4+ source check rejects.
//
// Keyhole also tries ldprobe's other accepted shape, "LD map <if>IP <- no src
// lo0", because the probe accepts either and the UI must not report a pass
// that the hook cannot reproduce.

#define KH_LOCKDOWN_PORT 62078
#define KH_CONNECT_TIMEOUT_MS 1200
#define KH_MAX_CANDIDATES 3

typedef int (*KHConnectFn)(int, const struct sockaddr *, socklen_t);

static KHConnectFn g_real_connect = NULL;
static volatile int g_hook_installed = 0;
static volatile int g_hook_enabled = 0;
static volatile int g_preferred_shape = -1;

static uint64_t g_attempts = 0;
static uint64_t g_successes = 0;
static uint64_t g_fallbacks = 0;
static uint64_t g_reroute_failures = 0;

static pthread_once_t g_install_once = PTHREAD_ONCE_INIT;
static int g_install_result = 0;

typedef struct {
    char name[IFNAMSIZ];
    struct in_addr address;
    int priority;
} KHCandidate;

static int KHCallRealConnect(int fd, const struct sockaddr *address, socklen_t length) {
    KHConnectFn fn = __atomic_load_n(&g_real_connect, __ATOMIC_ACQUIRE);
    if (fn == NULL) {
        fn = (KHConnectFn)(void *)dlsym(RTLD_DEFAULT, "connect");
    }
    if (fn == NULL) {
        errno = ENOSYS;
        return -1;
    }
    return fn(fd, address, length);
}

int KHRealConnect(int fd, const struct sockaddr *address, socklen_t length) {
    return KHCallRealConnect(fd, address, length);
}

static int KHInterfacePriority(const char *name) {
    if (strcmp(name, "en0") == 0) {
        return 0;
    }
    if (strncmp(name, "bridge", 6) == 0) {
        return 1;
    }
    return 2;
}

/// Collects the same interfaces ldprobe treats as non-P2P IPv4 candidates:
/// up, not loopback, not point-to-point, not a utun/ipsec tunnel, not pdp*.
/// en0 is preferred, then bridge* (Personal Hotspot), then anything else.
static int KHCollectCandidates(KHCandidate *out, int capacity) {
    if (out == NULL || capacity <= 0) {
        return 0;
    }

    int count = 0;
    struct ifaddrs *head = NULL;
    if (getifaddrs(&head) != 0 || head == NULL) {
        return 0;
    }

    for (struct ifaddrs *ifa = head; ifa != NULL; ifa = ifa->ifa_next) {
        if (ifa->ifa_addr == NULL || ifa->ifa_name == NULL) {
            continue;
        }
        if (ifa->ifa_addr->sa_family != AF_INET) {
            continue;
        }
        if ((size_t)ifa->ifa_addr->sa_len < sizeof(struct sockaddr_in)) {
            continue;
        }
        if ((ifa->ifa_flags & IFF_UP) == 0) {
            continue;
        }
        if ((ifa->ifa_flags & IFF_LOOPBACK) != 0 ||
            (ifa->ifa_flags & IFF_POINTOPOINT) != 0) {
            continue;
        }
        if (strncmp(ifa->ifa_name, "utun", 4) == 0 ||
            strncmp(ifa->ifa_name, "ipsec", 5) == 0 ||
            strncmp(ifa->ifa_name, "pdp", 3) == 0) {
            continue;
        }

        struct sockaddr_in sin;
        memset(&sin, 0, sizeof(sin));
        memcpy(&sin, ifa->ifa_addr, sizeof(sin));
        if (sin.sin_addr.s_addr == htonl(INADDR_ANY)) {
            continue;
        }
        uint32_t host = ntohl(sin.sin_addr.s_addr);
        if ((host >> 24) == 127 || host == 0) {
            continue;
        }

        bool duplicate = false;
        for (int i = 0; i < count; i++) {
            if (out[i].address.s_addr == sin.sin_addr.s_addr &&
                strcmp(out[i].name, ifa->ifa_name) == 0) {
                duplicate = true;
                break;
            }
        }
        if (duplicate || count >= capacity) {
            continue;
        }

        KHCandidate candidate;
        memset(&candidate, 0, sizeof(candidate));
        strlcpy(candidate.name, ifa->ifa_name, sizeof(candidate.name));
        candidate.address = sin.sin_addr;
        candidate.priority = KHInterfacePriority(ifa->ifa_name);
        out[count++] = candidate;
    }

    freeifaddrs(head);

    for (int i = 0; i < count; i++) {
        for (int j = i + 1; j < count; j++) {
            int cmp = out[i].priority - out[j].priority;
            if (cmp == 0) {
                cmp = strcmp(out[i].name, out[j].name);
            }
            if (cmp > 0) {
                KHCandidate tmp = out[i];
                out[i] = out[j];
                out[j] = tmp;
            }
        }
    }
    return count;
}

static struct in6_addr KHMapIPv4(struct in_addr address) {
    struct in6_addr mapped;
    memset(&mapped, 0, sizeof(mapped));
    mapped.s6_addr[10] = 0xff;
    mapped.s6_addr[11] = 0xff;
    memcpy(&mapped.s6_addr[12], &address.s_addr, sizeof(address.s_addr));
    return mapped;
}

static void KHCopyIntOption(int from, int to, int level, int option) {
    int value = 0;
    socklen_t length = (socklen_t)sizeof(value);
    if (getsockopt(from, level, option, &value, &length) == 0) {
        (void)setsockopt(to, level, option, &value, length);
    }
}

static void KHCopyTimevalOption(int from, int to, int option) {
    struct timeval value;
    memset(&value, 0, sizeof(value));
    socklen_t length = (socklen_t)sizeof(value);
    if (getsockopt(from, SOL_SOCKET, option, &value, &length) == 0) {
        (void)setsockopt(to, SOL_SOCKET, option, &value, length);
    }
}

/// Copies options an app may have set before connect(), so replacing the
/// descriptor with dup2() does not drop its timeout/keepalive/no-sigpipe
/// preferences. (kqueue registrations and dup() aliases of the old fd are not
/// preserved by dup2; see docs/ARCHITECTURE.md.)
static void KHCopySocketOptions(int from, int to) {
    KHCopyIntOption(from, to, SOL_SOCKET, SO_NOSIGPIPE);
    KHCopyIntOption(from, to, SOL_SOCKET, SO_KEEPALIVE);
    KHCopyIntOption(from, to, SOL_SOCKET, SO_RCVBUF);
    KHCopyIntOption(from, to, SOL_SOCKET, SO_SNDBUF);
    KHCopyTimevalOption(from, to, SO_RCVTIMEO);
    KHCopyTimevalOption(from, to, SO_SNDTIMEO);
    KHCopyIntOption(from, to, IPPROTO_TCP, TCP_NODELAY);
    KHCopyIntOption(from, to, IPPROTO_TCP, TCP_KEEPALIVE);
    KHCopyIntOption(from, to, IPPROTO_TCP, TCP_KEEPINTVL);
    KHCopyIntOption(from, to, IPPROTO_TCP, TCP_KEEPCNT);
}

/// Returns:
///   0  connected now; originalFD now refers to the replacement socket
///   1  non-blocking connect is in progress; originalFD now refers to the
///      replacement socket and the caller must return -1/errno=EINPROGRESS
///  -1  not replaced; originalFD is untouched and errno describes the failure
static int KHConnectViaMapped(
    int originalFD,
    struct in_addr source,
    struct in_addr destination,
    int originalStatusFlags,
    const char *interfaceName
) {
    bool sourceBound = source.s_addr != 0;
    bool nonBlockingCaller = (originalStatusFlags & O_NONBLOCK) != 0;
    int originalDescriptorFlags = fcntl(originalFD, F_GETFD, 0);

    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }

    int v6Only = 0;
    if (setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, sizeof(v6Only)) != 0) {
        goto fail;
    }

    unsigned int ifIndex = interfaceName != NULL ? if_nametoindex(interfaceName) : 0;
    if (ifIndex == 0) {
        errno = ENODEV;
        goto fail;
    }
    if (setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &ifIndex, sizeof(ifIndex)) != 0) {
        goto fail;
    }

    KHCopySocketOptions(originalFD, fd);

    if (sourceBound) {
        struct sockaddr_in6 sourceAddress;
        memset(&sourceAddress, 0, sizeof(sourceAddress));
        sourceAddress.sin6_len = (uint8_t)sizeof(sourceAddress);
        sourceAddress.sin6_family = AF_INET6;
        sourceAddress.sin6_port = 0;
        sourceAddress.sin6_addr = KHMapIPv4(source);
        if (bind(fd, (const struct sockaddr *)&sourceAddress, sizeof(sourceAddress)) != 0) {
            goto fail;
        }
    }

    struct sockaddr_in6 target;
    memset(&target, 0, sizeof(target));
    target.sin6_len = (uint8_t)sizeof(target);
    target.sin6_family = AF_INET6;
    target.sin6_port = htons(KH_LOCKDOWN_PORT);
    target.sin6_addr = KHMapIPv4(destination);

    int currentFlags = fcntl(fd, F_GETFL, 0);
    if (currentFlags < 0) {
        goto fail;
    }
    if (fcntl(fd, F_SETFL, currentFlags | O_NONBLOCK) != 0) {
        goto fail;
    }

    int rc = KHCallRealConnect(fd, (const struct sockaddr *)&target, sizeof(target));
    if (rc != 0) {
        int connectError = errno;
        if (connectError != EINPROGRESS && connectError != EWOULDBLOCK) {
            errno = connectError;
            goto fail;
        }

        if (nonBlockingCaller) {
            // Preserve non-blocking connect semantics: install the connecting
            // socket over the original fd and report EINPROGRESS so the caller
            // can wait with poll/select and inspect SO_ERROR itself.
            if (fcntl(fd, F_SETFL, originalStatusFlags) != 0) {
                goto fail;
            }
            if (dup2(fd, originalFD) < 0) {
                goto fail;
            }
            if (originalDescriptorFlags >= 0 && (originalDescriptorFlags & FD_CLOEXEC) != 0) {
                (void)fcntl(originalFD, F_SETFD, FD_CLOEXEC);
            }
            close(fd);
            return 1;
        }

        struct pollfd descriptor;
        descriptor.fd = fd;
        descriptor.events = POLLOUT;
        descriptor.revents = 0;
        int polled;
        do {
            polled = poll(&descriptor, 1, KH_CONNECT_TIMEOUT_MS);
        } while (polled < 0 && errno == EINTR);
        if (polled == 0) {
            errno = ETIMEDOUT;
            goto fail;
        }
        if (polled < 0) {
            goto fail;
        }
        int socketError = 0;
        socklen_t errorLength = (socklen_t)sizeof(socketError);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) != 0) {
            goto fail;
        }
        if (socketError != 0) {
            errno = socketError;
            goto fail;
        }
    }

    if (fcntl(fd, F_SETFL, originalStatusFlags) != 0) {
        goto fail;
    }

    if (dup2(fd, originalFD) < 0) {
        goto fail;
    }
    if (originalDescriptorFlags >= 0 && (originalDescriptorFlags & FD_CLOEXEC) != 0) {
        (void)fcntl(originalFD, F_SETFD, FD_CLOEXEC);
    }

    close(fd);
    return 0;

fail: {
    int savedErrno = errno;
    close(fd);
    errno = savedErrno;
    return -1;
}
}

/// Returns true when the caller already bound a non-wildcard local address,
/// is listening, or is already connected. Such sockets must go straight to the
/// real connect so EISCONN/EINVAL and existing bindings are preserved.
static bool KHSocketHasExistingBinding(int fd) {
    struct sockaddr_storage peer;
    socklen_t peerLength = (socklen_t)sizeof(peer);
    if (getpeername(fd, (struct sockaddr *)&peer, &peerLength) == 0) {
        return true;
    }

    int accepting = 0;
    socklen_t acceptingLength = (socklen_t)sizeof(accepting);
    if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &accepting, &acceptingLength) == 0 &&
        accepting != 0) {
        return true;
    }

    struct sockaddr_storage local;
    socklen_t localLength = (socklen_t)sizeof(local);
    if (getsockname(fd, (struct sockaddr *)&local, &localLength) == 0) {
        if (local.ss_family == AF_INET) {
            struct sockaddr_in sin;
            memset(&sin, 0, sizeof(sin));
            memcpy(&sin, &local, sizeof(sin));
            if (sin.sin_addr.s_addr != htonl(INADDR_ANY) || sin.sin_port != 0) {
                return true;
            }
        } else if (local.ss_family == AF_INET6) {
            return true;
        }
    }
    return false;
}

static int KHConnectHook(int fd, const struct sockaddr *address, socklen_t length) {
    if (!__atomic_load_n(&g_hook_enabled, __ATOMIC_ACQUIRE)) {
        return KHCallRealConnect(fd, address, length);
    }
    if (address == NULL || length < (socklen_t)sizeof(struct sockaddr_in) ||
        address->sa_family != AF_INET) {
        return KHCallRealConnect(fd, address, length);
    }

    const struct sockaddr_in *sin = (const struct sockaddr_in *)address;
    if (sin->sin_port != htons(KH_LOCKDOWN_PORT)) {
        return KHCallRealConnect(fd, address, length);
    }

    uint32_t destination = ntohl(sin->sin_addr.s_addr);
    bool isLoopback = (destination >> 24) == 127;
    bool isAny = destination == 0;
    if (!isLoopback && !isAny) {
        return KHCallRealConnect(fd, address, length);
    }

    int socketType = 0;
    socklen_t typeLength = (socklen_t)sizeof(socketType);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &socketType, &typeLength) != 0 ||
        socketType != SOCK_STREAM) {
        return KHCallRealConnect(fd, address, length);
    }

    if (KHSocketHasExistingBinding(fd)) {
        return KHCallRealConnect(fd, address, length);
    }

    int originalStatusFlags = fcntl(fd, F_GETFL, 0);
    if (originalStatusFlags < 0) {
        return KHCallRealConnect(fd, address, length);
    }

    __atomic_fetch_add(&g_attempts, 1, __ATOMIC_RELAXED);

    KHCandidate candidates[KH_MAX_CANDIDATES];
    int count = KHCollectCandidates(candidates, KH_MAX_CANDIDATES);
    struct in_addr any;
    memset(&any, 0, sizeof(any));

    int preferred = KHGetPreferredConnectShape();
    int order[5] = {0, 1, 2, 3, 4};
    if (preferred >= 0 && preferred < 5) {
        int idx = 1;
        order[0] = preferred;
        for (int s = 0; s < 5; s++) {
            if (s != preferred) {
                order[idx++] = s;
            }
        }
    }

    for (int i = 0; i < count; i++) {
        for (int k = 0; k < 5; k++) {
            int shape = order[k];
            struct in_addr source = any;
            struct in_addr target = any;
            const char *iface = "lo0";
            switch (shape) {
                case 0: // lo0 + source + ::ffff:0.0.0.0
                    source = candidates[i].address;
                    target = any;
                    iface = "lo0";
                    break;
                case 1: // lo0 + ::ffff:<if-IP> (no source bind)
                    source = any;
                    target = candidates[i].address;
                    iface = "lo0";
                    break;
                case 2: // <if> + source + ::ffff:<if-IP>
                    source = candidates[i].address;
                    target = candidates[i].address;
                    iface = candidates[i].name;
                    break;
                case 3: // <if> + ::ffff:<if-IP> (no source bind)
                    source = any;
                    target = candidates[i].address;
                    iface = candidates[i].name;
                    break;
                default: // 4: <if> + source + ::ffff:0.0.0.0
                    source = candidates[i].address;
                    target = any;
                    iface = candidates[i].name;
                    break;
            }

            int result = KHConnectViaMapped(fd, source, target, originalStatusFlags, iface);
            if (result == 0) {
                __atomic_fetch_add(&g_successes, 1, __ATOMIC_RELAXED);
                return 0;
            }
            if (result == 1) {
                __atomic_fetch_add(&g_successes, 1, __ATOMIC_RELAXED);
                errno = EINPROGRESS;
                return -1;
            }
        }
    }

    if (count > 0) {
        __atomic_fetch_add(&g_reroute_failures, 1, __ATOMIC_RELAXED);
    }
    __atomic_fetch_add(&g_fallbacks, 1, __ATOMIC_RELAXED);
    return KHCallRealConnect(fd, address, length);
}

static void KHInstallConnectHookOnce(void) {
    // Resolve the original before rebinding. If this fails, rebind_symbols is
    // never called and every connect() stays untouched.
    KHConnectFn original = (KHConnectFn)(void *)dlsym(RTLD_DEFAULT, "connect");
    if (original == NULL) {
        g_install_result = 0;
        return;
    }
    g_real_connect = original;

    struct rebinding rebindings[] = {
        {"connect", (void *)KHConnectHook, (void **)&g_real_connect},
    };
    if (rebind_symbols(rebindings, 1) != 0) {
        g_install_result = 0;
        return;
    }
    if (g_real_connect == NULL) {
        g_real_connect = original;
    }

    __atomic_store_n(&g_hook_installed, 1, __ATOMIC_RELEASE);
    g_install_result = 1;
}

bool KHInstallConnectHook(void) {
    pthread_once(&g_install_once, KHInstallConnectHookOnce);
    return g_install_result != 0;
}

bool KHIsConnectHookInstalled(void) {
    return __atomic_load_n(&g_hook_installed, __ATOMIC_ACQUIRE) != 0;
}

void KHSetConnectHookEnabled(bool enabled) {
    __atomic_store_n(&g_hook_enabled, enabled ? 1 : 0, __ATOMIC_RELEASE);
}

bool KHIsConnectHookEnabled(void) {
    return __atomic_load_n(&g_hook_enabled, __ATOMIC_ACQUIRE) != 0;
}

void KHSetPreferredConnectShape(int shape) {
    if (shape < -1 || shape > 4) {
        shape = -1;
    }
    __atomic_store_n(&g_preferred_shape, shape, __ATOMIC_RELEASE);
}

int KHGetPreferredConnectShape(void) {
    return __atomic_load_n(&g_preferred_shape, __ATOMIC_ACQUIRE);
}

uint64_t KHHookAttemptCount(void) {
    return __atomic_load_n(&g_attempts, __ATOMIC_RELAXED);
}

uint64_t KHHookSuccessCount(void) {
    return __atomic_load_n(&g_successes, __ATOMIC_RELAXED);
}

uint64_t KHHookFallbackCount(void) {
    return __atomic_load_n(&g_fallbacks, __ATOMIC_RELAXED);
}

uint64_t KHHookRerouteFailureCount(void) {
    return __atomic_load_n(&g_reroute_failures, __ATOMIC_RELAXED);
}
