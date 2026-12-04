#import "DoubaoEngine.h"

#include <dlfcn.h>

@protocol DoubaoConvertParams <NSObject>
- (void)setPrecedingText:(NSString *)text;
- (void)setSelectedSyllables:(NSArray *)syllables;
- (void)setSessionLLMEnable:(signed char)enabled;
@end

@protocol DoubaoCandidate <NSObject>
- (NSString *)word_;
- (NSString *)commitWord_;
@end

@protocol DoubaoConvertResult <NSObject>
- (NSArray<id<DoubaoCandidate>> *)candidates;
@end

@protocol DoubaoCore <NSObject>
- (signed char)setStoragePath:(NSString *)path;
- (void)launchEngine:(NSInteger)mode sysDictPath:(NSString *)sysDictPath
         userDictPath:(NSString *)userDictPath;
- (void)setPageSize:(NSInteger)size;
- (void)setKeyboardType:(NSInteger)type;
- (void)setShuangpinScheme:(NSInteger)scheme;
- (id<DoubaoConvertResult>)convert:(NSString *)pinyin :(id<DoubaoConvertParams>)parameters;
- (id<DoubaoConvertResult>)pageDown:(signed char)step;
- (id<DoubaoConvertResult>)pageUp:(signed char)step;
- (bool)hasNextPage;
- (bool)hasPrevPage;
- (NSString *)commit:(NSInteger)candidateIndex;
- (void)clearCache;
@end

// These are the native values for the exact OimeEngine build checked by vendor_cores.py.
enum {
    DoubaoMandarinEngine = 0,
    DoubaoFullKeyboard = 0,
    DoubaoDoubleKeyboard = 2,
    DoubaoXiaoheScheme = 6,
};

// Keep only the first page of the original engine's results. Text returned by
// the cache is a preview; commit always uses a candidate from the live engine.
@interface FluxDoubaoPage : NSObject
@property(nonatomic, copy) NSArray<NSString *> *labels;
@property(nonatomic, copy) NSArray<NSString *> *commitWords;
@property(nonatomic) NSTimeInterval expires;
@property(nonatomic) BOOL hasNext;
@end
@implementation FluxDoubaoPage
@end

static BOOL supportsMethods(id object, NSArray<NSString *> *selectors, NSError **error) {
    for (NSString *name in selectors) {
        if (![object respondsToSelector:NSSelectorFromString(name)]) {
            if (error) *error = FluxError([@"豆包内核缺少接口 " stringByAppendingString:name]);
            return NO;
        }
    }
    return YES;
}

@implementation FluxDoubaoEngine {
    NSString *_frameworks;
    NSString *_stateDirectory;
    id<DoubaoCore> _core;
    id<DoubaoConvertParams> _params;
    NSArray<id<DoubaoCandidate>> *_choices;
    NSArray<NSNumber *> *_choiceIndices;
    FluxState *_state;
    NSCache<NSString *, FluxDoubaoPage *> *_pages;
    FluxDoubaoPage *_preview;
    NSTimer *_previewTimer;
    FluxScheme _scheme;
    BOOL _cacheEligible;
}

@synthesize state = _state;
@synthesize pageSize = _pageSize;

- (instancetype)initWithFrameworks:(NSString *)frameworks stateDirectory:(NSString *)stateDirectory {
    if ((self = [super init])) {
        _frameworks = [frameworks copy];
        _stateDirectory = [stateDirectory copy];
        _state = [FluxState new];
        _pageSize = FluxDefaultPageSize;
        _pages = [NSCache new];
        _pages.countLimit = 1024;
        _candidateCacheEnabled = YES;
    }
    return self;
}

