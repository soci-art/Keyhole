#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Owns the Keyhole overlay UIWindow and its view controller. All methods must
/// be called on the main queue (the public Keyhole API guarantees this).
@interface KeyholeUI : NSObject

+ (instancetype)shared;

/// Installs the overlay when a foreground UIWindowScene is available. Safe to
/// call repeatedly, including before the app has finished launching.
- (void)install;
- (void)showPanel;
- (void)hidePanel;
- (void)togglePanel;
@property (nonatomic, assign, readonly) BOOL panelVisible;

@end

NS_ASSUME_NONNULL_END
