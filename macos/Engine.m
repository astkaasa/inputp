#import "Engine.h"

@implementation FluxState
- (instancetype)init {
    if ((self = [super init])) {
        _spelling = @"";
        _marked = @"";
        _selectedPrefix = @"";
        _commit = @"";
        _candidates = @[];
    }
    return self;
}
@end

NSString *FluxVendorName(FluxVendor vendor) {
    return vendor == FluxVendorWeType ? @"微信输入法" : @"豆包输入法";
}

NSString *FluxSchemeName(FluxScheme scheme) {
    return scheme == FluxSchemeXiaohe ? @"小鹤双拼" : @"全拼";
}

NSError *FluxError(NSString *message) {
    return [NSError errorWithDomain:@"com.astkaasa.inputmethod.FluxPinyin" code:1
                            userInfo:@{NSLocalizedDescriptionKey: message}];
}