- (BOOL)loadWithError:(NSError **)error {
    if (_core) return YES;
    NSString *framework = [_frameworks stringByAppendingPathComponent:@"OimeEngine.framework/Versions/A"];
    NSString *library = [framework stringByAppendingPathComponent:@"OimeEngine"];
    if (![NSFileManager.defaultManager fileExistsAtPath:library]) {
        if (error) *error = FluxError(@"请先提取并安装豆包原版内核。");
        return NO;
    }
    // Keep the Objective-C image resident for the lifetime of the input method.
    if (!dlopen(library.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL)) {
        const char *description = dlerror();
        if (error) *error = FluxError(description ? [NSString stringWithUTF8String:description]
                                                  : @"无法加载豆包原版内核");
        return NO;
    }
    id<DoubaoCore> core = [NSClassFromString(@"ImeEngine") new];
    id<DoubaoConvertParams> params = [NSClassFromString(@"OimeConvertParams") new];
    if (!supportsMethods(core, @[@"setStoragePath:", @"launchEngine:sysDictPath:userDictPath:",
                                @"setPageSize:", @"setKeyboardType:", @"setShuangpinScheme:",
                                @"convert::", @"pageDown:", @"pageUp:", @"hasNextPage",
                                @"hasPrevPage", @"commit:", @"clearCache"], error) ||
        !supportsMethods(params, @[@"setPrecedingText:", @"setSelectedSyllables:",
                                  @"setSessionLLMEnable:"], error)) {
        return NO;
    }
    if (![NSFileManager.defaultManager createDirectoryAtPath:_stateDirectory
                                withIntermediateDirectories:YES
                                                 attributes:@{NSFilePosixPermissions: @0700}
                                                      error:error]) return NO;
    [core setStoragePath:_stateDirectory];
    NSString *resources = [framework stringByAppendingPathComponent:@"Resources/OimeEngineResources.bundle"];
    [core launchEngine:DoubaoMandarinEngine sysDictPath:resources userDictPath:_stateDirectory];
    [core setPageSize:(NSInteger)_pageSize];
    [params setPrecedingText:@""];
    [params setSelectedSyllables:@[]];
    [params setSessionLLMEnable:0];
    _params = params;
    _core = core;
    return YES;
}

- (BOOL)beginWithScheme:(FluxScheme)scheme error:(NSError **)error {
    if (![self loadWithError:error]) return NO;
    [self reset];
    if (_scheme != scheme) [_pages removeAllObjects];
    _scheme = scheme;
    [_core setKeyboardType:scheme == FluxSchemeXiaohe ? DoubaoDoubleKeyboard : DoubaoFullKeyboard];
    if (scheme == FluxSchemeXiaohe) [_core setShuangpinScheme:DoubaoXiaoheScheme];
    return YES;
}

- (void)adopt:(id<DoubaoConvertResult>)result {
    _state.marked = _state.spelling;
    NSMutableArray<NSString *> *labels = [NSMutableArray arrayWithCapacity:_pageSize];
    NSMutableArray<NSNumber *> *indices = [NSMutableArray arrayWithCapacity:_pageSize];
    _choices = [result candidates];
    for (NSUInteger i = 0; i < _choices.count && labels.count < _pageSize; ++i) {
        NSString *label = [_choices[i] word_];
        if (label.length) {
            [labels addObject:label];
            [indices addObject:@(i)];
        }
    }
    _choiceIndices = indices;
    _state.candidates = labels;
    _state.hasNext = [_core hasNextPage];
    _state.hasPrevious = [_core hasPrevPage];
}

- (NSString *)commitWordAtIndex:(NSUInteger)index {
    id<DoubaoCandidate> choice = _choices[[_choiceIndices[index] unsignedIntegerValue]];
    NSString *text = [choice commitWord_];
    return text.length ? text : _state.candidates[index];
}

- (FluxDoubaoPage *)convertFirstPage {
    [_previewTimer invalidate];
    _previewTimer = nil;
    _preview = nil;
    [self adopt:[_core convert:_state.spelling :_params]];
    if (!_candidateCacheEnabled || !_cacheEligible || _state.hasPrevious) return nil;
    NSMutableArray *words = [NSMutableArray arrayWithCapacity:_state.candidates.count];
    for (NSUInteger index = 0; index < _state.candidates.count; ++index) {
        [words addObject:[self commitWordAtIndex:index]];
    }
    FluxDoubaoPage *page = [FluxDoubaoPage new];
    page.labels = _state.candidates;
    page.commitWords = words;
    page.hasNext = _state.hasNext;
    page.expires = NSProcessInfo.processInfo.systemUptime + 30;
    [_pages setObject:page forKey:_state.spelling];
    return page;
}

- (void)setPageSize:(NSUInteger)pageSize {
    if (!pageSize || pageSize > FluxMaximumEnginePageSize || _pageSize == pageSize) return;
    _pageSize = pageSize;
    [_pages removeAllObjects];
    [_core setPageSize:(NSInteger)pageSize];
    if (_state.spelling.length) {
        [self convertFirstPage];
        _state.commit = @"";
    }
}

