#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Version of the Keyhole dylib.
FOUNDATION_EXPORT NSString * const KeyholeVersionString;

/// Posted on the main queue when the master switch changes. object is nil.
FOUNDATION_EXPORT NSNotificationName const KeyholeEnabledDidChangeNotification;

/// Posted on the main queue when a probe starts. object is nil.
FOUNDATION_EXPORT NSNotificationName const KeyholeProbeDidStartNotification;

/// Posted on the main queue when a probe finishes. object is the snapshot.
FOUNDATION_EXPORT NSNotificationName const KeyholeProbeDidFinishNotification;

/// Immutable result of one end-to-end lockdownd probe run.
@interface KeyholeProbeSnapshot : NSObject

/// YES once a probe has run to completion.
@property (nonatomic, assign) BOOL valid;
/// YES if at least one mapped-IPv6 attempt received com.apple.mobile.lockdown.
@property (nonatomic, assign) BOOL directReachable;
/// YES if the direct path worked over en0 (Wi-Fi).
@property (nonatomic, assign) BOOL wifiDirect;
/// YES if the direct path worked over a bridge* interface (Personal Hotspot).
@property (nonatomic, assign) BOOL hotspotBridgeDirect;
/// YES if the direct path worked over any other non-P2P interface.
@property (nonatomic, assign) BOOL otherDirect;
@property (nonatomic, assign) NSInteger nonP2PCount;
@property (nonatomic, assign) NSInteger cellularP2PCount;
@property (nonatomic, assign) NSInteger tunnelCount;
/// Human-readable candidates, for example "en0 192.168.1.5".
@property (nonatomic, copy) NSArray<NSString *> *candidates;
/// One-line upstream-compatible SUMMARY.
@property (nonatomic, copy) NSString *summary;
/// Full probe log.
@property (nonatomic, copy) NSString *log;
/// Why directReachable is NO. Empty when the probe passed.
@property (nonatomic, copy) NSString *failureReason;
@property (nonatomic, assign) NSTimeInterval timestamp;
@property (nonatomic, assign) NSTimeInterval duration;

/// "探测通过" / "探测未通过" / "尚未探测".
@property (nonatomic, copy, readonly) NSString *statusTitle;
/// Short explanation displayed under statusTitle.
@property (nonatomic, copy, readonly) NSString *statusDetail;

@end

/// Process-wide Keyhole controller. Created automatically when the dylib loads.
@interface Keyhole : NSObject

@property (class, nonatomic, readonly) Keyhole *shared;

@property (atomic, assign, readonly, getter=isEnabled) BOOL enabled;
@property (atomic, assign, readonly) BOOL hookInstalled;
@property (atomic, assign, readonly) BOOL probing;
@property (atomic, strong, readonly, nullable) KeyholeProbeSnapshot *snapshot;

/// Installs the overlay UI and, if the persisted master switch is on, the hook.
/// Idempotent; safe to call repeatedly. The master switch defaults to off.
- (void)start;

/// Master switch. Enabling installs/activates the connect hook and runs a probe;
/// disabling stops all rerouting and probing. Returns the resulting state.
/// The default is NO and is persisted in NSUserDefaults.
- (BOOL)setMasterEnabled:(BOOL)enabled;

/// Runs the lockdownd probe on a background queue. Completion runs on the main queue.
- (void)runProbeWithCompletion:(nullable void (^)(KeyholeProbeSnapshot *snapshot))completion;

- (void)showPanel;
- (void)hidePanel;
- (void)togglePanel;
@property (nonatomic, assign, readonly) BOOL panelVisible;

/// connect() calls for port 62078 that Keyhole tried to reroute.
@property (nonatomic, assign, readonly) NSUInteger rerouteAttemptCount;
/// connect() calls that succeeded through the mapped-IPv6 path.
@property (nonatomic, assign, readonly) NSUInteger rerouteSuccessCount;
/// connect() calls that fell back to the original connect() after a reroute failure.
@property (nonatomic, assign, readonly) NSUInteger rerouteFallbackCount;
/// Connect calls for which all candidates and both target shapes failed before falling back.
@property (nonatomic, assign, readonly) NSUInteger rerouteFailureCount;

@end

NS_ASSUME_NONNULL_END
