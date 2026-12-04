#import "Engine.h"

@interface FluxDoubaoEngine : NSObject <FluxEngine>
@property(nonatomic) BOOL candidateCacheEnabled;
- (instancetype)initWithFrameworks:(NSString *)frameworks stateDirectory:(NSString *)stateDirectory;
@end
