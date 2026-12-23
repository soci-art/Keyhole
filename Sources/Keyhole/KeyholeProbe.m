#import "Keyhole.h"
#import "KeyholeHook.h"
#import "KeyholeProbe.h"

#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <limits.h>
#import <net/if.h>
#import <netinet/in.h>
#import <poll.h>
#import <stdarg.h>
#import <string.h>
#import <time.h>
#import <sys/socket.h>
#import <unistd.h>

static const uint16_t KHProbeLockdownPort = 62078;
static NSString * const KHProbeLockdownMarker = @"com.apple.mobile.lockdown";

typedef NS_ENUM(NSInteger, KHProbeSocketKind) {
    KHProbeSocketKindIPv4,
    KHProbeSocketKindIPv6Mapped,
    KHProbeSocketKindIPv6,
};

@interface KHProbeInterface : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *ip;
@property (nonatomic, copy) NSString *netmask;
@property (nonatomic, assign) uint32_t flags;
@property (nonatomic, assign, readonly) BOOL isUp;
@property (nonatomic, assign, readonly) BOOL isLoopback;
@property (nonatomic, assign, readonly) BOOL isPointToPoint;
@property (nonatomic, assign, readonly) BOOL isCellular;
@property (nonatomic, assign, readonly) BOOL isTunnel;
@property (nonatomic, assign, readonly) BOOL isHotspotBridge;
@property (nonatomic, copy, readonly) NSString *roleTag;
@property (nonatomic, copy, readonly) NSString *nameAndIP;
@end

@implementation KHProbeInterface
- (BOOL)isUp { return (self.flags & (uint32_t)IFF_UP) != 0; }
- (BOOL)isLoopback { return (self.flags & (uint32_t)IFF_LOOPBACK) != 0; }
- (BOOL)isPointToPoint { return (self.flags & (uint32_t)IFF_POINTOPOINT) != 0; }
- (BOOL)isCellular { return [self.name hasPrefix:@"pdp"]; }
- (BOOL)isTunnel {
    return [self.name hasPrefix:@"utun"] || [self.name hasPrefix:@"ipsec"];
}
- (BOOL)isHotspotBridge { return [self.name hasPrefix:@"bridge"]; }
- (NSString *)roleTag {
    if ([self.name isEqualToString:@"en0"]) return @"wifi";
    if (self.isHotspotBridge) return @"hotspot-bridge";
    if (self.isCellular) return @"cellular";
    if (self.isTunnel) return @"tunnel";
    if (self.isLoopback) return @"loopback";
    return @"other";
}
- (NSString *)nameAndIP {
    return [NSString stringWithFormat:@"%@ %@", self.name, self.ip];
}
@end

static NSString *KHProbeFlagDescription(uint32_t flags) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    if (flags & (uint32_t)IFF_UP) [names addObject:@"UP"];
    if (flags & (uint32_t)IFF_RUNNING) [names addObject:@"RUNNING"];
    if (flags & (uint32_t)IFF_LOOPBACK) [names addObject:@"LOOPBACK"];
    if (flags & (uint32_t)IFF_POINTOPOINT) [names addObject:@"POINTOPOINT"];
    if (flags & (uint32_t)IFF_BROADCAST) [names addObject:@"BROADCAST"];
    if (flags & (uint32_t)IFF_MULTICAST) [names addObject:@"MULTICAST"];
    return [names componentsJoinedByString:@"|"];
}

