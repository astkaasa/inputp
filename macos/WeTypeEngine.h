#import "Engine.h"

// The bridge runs the original wxime engine and speaks the WeTypeX JSON-line protocol.
@interface FluxWeTypeEngine : NSObject <FluxEngine>
@property(nonatomic, readonly, getter=isAvailable) BOOL available;
@property(nonatomic, readonly, getter=isConnected) BOOL connected;
@property(nonatomic) NSTimeInterval replyBudget;
- (instancetype)initWithBridge:(NSString *)executable;
- (instancetype)initWithBridge:(NSString *)executable arguments:(NSArray<NSString *> *)arguments;
@end

// Owns warm-up and recovery off the input thread. The live transport is handed
// back to the input thread only after state replay has caught up.
@interface FluxInteractiveWeTypeEngine : NSObject <FluxEngine>
@property(nonatomic, copy) void (^didRecover)(void);
- (instancetype)initWithFactory:(FluxWeTypeEngine *(^)(void))factory;
@end
