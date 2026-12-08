#import "VOCatchException.h"

BOOL VOCatchException(NS_NOESCAPE void (^block)(void), NSError *_Nullable *_Nullable error) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) {
            NSString *description = [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: @"(no reason)"];
            *error = [NSError errorWithDomain:@"VOObjCException" code:1 userInfo:@{NSLocalizedDescriptionKey: description}];
        }
        return NO;
    }
}
