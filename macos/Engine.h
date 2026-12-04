#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, FluxScheme) {
    FluxSchemeFullPinyin,
    FluxSchemeXiaohe,
};

typedef NS_ENUM(NSInteger, FluxVendor) {
    FluxVendorDoubao,
    FluxVendorWeType,
};

typedef NS_ENUM(NSInteger, FluxSelectionResult) {
    FluxSelectionFailed,
    FluxSelectionCommitted,
    FluxSelectionRefreshed,
};

enum { FluxDefaultPageSize = 5, FluxMaximumPageSize = 9, FluxMaximumEnginePageSize = 36, FluxCompositionLimit = 64 };

@interface FluxState : NSObject
@property(nonatomic, copy) NSString *spelling;
@property(nonatomic, copy) NSString *marked;
@property(nonatomic, copy) NSString *selectedPrefix;
@property(nonatomic, copy) NSArray<NSString *> *candidates;
@property(nonatomic, copy) NSString *commit;
@property(nonatomic) BOOL hasPrevious;
@property(nonatomic) BOOL hasNext;
@property(nonatomic) BOOL awaitingCandidates;
@end

@protocol FluxEngine <NSObject>
@property(nonatomic, readonly) FluxState *state;
@property(nonatomic) NSUInteger pageSize;
- (BOOL)beginWithScheme:(FluxScheme)scheme error:(NSError **)error;
- (BOOL)typeKey:(NSString *)key;
- (BOOL)deleteBackward;
- (BOOL)movePage:(NSInteger)direction;
- (FluxSelectionResult)choose:(NSUInteger)index;
- (void)reset;
@end

NSString *FluxVendorName(FluxVendor vendor);
NSString *FluxSchemeName(FluxScheme scheme);
NSError *FluxError(NSString *message);
