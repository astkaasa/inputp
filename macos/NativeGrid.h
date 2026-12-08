// Optional IMK UI used by the expandable macOS candidate panel.
#import <InputMethodKit/InputMethodKit.h>
#import <objc/runtime.h>

@interface IMKCandidates (FluxDisclosure)
- (void)expand;
- (void)setSortingModes:(NSArray<NSString *> *)modes;
@end

@protocol FluxGridDisclosureController <NSObject>
- (void)collapse;
@end

static inline BOOL FluxSupportsNativeGrid(void) {
    Class panel = IMKCandidates.class;
    return [panel instancesRespondToSelector:@selector(expand)] &&
        ([panel instancesRespondToSelector:NSSelectorFromString(@"isExpanded")] ||
         class_getInstanceVariable(panel, "_isExpanded") != NULL);
}

// KVC boxes scalar properties and also supports IMK versions with ivar-only properties.
static inline id FluxGridValue(id object, NSString *key) {
    @try {
        return [object valueForKey:key];
    } @catch (NSException *exception) {
        if (![exception.name isEqual:NSUndefinedKeyException]) @throw;
        return nil;
    }
}

static inline BOOL FluxGridIsExpanded(id panel) {
    return [FluxGridValue(panel, @"isExpanded") boolValue];
}

static inline BOOL FluxCollapseGrid(id<FluxGridDisclosureController> controller) {
    if (![controller respondsToSelector:@selector(collapse)]) return NO;
    [controller collapse];
    return YES;
}