- (void)prepareVisiblePage {
    if (!_preview) return;
    FluxDoubaoPage *visible = _preview;
    FluxDoubaoPage *live = [self convertFirstPage];
    if ([visible.labels isEqualToArray:live.labels] && [visible.commitWords isEqualToArray:live.commitWords]
        && visible.hasNext == live.hasNext) return;

    // Keep what the input controller already displayed. A changed page is
    // reconciled with the selected label when the user asks to commit.
    _preview = visible;
    _state.candidates = visible.labels;
    _state.hasNext = visible.hasNext;
    _state.hasPrevious = NO;
}

- (void)showFirstPage {
    FluxDoubaoPage *page = _candidateCacheEnabled && _cacheEligible
        ? [_pages objectForKey:_state.spelling] : nil;
    if (page && page.expires > NSProcessInfo.processInfo.systemUptime) {
        _preview = page;
        _state.marked = _state.spelling;
        _state.candidates = page.labels;
        _state.hasNext = page.hasNext;
        _state.hasPrevious = NO;
        // The vendor core and its candidate state are confined to the main
        // thread. Prepare the live page after a short gap between keystrokes.
        [_previewTimer invalidate];
        __weak FluxDoubaoEngine *engine = self;
        _previewTimer = [NSTimer timerWithTimeInterval:0.008 repeats:NO block:^(__unused NSTimer *timer) {
            [engine prepareVisiblePage];
        }];
        [NSRunLoop.mainRunLoop addTimer:_previewTimer forMode:NSRunLoopCommonModes];
    } else {
        [self convertFirstPage];
    }
}

- (BOOL)typeKey:(NSString *)key {
    if (!_core || _state.spelling.length >= FluxCompositionLimit) return NO;
    _state.commit = @"";
    _state.spelling = [_state.spelling stringByAppendingString:key];
    [self showFirstPage];
    return YES;
}

- (BOOL)deleteBackward {
    if (!_state.spelling.length) return NO;
    if (_state.spelling.length == 1) {
        [self reset];
    } else {
        _state.commit = @"";
        _state.spelling = [_state.spelling substringToIndex:_state.spelling.length - 1];
        [self showFirstPage];
    }
    return YES;
}

- (BOOL)movePage:(NSInteger)direction {
    if (_preview) [self convertFirstPage];
    if (direction > 0 && _state.hasNext) {
        [self adopt:[_core pageDown:1]];
    } else if (direction < 0 && _state.hasPrevious) {
        [self adopt:[_core pageUp:1]];
    } else {
        return NO;
    }
    _state.commit = @"";
    return YES;
}

- (FluxSelectionResult)choose:(NSUInteger)index {
    if (_preview) {
        if (index >= _preview.labels.count) return FluxSelectionFailed;
        NSString *label = _preview.labels[index];
        NSString *word = _preview.commitWords[index];
        NSUInteger matches = 0;
        for (NSUInteger i = 0; i < _preview.labels.count; ++i) {
            if ([_preview.labels[i] isEqual:label] && [_preview.commitWords[i] isEqual:word]) ++matches;
        }
        [self convertFirstPage];
        _state.commit = @"";
        if (matches != 1) return FluxSelectionRefreshed;

        NSUInteger candidate = NSNotFound;
        for (NSUInteger i = 0; i < _state.candidates.count; ++i) {
            if ([_state.candidates[i] isEqual:label] && [[self commitWordAtIndex:i] isEqual:word]) {
                if (candidate != NSNotFound) return FluxSelectionRefreshed;
                candidate = i;
            }
        }
        // The original engine may have learned or removed a candidate since
        // this page was cached. Show the refreshed page for another selection.
        if (candidate == NSNotFound) return FluxSelectionRefreshed;
        index = candidate;
    }
    if (index >= _choiceIndices.count) return FluxSelectionFailed;
    NSUInteger nativeIndex = [_choiceIndices[index] unsignedIntegerValue];
    NSString *text = [self commitWordAtIndex:index];
    // A non-first selection can change the learned ranking for this spelling.
    if (index != 0 || _state.hasPrevious) [_pages removeObjectForKey:_state.spelling];
    NSString *remaining = [_core commit:(NSInteger)nativeIndex];
    if (!remaining.length) {
        [self reset];
    } else {
        _cacheEligible = NO;
        _state.spelling = remaining;
        [self convertFirstPage];
    }
    _state.commit = text;
    return FluxSelectionCommitted;
}

- (void)reset {
    [_previewTimer invalidate];
    _previewTimer = nil;
    [_core clearCache];
    _choices = nil;
    _choiceIndices = nil;
    _preview = nil;
    _cacheEligible = YES;
    _state = [FluxState new];
}
@end
