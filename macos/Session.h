#import "Engine.h"

typedef NS_ENUM(NSInteger, FluxKey) {
    FluxKeyCharacter,
    FluxKeyBackspace,
    FluxKeyEscape,
    FluxKeySpace,
    FluxKeyReturn,
    FluxKeyLeft,
    FluxKeyRight,
    FluxKeyPreviousPage,
    FluxKeyNextPage,
};

@interface FluxSession : NSObject
@property(nonatomic, readonly) FluxState *state;
@property(nonatomic, readonly) NSUInteger highlight;
@property(nonatomic, readonly) BOOL english;
@property(nonatomic) BOOL chinesePunctuation;
@property(nonatomic, copy, readonly) NSString *insertion;
- (instancetype)initWithEngine:(id<FluxEngine>)engine;
- (BOOL)handleKey:(FluxKey)key character:(NSString *)character;
- (BOOL)highlightCandidate:(NSUInteger)index;
- (FluxSelectionResult)choose:(NSUInteger)index;
- (void)setPageSize:(NSUInteger)pageSize;
- (void)didSyncInsertion;
- (void)engineDidUpdate;
- (void)toggleEnglish;
- (void)finish;
- (void)cancel;
@end
