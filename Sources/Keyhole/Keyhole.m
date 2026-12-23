#import "Keyhole.h"
#import "KeyholeHook.h"
#import "KeyholeProbe.h"
#import "KeyholeUI.h"

#import <UIKit/UIKit.h>
#import <math.h>

NSString * const KeyholeVersionString = @"0.1.0";
static NSString * const KeyholeEnabledDefaultsKey = @"com.sociart.keyhole.enabled";
NSNotificationName const KeyholeEnabledDidChangeNotification = @"com.sociart.keyhole.enabled.didChange";
NSNotificationName const KeyholeProbeDidStartNotification = @"com.sociart.keyhole.probe.didStart";
NSNotificationName const KeyholeProbeDidFinishNotification = @"com.sociart.keyhole.probe.didFinish";

@implementation KeyholeProbeSnapshot

- (NSString *)statusTitle {
    if (!self.valid) {
        return @"尚未探测";
    }
    return self.directReachable ? @"探测通过" : @"探测未通过";
}

- (NSString *)statusDetail {
    if (!self.valid) {
        return @"点击“重新探测”检查当前网络能否直连 lockdownd 62078。";
    }
    if (self.directReachable) {
        return @"本机可直连 lockdownd 62078，无需 VPN。";
    }
    return self.failureReason.length > 0 ? self.failureReason : @"直连未通过。";
}

@end

typedef void (^KHProbeCompletion)(KeyholeProbeSnapshot *snapshot);

@interface Keyhole ()
@property (atomic, assign, readwrite) BOOL enabled;
@property (atomic, assign, readwrite) BOOL hookInstalled;
@property (atomic, assign, readwrite) BOOL probing;
@property (atomic, strong, readwrite, nullable) KeyholeProbeSnapshot *snapshot;
@property (nonatomic, strong) dispatch_queue_t probeQueue;
@property (nonatomic, strong) NSMutableArray *waiters;
@property (nonatomic, assign) BOOL started;
@end

@implementation Keyhole

+ (instancetype)shared {
    static Keyhole *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[Keyhole alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _probeQueue = dispatch_queue_create("com.sociart.keyhole.probe", DISPATCH_QUEUE_SERIAL);
        _waiters = [NSMutableArray array];
        _enabled = [[NSUserDefaults standardUserDefaults] boolForKey:KeyholeEnabledDefaultsKey];
        _hookInstalled = NO;
        _probing = NO;
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)start {
    @synchronized (self) {
        if (self.started) {
            return;
        }
        self.started = YES;
    }

    // Never draw UI or hook sockets in an app extension process. A sideload
    // injection normally only targets the main .app, but be defensive.
    NSString *bundlePath = [NSBundle mainBundle].bundlePath;
    if ([[bundlePath pathExtension] isEqualToString:@"appex"]) {
        return;
    }

    // Master switch is OFF by default. The hook is not even installed until
    // the user turns it on; once installed, KHSetConnectHookEnabled gates it.
    if (self.enabled) {
        BOOL installed = KHInstallConnectHook();
        self.hookInstalled = installed;
        KHSetConnectHookEnabled(installed);
        if (!installed) {
            self.enabled = NO;
            [[NSUserDefaults standardUserDefaults] setBool:NO forKey:KeyholeEnabledDefaultsKey];
        }
    } else {
        self.hookInstalled = NO;
        KHSetConnectHookEnabled(false);
    }
    NSLog(@"[Keyhole] %@ loaded, enabled=%d, connect hook installed=%d",
          KeyholeVersionString, self.enabled ? 1 : 0, self.hookInstalled ? 1 : 0);

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleDidFinishLaunching:)
                                                 name:UIApplicationDidFinishLaunchingNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleDidBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    dispatch_async(dispatch_get_main_queue(), ^{
        [[KeyholeUI shared] install];

        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (weakSelf.enabled) {
                [weakSelf runProbeWithCompletion:nil];
            }
        });
    });
}

- (void)handleDidFinishLaunching:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[KeyholeUI shared] install];
    });
}

- (BOOL)setMasterEnabled:(BOOL)enabled {
    if (enabled) {
        if (!self.hookInstalled) {
            self.hookInstalled = KHInstallConnectHook();
        }
        if (!self.hookInstalled) {
            KHSetConnectHookEnabled(false);
            if (self.enabled) {
                self.enabled = NO;
                [[NSUserDefaults standardUserDefaults] setBool:NO forKey:KeyholeEnabledDefaultsKey];
                [self postEnabledChanged];
            }
            return NO;
        }
        KHSetConnectHookEnabled(true);
        self.enabled = YES;
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:KeyholeEnabledDefaultsKey];
        [self postEnabledChanged];
        [self runProbeWithCompletion:nil];
        return YES;
    }

    KHSetConnectHookEnabled(false);
    self.enabled = NO;
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:KeyholeEnabledDefaultsKey];
    [self postEnabledChanged];
    return YES;
}

- (void)postEnabledChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:KeyholeEnabledDidChangeNotification
                                                            object:nil];
    });
}

- (void)handleDidBecomeActive:(NSNotification *)notification {
    if (!self.enabled) {
        return;
    }
    KeyholeProbeSnapshot *snapshot = self.snapshot;
    NSTimeInterval age = snapshot == nil
        ? INFINITY
        : [NSDate date].timeIntervalSince1970 - snapshot.timestamp;
    if (age > 5.0) {
        [self runProbeWithCompletion:nil];
    }
}

- (void)runProbeWithCompletion:(KHProbeCompletion _Nullable)completion {
    if (!self.enabled) {
        return;
    }
    BOOL shouldStart = NO;
    @synchronized (self) {
        if (completion != nil) {
            [self.waiters addObject:[completion copy]];
        }
        if (!self.probing) {
            self.probing = YES;
            shouldStart = YES;
        }
    }
    if (!shouldStart) {
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:KeyholeProbeDidStartNotification
                                                            object:nil];
    });

    dispatch_async(self.probeQueue, ^{
        KeyholeProbeSnapshot *snapshot = KHPerformProbe();

        NSArray *waiters = nil;
        @synchronized (self) {
            self.snapshot = snapshot;
            self.probing = NO;
            waiters = [self.waiters copy];
            [self.waiters removeAllObjects];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            for (KHProbeCompletion block in waiters) {
                block(snapshot);
            }
            [[NSNotificationCenter defaultCenter]
                postNotificationName:KeyholeProbeDidFinishNotification
                              object:snapshot];
        });
    });
}

- (void)showPanel {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[KeyholeUI shared] showPanel];
    });
}

- (void)hidePanel {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[KeyholeUI shared] hidePanel];
    });
}

- (void)togglePanel {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[KeyholeUI shared] togglePanel];
    });
}

- (BOOL)panelVisible {
    if (![NSThread isMainThread]) {
        __block BOOL visible = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            visible = [KeyholeUI shared].panelVisible;
        });
        return visible;
    }
    return [KeyholeUI shared].panelVisible;
}

- (NSUInteger)rerouteAttemptCount {
    return (NSUInteger)KHHookAttemptCount();
}

- (NSUInteger)rerouteSuccessCount {
    return (NSUInteger)KHHookSuccessCount();
}

- (NSUInteger)rerouteFallbackCount {
    return (NSUInteger)KHHookFallbackCount();
}

- (NSUInteger)rerouteFailureCount {
    return (NSUInteger)KHHookRerouteFailureCount();
}

@end

__attribute__((constructor))
static void KeyholeLoad(void) {
    @autoreleasepool {
        [[Keyhole shared] start];
    }
}