static NSArray<KHProbeInterface *> *KHProbeReadInterfaces(void) {
    NSMutableArray<KHProbeInterface *> *result = [NSMutableArray array];
    struct ifaddrs *head = NULL;
    if (getifaddrs(&head) != 0 || head == NULL) {
        return result;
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

        struct sockaddr_in sin;
        memset(&sin, 0, sizeof(sin));
        memcpy(&sin, ifa->ifa_addr, sizeof(sin));

        char text[INET_ADDRSTRLEN];
        if (inet_ntop(AF_INET, &sin.sin_addr, text, sizeof(text)) == NULL) {
            continue;
        }

        NSString *mask = @"-";
        if (ifa->ifa_netmask != NULL &&
            (size_t)ifa->ifa_netmask->sa_len >= sizeof(struct sockaddr_in)) {
            struct sockaddr_in maskSin;
            memset(&maskSin, 0, sizeof(maskSin));
            memcpy(&maskSin, ifa->ifa_netmask, sizeof(maskSin));
            char maskText[INET_ADDRSTRLEN];
            if (inet_ntop(AF_INET, &maskSin.sin_addr, maskText, sizeof(maskText)) != NULL) {
                mask = [NSString stringWithUTF8String:maskText] ?: @"-";
            }
        }

        KHProbeInterface *item = [[KHProbeInterface alloc] init];
        item.name = [NSString stringWithUTF8String:ifa->ifa_name] ?: @"?";
        item.ip = [NSString stringWithUTF8String:text] ?: @"?";
        item.netmask = mask;
        item.flags = ifa->ifa_flags;
        [result addObject:item];
    }

    freeifaddrs(head);
    return result;
}

static int64_t KHProbeNowMs(void) {
    return (int64_t)([NSProcessInfo processInfo].systemUptime * 1000.0);
}

static NSString *KHProbeEndpointName(int fd, BOOL peer) {
    struct sockaddr_storage storage;
    memset(&storage, 0, sizeof(storage));
    socklen_t length = (socklen_t)sizeof(storage);
    int rc = peer ? getpeername(fd, (struct sockaddr *)&storage, &length)
                  : getsockname(fd, (struct sockaddr *)&storage, &length);
    if (rc != 0) {
        return @"?";
    }

    if (storage.ss_family == AF_INET) {
        struct sockaddr_in sin;
        memset(&sin, 0, sizeof(sin));
        memcpy(&sin, &storage, sizeof(sin));
        char text[INET_ADDRSTRLEN];
        if (inet_ntop(AF_INET, &sin.sin_addr, text, sizeof(text)) == NULL) {
            return @"?";
        }
        return [NSString stringWithFormat:@"%s:%u", text, (unsigned)ntohs(sin.sin_port)];
    }

    if (storage.ss_family == AF_INET6) {
        struct sockaddr_in6 sin6;
        memset(&sin6, 0, sizeof(sin6));
        memcpy(&sin6, &storage, sizeof(sin6));
        char text[INET6_ADDRSTRLEN];
        if (inet_ntop(AF_INET6, &sin6.sin6_addr, text, sizeof(text)) == NULL) {
            return @"?";
        }
        return [NSString stringWithFormat:@"[%s]:%u", text, (unsigned)ntohs(sin6.sin6_port)];
    }

    return @"?";
}

static void KHProbeLog(NSMutableString *log, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    [log appendString:line];
    [log appendString:@"\n"];
}

static BOOL KHProbeSendAll(int fd, NSData *data, int64_t deadline) {
    if (data.length == 0) {
        return YES;
    }
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger offset = 0;
    while (offset < data.length) {
        ssize_t written = send(fd, bytes + offset, data.length - offset, 0);
        if (written > 0) {
            offset += (NSUInteger)written;
            continue;
        }
        if (written < 0 && errno == EINTR) {
            continue;
        }
        if (written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int64_t remaining = deadline - KHProbeNowMs();
            if (remaining <= 0) {
                errno = ETIMEDOUT;
                return NO;
            }
            struct pollfd descriptor;
            descriptor.fd = fd;
            descriptor.events = POLLOUT;
            descriptor.revents = 0;
            int polled = poll(&descriptor, 1, (int)MIN(remaining, (int64_t)INT_MAX));
            if (polled <= 0) {
                if (polled == 0) {
                    errno = ETIMEDOUT;
                }
                return NO;
            }
            continue;
        }
        return NO;
    }
    return YES;
}

