#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block`, turning an Objective-C exception it raises into an NSError
/// (domain `VOObjCException`, the exception's name and reason in its
/// description). AVFAudio reports some failures — a tap whose format does not
/// match the hardware's, an input node with nothing under it — by raising, not
/// by returning an error, and Swift cannot catch that: the app aborts
/// (December 7 2026, five times in three days, `installTapOnBus` each time).
/// Returns NO and sets `error` when it raised.
BOOL VOCatchException(NS_NOESCAPE void (^block)(void), NSError *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
