#import "Keyhole.h"

NS_ASSUME_NONNULL_BEGIN

/// Synchronous probe. Runs on whatever queue the caller chooses; Keyhole's
/// public API runs it on a private serial queue. Uses KHRealConnect() for all
/// attempts so an installed hook cannot change the result.
FOUNDATION_EXPORT KeyholeProbeSnapshot *KHPerformProbe(void);

NS_ASSUME_NONNULL_END