static NSData *KHProbeQueryTypeFrame(void) {
    NSString *xml = @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        @"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        @"\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
        @"<plist version=\"1.0\"><dict><key>Request</key>"
        @"<string>QueryType</string></dict></plist>";
    NSData *body = [xml dataUsingEncoding:NSUTF8StringEncoding];
    uint32_t length = htonl((uint32_t)body.length);
    NSMutableData *frame = [NSMutableData dataWithBytes:&length length:sizeof(length)];
    [frame appendData:body];
    return frame;
}

/// Mirrors ldprobe's attempt(): mapped-IPv6 destination, IPV6_BOUND_IF=lo0,
/// source bound to a non-P2P IPv4 interface, lockdownd QueryType frame.
/// Uses KHRealConnect() so an installed hook cannot affect probe results.
static BOOL KHProbeAttempt(
    NSMutableString *log,
    NSString *label,
    NSString *destination,
    uint16_t port,
    KHProbeSocketKind kind,
    NSString * _Nullable sourceBind,
    NSString * _Nullable bindInterface,
    NSData *payload,
    NSString *expect,
    int connectTimeoutMs,
    int readTimeoutMs
) {
    int family = (kind == KHProbeSocketKindIPv4) ? AF_INET : AF_INET6;
    int fd = socket(family, SOCK_STREAM, 0);
    if (fd < 0) {
        KHProbeLog(log, @"TEST %@ | socket errno=%d", label, errno);
        return NO;
    }

    BOOL ok = NO;
    do {
        int noSigPipe = 1;
        (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));

        if (family == AF_INET6) {
            int v6Only = (kind == KHProbeSocketKindIPv6) ? 1 : 0;
            // Upstream ignores the return value here; a missing option must not
            // abort the mapped probe.
            (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, sizeof(v6Only));
        }

        if (bindInterface.length > 0) {
            unsigned int index = if_nametoindex(bindInterface.UTF8String);
            if (index == 0) {
                KHProbeLog(log, @"TEST %@ | %@ index missing", label, bindInterface);
                break;
            }
            if (setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &index, sizeof(index)) != 0) {
                KHProbeLog(log, @"TEST %@ | IPV6_BOUND_IF(%@) errno=%d", label, bindInterface, errno);
                break;
            }
        }

        if (sourceBind.length > 0) {
            int bindRC = -1;
            if (kind == KHProbeSocketKindIPv4) {
                struct sockaddr_in source;
                memset(&source, 0, sizeof(source));
                source.sin_len = (uint8_t)sizeof(source);
                source.sin_family = AF_INET;
                if (inet_pton(AF_INET, sourceBind.UTF8String, &source.sin_addr) == 1) {
                    bindRC = bind(fd, (const struct sockaddr *)&source, sizeof(source));
                }
            } else {
                struct sockaddr_in6 source;
                memset(&source, 0, sizeof(source));
                source.sin6_len = (uint8_t)sizeof(source);
                source.sin6_family = AF_INET6;
                NSString *text = (kind == KHProbeSocketKindIPv6Mapped)
                    ? [@"::ffff:" stringByAppendingString:sourceBind]
                    : sourceBind;
                if (inet_pton(AF_INET6, text.UTF8String, &source.sin6_addr) == 1) {
                    bindRC = bind(fd, (const struct sockaddr *)&source, sizeof(source));
                }
            }
            if (bindRC != 0) {
                KHProbeLog(log, @"TEST %@ | srcbind errno=%d", label, errno);
                break;
            }
        }

        int flags = fcntl(fd, F_GETFL, 0);
        if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) {
            KHProbeLog(log, @"TEST %@ | fcntl errno=%d", label, errno);
            break;
        }

        int connectRC = -1;
        if (kind == KHProbeSocketKindIPv4) {
            struct sockaddr_in address;
            memset(&address, 0, sizeof(address));
            address.sin_len = (uint8_t)sizeof(address);
            address.sin_family = AF_INET;
            address.sin_port = htons(port);
            if (inet_pton(AF_INET, destination.UTF8String, &address.sin_addr) != 1) {
                KHProbeLog(log, @"TEST %@ | bad destination", label);
                break;
            }
            connectRC = KHRealConnect(fd, (const struct sockaddr *)&address, sizeof(address));
        } else {
            struct sockaddr_in6 address;
            memset(&address, 0, sizeof(address));
            address.sin6_len = (uint8_t)sizeof(address);
            address.sin6_family = AF_INET6;
            address.sin6_port = htons(port);
            if (inet_pton(AF_INET6, destination.UTF8String, &address.sin6_addr) != 1) {
                KHProbeLog(log, @"TEST %@ | bad destination", label);
                break;
            }
            connectRC = KHRealConnect(fd, (const struct sockaddr *)&address, sizeof(address));
        }

        if (connectRC != 0) {
            int connectError = errno;
            if (connectError != EINPROGRESS && connectError != EWOULDBLOCK) {
                KHProbeLog(log, @"TEST %@ | connect errno=%d", label, connectError);
                break;
            }
            struct pollfd descriptor;
            descriptor.fd = fd;
            descriptor.events = POLLOUT;
            descriptor.revents = 0;
            int polled;
            do {
                polled = poll(&descriptor, 1, connectTimeoutMs);
            } while (polled < 0 && errno == EINTR);
            if (polled == 0) {
                KHProbeLog(log, @"TEST %@ | connect timeout", label);
                break;
            }
            if (polled < 0) {
                KHProbeLog(log, @"TEST %@ | connect poll errno=%d", label, errno);
                break;
            }
            int socketError = 0;
            socklen_t errorLength = (socklen_t)sizeof(socketError);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) != 0 ||
                socketError != 0) {
                KHProbeLog(log, @"TEST %@ | connect SO_ERROR=%d", label, socketError);
                break;
            }
        }

        NSString *localName = KHProbeEndpointName(fd, NO);
        NSString *peerName = KHProbeEndpointName(fd, YES);
        int64_t deadline = KHProbeNowMs() + MAX(1, readTimeoutMs);

        if (!KHProbeSendAll(fd, payload, deadline)) {
            KHProbeLog(log, @"TEST %@ | connected local=%@ peer=%@ send errno=%d",
                       label, localName, peerName, errno);
            break;
        }

        NSMutableData *collected = [NSMutableData data];
        NSData *expectData = [expect dataUsingEncoding:NSUTF8StringEncoding];
        uint8_t chunk[2048];
        BOOL matched = NO;
        NSString *reason = @"timeout";
        NSData *responseBody = nil;

        while (YES) {
            // lockdownd frames every reply as 4-byte big-endian length + body.
            // Only inspect a complete frame, matching upstream recvResponse.
            if (collected.length >= 4) {
                uint32_t bigEndianLength = 0;
                memcpy(&bigEndianLength, collected.bytes, sizeof(bigEndianLength));
                uint32_t bodyLength = ntohl(bigEndianLength);
                if (bodyLength > 65536) {
                    reason = [NSString stringWithFormat:@"bad frame length %u", bodyLength];
                    break;
                }
                NSUInteger totalLength = 4 + (NSUInteger)bodyLength;
                if (collected.length >= totalLength) {
                    responseBody = [collected subdataWithRange:NSMakeRange(4, bodyLength)];
                    if (expectData.length == 0) {
                        matched = YES;
                        reason = @"matched";
                    } else {
                        NSRange found = [responseBody rangeOfData:expectData
                                                         options:0
                                                           range:NSMakeRange(0, responseBody.length)];
                        matched = found.location != NSNotFound;
                        reason = matched ? @"matched" : @"no marker";
                    }
                    break;
                }
            }
            if (collected.length >= 131072) {
                reason = @"limit";
                break;
            }
            int64_t remaining = deadline - KHProbeNowMs();
            if (remaining <= 0) {
                reason = @"timeout";
                break;
            }
            struct pollfd descriptor;
            descriptor.fd = fd;
            descriptor.events = POLLIN;
            descriptor.revents = 0;
            int polled = poll(&descriptor, 1, (int)MIN(remaining, (int64_t)INT_MAX));
            if (polled == 0) {
                reason = @"timeout";
                break;
            }
            if (polled < 0) {
                if (errno == EINTR) {
                    continue;
                }
                reason = [NSString stringWithFormat:@"poll errno=%d", errno];
                break;
            }
            ssize_t count = recv(fd, chunk, sizeof(chunk), 0);
            if (count > 0) {
                [collected appendBytes:chunk length:(NSUInteger)count];
                continue;
            }
            if (count == 0) {
                reason = @"peer closed";
                break;
            }
            if (errno == EINTR) {
                continue;
            }
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                continue;
            }
            reason = [NSString stringWithFormat:@"recv errno=%d", errno];
            break;
        }

        NSData *body = responseBody ?: collected;
        NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] ?: @"";
        text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        text = [text stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
        if (text.length > 120) {
            text = [text substringToIndex:120];
        }

        KHProbeLog(log, @"TEST %@ | connected local=%@ peer=%@ recv=%lu expect=%@ text=%@",
                   label, localName, peerName, (unsigned long)collected.length,
                   matched ? @"YES" : [NSString stringWithFormat:@"NO(%@)", reason],
                   text);
        ok = matched;
    } while (0);

    close(fd);
    return ok;
}

static void KHProbeWriteLog(NSString *log) {
    NSFileManager *manager = [NSFileManager defaultManager];
    NSArray<NSURL *> *urls = [manager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask];
    NSURL *directory = [urls.firstObject URLByAppendingPathComponent:@"Keyhole" isDirectory:YES];
    if (directory == nil) {
        return;
    }
    [manager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *fileURL = [directory URLByAppendingPathComponent:@"last-probe.txt"];
    [log writeToURL:fileURL atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

KeyholeProbeSnapshot *KHPerformProbe(void) {
    NSTimeInterval startedAt = [NSDate timeIntervalSinceReferenceDate];
    NSMutableString *log = [NSMutableString string];
    KHProbeLog(log, @"== Keyhole %@ ==", KeyholeVersionString);
    KHProbeLog(log, @"time=%ld ios=%@", (long)time(NULL), UIDevice.currentDevice.systemVersion);

    NSArray<KHProbeInterface *> *all = KHProbeReadInterfaces();
    KHProbeLog(log, @"--- interfaces ---");
    for (KHProbeInterface *item in all) {
        KHProbeLog(log, @"IF4 %@ [%@] %@ mask=%@ flags=%@",
                   item.name, item.roleTag, item.ip, item.netmask,
                   KHProbeFlagDescription(item.flags));
    }

    NSMutableArray<KHProbeInterface *> *nonP2P = [NSMutableArray array];
    NSMutableArray<KHProbeInterface *> *cellularP2P = [NSMutableArray array];
    NSMutableArray<KHProbeInterface *> *tunnels = [NSMutableArray array];

    for (KHProbeInterface *item in all) {
        if (item.isLoopback || [item.ip hasPrefix:@"127."]) {
            continue;
        }
        if (item.isCellular) {
            [cellularP2P addObject:item];
        } else if (item.isTunnel) {
            [tunnels addObject:item];
        } else if (!item.isPointToPoint) {
            [nonP2P addObject:item];
        }
    }

    [nonP2P sortUsingComparator:^NSComparisonResult(KHProbeInterface *a, KHProbeInterface *b) {
        if (a.isUp != b.isUp) {
            return a.isUp ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a.name compare:b.name];
    }];

    NSMutableArray<NSString *> *candidateNames = [NSMutableArray array];
    for (KHProbeInterface *item in nonP2P) {
        [candidateNames addObject:item.nameAndIP];
    }

    NSString *nonP2PText = candidateNames.count > 0
        ? [candidateNames componentsJoinedByString:@", "] : @"(none)";
    KHProbeLog(log, @"non-P2P IPv4 candidates: %@", nonP2PText);
    KHProbeLog(log, @"cellular P2P IPv4 candidates: %ld", (long)cellularP2P.count);
    KHProbeLog(log, @"tunnel IPv4 interfaces (out of no-VPN scope): %ld", (long)tunnels.count);

    NSData *frame = KHProbeQueryTypeFrame();
    BOOL directReachable = NO;
    BOOL wifiDirect = NO;
    BOOL hotspotBridgeDirect = NO;
    BOOL otherDirect = NO;

    KHProbeLog(log, @"--- lockdownd port 62078 tests ---");
    NSUInteger triedCount = MIN(nonP2P.count, (NSUInteger)3);
    int preferredShape = -1;
    for (NSUInteger i = 0; i < triedCount; i++) {
        KHProbeInterface *item = nonP2P[i];
        NSString *target = [@"::ffff:" stringByAppendingString:item.ip];

        // Shape 0 (upstream hitZero): lo0 + source + ::ffff:0.0.0.0
        NSString *zeroLoLabel = [NSString stringWithFormat:@"LD map 0.0.0.0 <- src %@ lo0", item.name];
        BOOL hitZeroLo = KHProbeAttempt(
            log, zeroLoLabel, @"::ffff:0.0.0.0",
            KHProbeLockdownPort, KHProbeSocketKindIPv6Mapped, item.ip, @"lo0",
            frame, KHProbeLockdownMarker, 600, 900);
        if (hitZeroLo && preferredShape < 0) preferredShape = 0;

        // Shape 1 (upstream hitTarget): lo0 + ::ffff:<if-IP>
        NSString *targetLoLabel = [NSString stringWithFormat:@"LD map %@IP <- no src lo0", item.name];
        BOOL hitTargetLo = KHProbeAttempt(
            log, targetLoLabel, target,
            KHProbeLockdownPort, KHProbeSocketKindIPv6Mapped, nil, @"lo0",
            frame, KHProbeLockdownMarker, 600, 900);
        if (hitTargetLo && preferredShape < 0) preferredShape = 1;

        // Shape 2: bound to <if> + source + destination <if-IP>
        NSString *ifSourceDestLabel = [NSString stringWithFormat:@"LD map %@IP <- src %@ %@", item.name, item.name, item.name];
        BOOL hitIfSourceDest = KHProbeAttempt(
            log, ifSourceDestLabel, target,
            KHProbeLockdownPort, KHProbeSocketKindIPv6Mapped, item.ip, item.name,
            frame, KHProbeLockdownMarker, 600, 900);
        if (hitIfSourceDest && preferredShape < 0) preferredShape = 2;

        // Shape 3: bound to <if> + destination <if-IP>, no source bind
        NSString *ifDestLabel = [NSString stringWithFormat:@"LD map %@IP <- no src %@", item.name, item.name];
        BOOL hitIfDest = KHProbeAttempt(
            log, ifDestLabel, target,
            KHProbeLockdownPort, KHProbeSocketKindIPv6Mapped, nil, item.name,
            frame, KHProbeLockdownMarker, 600, 900);
        if (hitIfDest && preferredShape < 0) preferredShape = 3;

        // Shape 4: bound to <if> + source + ::ffff:0.0.0.0
        NSString *ifSourceAnyLabel = [NSString stringWithFormat:@"LD map 0.0.0.0 <- src %@ %@", item.name, item.name];
        BOOL hitIfSourceAny = KHProbeAttempt(
            log, ifSourceAnyLabel, @"::ffff:0.0.0.0",
            KHProbeLockdownPort, KHProbeSocketKindIPv6Mapped, item.ip, item.name,
            frame, KHProbeLockdownMarker, 600, 900);
        if (hitIfSourceAny && preferredShape < 0) preferredShape = 4;

        if (hitZeroLo || hitTargetLo || hitIfSourceDest || hitIfDest || hitIfSourceAny) {
            directReachable = YES;
            if ([item.name isEqualToString:@"en0"]) {
                wifiDirect = YES;
            } else if (item.isHotspotBridge) {
                hotspotBridgeDirect = YES;
            } else {
                otherDirect = YES;
            }
        }
    }
    KHSetPreferredConnectShape(preferredShape);

    KHProbeAttempt(
        log, @"LD map 0.0.0.0 <- no src lo0 (loopback source)", @"::ffff:0.0.0.0",
        KHProbeLockdownPort, KHProbeSocketKindIPv6Mapped, nil, @"lo0",
        frame, KHProbeLockdownMarker, 600, 700);

    KHProbeLog(log, @"--- sandbox port 62078 negative control (uses unhooked connect) ---");
    KHProbeAttempt(
        log, @"LD v4 127.0.0.1 <- no src (sandbox)", @"127.0.0.1",
        KHProbeLockdownPort, KHProbeSocketKindIPv4, nil, nil,
        frame, KHProbeLockdownMarker, 500, 500);

    NSString *summary = [NSString stringWithFormat:
        @"SUMMARY directReachable=%@ wifiDirect=%@ hotspotBridgeDirect=%@ otherDirect=%@ nonP2P=%lu cellularP2P=%lu tunnels=%lu",
        directReachable ? @"true" : @"false",
        wifiDirect ? @"true" : @"false",
        hotspotBridgeDirect ? @"true" : @"false",
        otherDirect ? @"true" : @"false",
        (unsigned long)nonP2P.count,
        (unsigned long)cellularP2P.count,
        (unsigned long)tunnels.count];
    KHProbeLog(log, @"%@", summary);
    KHProbeLog(log, @"=== DONE ===");

    KeyholeProbeSnapshot *snapshot = [[KeyholeProbeSnapshot alloc] init];
    snapshot.valid = YES;
    snapshot.directReachable = directReachable;
    snapshot.wifiDirect = wifiDirect;
    snapshot.hotspotBridgeDirect = hotspotBridgeDirect;
    snapshot.otherDirect = otherDirect;
    snapshot.nonP2PCount = (NSInteger)nonP2P.count;
    snapshot.cellularP2PCount = (NSInteger)cellularP2P.count;
    snapshot.tunnelCount = (NSInteger)tunnels.count;
    snapshot.candidates = candidateNames;
    snapshot.summary = summary;
    snapshot.log = log;
    snapshot.timestamp = [NSDate date].timeIntervalSince1970;
    snapshot.duration = [NSDate timeIntervalSinceReferenceDate] - startedAt;

    if (directReachable) {
        snapshot.failureReason = @"";
    } else if (nonP2P.count == 0) {
        if (cellularP2P.count > 0) {
            snapshot.failureReason = @"当前是纯蜂窝网络：pdp_ip 为点对点接口，无法本地回环。打开个人热点后可重试。";
        } else if (tunnels.count > 0) {
            snapshot.failureReason = @"只发现隧道接口；Keyhole 的无 VPN 路径不可用。关闭 VPN 后重试。";
        } else {
            snapshot.failureReason = @"没有可用的 Wi-Fi / 个人热点 IPv4 地址。";
        }
    } else {
        snapshot.failureReason = @"发现候选接口，但 62078 直连未返回 lockdownd 标识；请确认系统版本与本地网络权限。";
    }

    KHProbeWriteLog(log);
    return snapshot;
}
