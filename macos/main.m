#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <InputMethodKit/InputMethodKit.h>
#import <os/signpost.h>

#import "DoubaoEngine.h"
#import "Session.h"
#import "NativeGrid.h"
#import "ShiftTap.h"
#import "Update.h"
#import "WeTypeEngine.h"

#include <math.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>

static NSString *const VendorKey = @"Vendor";
static NSString *const SchemeKey = @"Scheme";
static NSString *const CandidateCountKey = @"CandidateCount";
static NSString *const ChinesePunctuationKey = @"ChinesePunctuation";
static NSString *const VerticalCandidatesKey = @"VerticalCandidates";
static NSString *const SourceID = @"com.astkaasa.inputmethod.FluxPinyin";
static NSRange implicitRange(void) { return NSMakeRange(NSNotFound, NSNotFound); }

static NSString *selectedInputSourceID(void) {
    TISInputSourceRef source = TISCopyCurrentKeyboardInputSource();
    if (!source) return nil;
    NSString *identifier = (__bridge NSString *)TISGetInputSourceProperty(source, kTISPropertyInputSourceID);
    CFRelease(source);
    return identifier;
}

static NSString *inputClientBundleID(id<IMKTextInput> client) {
    return [(id)client respondsToSelector:@selector(bundleIdentifier)] ? [client bundleIdentifier] : nil;
}

@class FluxInputController;
static __weak FluxInputController *activeController;
static FluxDoubaoEngine *doubao;
static FluxInteractiveWeTypeEngine *wetype;
static BOOL englishMode;

static const NSSize modeHintSize = {28, 23};

static NSRect modeHintFrame(NSRect caret, NSRect screen) {
    const CGFloat gap = 5;
    CGFloat x = MAX(NSMinX(screen), MIN(NSMinX(caret) + gap, NSMaxX(screen) - modeHintSize.width));
    CGFloat y = NSMinY(caret) - modeHintSize.height - gap;
    if (y < NSMinY(screen)) y = NSMaxY(caret) + gap;
    y = MAX(NSMinY(screen), MIN(y, NSMaxY(screen) - modeHintSize.height));
    return NSMakeRect(round(x), round(y), modeHintSize.width, modeHintSize.height);
}

@interface FluxModeHint : NSPanel
- (void)showEnglish:(BOOL)english atFrame:(NSRect)frame;
- (void)dismiss;
@end

@implementation FluxModeHint {
    NSTextField *_label;
    NSTimer *_dismissTimer;
}

- (instancetype)init {
    self = [super initWithContentRect:(NSRect){NSZeroPoint, modeHintSize}
                           styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                             backing:NSBackingStoreBuffered defer:YES];
    if (self) {
        self.opaque = NO;
        self.backgroundColor = NSColor.clearColor;
        self.hasShadow = YES;
        self.hidesOnDeactivate = NO;
        self.ignoresMouseEvents = YES;
        self.animationBehavior = NSWindowAnimationBehaviorNone;
        self.level = NSPopUpMenuWindowLevel;
        self.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace |
                                  NSWindowCollectionBehaviorFullScreenAuxiliary |
                                  NSWindowCollectionBehaviorIgnoresCycle;
        NSBox *box = [[NSBox alloc] initWithFrame:self.contentView.bounds];
        box.boxType = NSBoxCustom;
        box.titlePosition = NSNoTitle;
        box.borderWidth = 1;
        box.borderColor = NSColor.separatorColor;
        box.fillColor = NSColor.windowBackgroundColor;
        box.cornerRadius = 5;
        box.contentViewMargins = NSZeroSize;
        self.contentView = box;

        _label = [NSTextField labelWithString:@""];
        _label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        _label.translatesAutoresizingMaskIntoConstraints = NO;
        NSView *surface = box.contentView;
        [surface addSubview:_label];
        [NSLayoutConstraint activateConstraints:@[
            [_label.centerXAnchor constraintEqualToAnchor:surface.centerXAnchor],
            [_label.centerYAnchor constraintEqualToAnchor:surface.centerYAnchor],
        ]];
    }
    return self;
}

- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }

- (void)showEnglish:(BOOL)english atFrame:(NSRect)frame {
    [_dismissTimer invalidate];
    _label.stringValue = english ? @"英" : @"中";
    [self setFrame:frame display:NO];
    [self orderFrontRegardless];
    __weak FluxModeHint *hint = self;
    _dismissTimer = [NSTimer timerWithTimeInterval:0.65 repeats:NO block:^(__unused NSTimer *timer) {
        [hint dismiss];
    }];
    [NSRunLoop.mainRunLoop addTimer:_dismissTimer forMode:NSRunLoopCommonModes];
}

- (void)dismiss {
    if (!_dismissTimer) return;
    [_dismissTimer invalidate];
    _dismissTimer = nil;
    [self orderOut:nil];
}
@end

static FluxModeHint *modeHint;

static FluxVendor preferredVendor(void) {
    return [NSUserDefaults.standardUserDefaults integerForKey:VendorKey] == FluxVendorWeType
         ? FluxVendorWeType : FluxVendorDoubao;
}

static FluxScheme preferredScheme(void) {
    return [NSUserDefaults.standardUserDefaults integerForKey:SchemeKey] == FluxSchemeXiaohe
         ? FluxSchemeXiaohe : FluxSchemeFullPinyin;
}

static NSUInteger preferredCandidateCount(void) {
    switch ([NSUserDefaults.standardUserDefaults integerForKey:CandidateCountKey]) {
        case 3: return 3;
        case 7: return 7;
        case 9: return 9;
        default: return FluxDefaultPageSize;
    }
}

static BOOL prefersChinesePunctuation(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return ![defaults objectForKey:ChinesePunctuationKey] || [defaults boolForKey:ChinesePunctuationKey];
}

static NSUInteger nextCandidateCount(NSUInteger count) {
    return count == FluxMaximumPageSize ? 3 : count + 2;
}

static void presentError(NSString *message, NSError *error) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    alert.informativeText = error.localizedDescription ?: @"";
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}

static FluxWeTypeEngine *localWeTypeEngine(NSString *state) {
#if defined(__arm64__)
    NSString *architecture = @"arm64";
#else
    NSString *architecture = @"x86_64";
#endif
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *runtime = [[bundle.resourcePath stringByAppendingPathComponent:@"Vendor/WeType"]
        stringByAppendingPathComponent:architecture];
    if (![NSFileManager.defaultManager fileExistsAtPath:[runtime stringByAppendingPathComponent:@"engine.bundle"]]) {
        return [[FluxWeTypeEngine alloc] initWithBridge:nil];
    }
    NSString *worker = [bundle.bundlePath stringByAppendingPathComponent:@"Contents/MacOS/FluxWeTypeWorker"];
    return [[FluxWeTypeEngine alloc] initWithBridge:@"/usr/bin/sandbox-exec"
        arguments:@[@"-p", @"(version 1)(allow default)(deny network*)", @"/usr/bin/arch",
                    [@"-" stringByAppendingString:architecture], worker, runtime, state]];
}

static id<FluxEngine> engineForVendor(FluxVendor vendor) {
    if (vendor == FluxVendorDoubao) {
        if (!doubao) {
            NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                                  NSUserDomainMask, YES).firstObject;
            NSString *state = [support stringByAppendingPathComponent:@"FluxPinyin/Doubao"];
            NSString *frameworks = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Vendor/Frameworks"];
            doubao = [[FluxDoubaoEngine alloc] initWithFrameworks:frameworks stateDirectory:state];
        }
        return doubao;
    }
    if (!wetype) {
        NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                              NSUserDomainMask, YES).firstObject;
        NSString *state = [support stringByAppendingPathComponent:@"FluxPinyin/WeType"];
        wetype = [[FluxInteractiveWeTypeEngine alloc] initWithFactory:^{ return localWeTypeEngine(state); }];
    }
    return wetype;
}

static NSString *const FluxCandidateIndex = @"FluxCandidateIndex";

// IMK consults the server's candidate panel before delivering a key to a controller.
// Keep the same panel for the lifetime of the server, including while it is hidden.
static IMKCandidates *serverCandidatePanel(IMKServer *server, IMKCandidatePanelType type) {
    static IMKCandidates *panel;
    if (!panel) {
        panel = [[IMKCandidates alloc] initWithServer:server panelType:type styleType:kIMKMain];
    } else if (panel.panelType != type) {
        if (panel.isVisible) [panel hide];
        [panel setPanelType:type];
    } else {
        return panel;
    }
    [panel setAttributes:@{(NSString *)IMKCandidatesSendServerKeyEventFirst: @(type == kIMKScrollingGridCandidatePanel)}];
    [panel setDismissesAutomatically:NO];
    if (type == kIMKScrollingGridCandidatePanel) {
        // IMK builds a segmented control from these labels on first expansion.
        // Flux displays a single list in the order supplied by the engine.
        if ([panel respondsToSelector:@selector(setSortingModes:)]) [panel setSortingModes:@[@"默认"]];
        // Load the native grid before a key handler asks IMK to expand it.
        NSWindowController *controller = FluxGridValue(panel, @"expandableWindowController");
        if ([controller isKindOfClass:NSWindowController.class]) (void)controller.window;
    }
    return panel;
}

@interface FluxInputController : IMKInputController
- (BOOL)configureVendor:(FluxVendor)vendor scheme:(FluxScheme)scheme client:(id<IMKTextInput>)client
                  error:(NSError **)error;
- (void)finishInputForClient:(id)client;
@end

@implementation FluxInputController {
    FluxSession *_session;
    id<FluxEngine> _sessionEngine;
    IMKCandidates *_panel;
    NSArray<NSString *> *_visible;
    NSArray *_panelData;
    NSArray<NSString *> *_sourcePage;
    NSString *_sourceSpelling;
    NSString *_sourcePrefix;
    NSUInteger _presentedHighlight;
    BOOL _applyingCandidates;
    NSUInteger _candidateCount;
    FluxShiftTap _shiftTap;
    NSString *_marked;
    os_log_t _inputTrace;
    FluxVendor _vendor;
    FluxScheme _scheme;
    BOOL _verticalCandidates;
}

- (instancetype)initWithServer:(IMKServer *)server delegate:(id)delegate client:(id)client {
    if ((self = [super initWithServer:server delegate:delegate client:client])) {
        _verticalCandidates = [NSUserDefaults.standardUserDefaults boolForKey:VerticalCandidatesKey];
        _candidateCount = preferredCandidateCount();
        if ([NSUserDefaults.standardUserDefaults boolForKey:@"TraceInput"]) {
            _inputTrace = os_log_create(SourceID.UTF8String, OS_LOG_CATEGORY_POINTS_OF_INTEREST);
        }
    }
    return self;
}

- (BOOL)usesNativeGrid {
    return !_verticalCandidates && FluxSupportsNativeGrid();
}

- (NSUInteger)enginePageSize {
    return self.usesNativeGrid ? FluxMaximumEnginePageSize : _candidateCount;
}

- (void)hideCandidates {
    if (!_visible && !_sourcePage) return;
    _visible = nil;
    _panelData = nil;
    _sourcePage = nil;
    _sourceSpelling = nil;
    _sourcePrefix = nil;
    _presentedHighlight = NSNotFound;
    if (activeController == self && _panel.isVisible) [_panel hide];
}

- (void)hidePalettes {
    if (activeController && activeController != self) return;
    if (activeController == self) [modeHint dismiss];
    [self hideCandidates];
    [super hidePalettes];
}

- (NSArray *)panelDataForWords:(NSArray<NSString *> *)words {
    NSCountedSet *counts = [[NSCountedSet alloc] initWithArray:words];
    if (counts.count == words.count) return words;
    // Equal labels can commit differently. Carry the position without styling or changing the text.
    NSMutableArray *items = [words mutableCopy];
    for (NSUInteger i = 0; i < words.count; ++i)
        if ([counts countForObject:words[i]] > 1)
            items[i] = [[NSAttributedString alloc] initWithString:words[i] attributes:@{FluxCandidateIndex: @(i)}];
    return items;
}

- (NSUInteger)indexForCandidate:(id)candidate {
    if (!candidate || !_visible.count) return NSNotFound;
    NSString *word = candidate;
    if ([candidate isKindOfClass:NSAttributedString.class]) {
        if (![candidate length]) return NSNotFound;
        word = [candidate string];
        NSNumber *position = [candidate attribute:FluxCandidateIndex atIndex:0 effectiveRange:NULL];
        if (position && position.unsignedIntegerValue < _visible.count &&
            [_visible[position.unsignedIntegerValue] isEqual:word]) return position.unsignedIntegerValue;
    }
    NSUInteger first = [_visible indexOfObject:word];
    if (first == NSNotFound || _panelData == _visible) return first;
    NSRange rest = NSMakeRange(first + 1, _visible.count - first - 1);
    if ([_visible indexOfObject:word inRange:rest] == NSNotFound) return first;
    NSInteger selected = _panel.selectedCandidate;
    if (selected == NSNotFound) return NSNotFound;
    NSUInteger found = NSNotFound;
    for (NSUInteger i = first; i < _visible.count; ++i) {
        if ([_visible[i] isEqual:word] && [_panel candidateStringIdentifier:_panelData[i]] == selected) {
            if (found != NSNotFound) return NSNotFound;
            found = i;
        }
    }
    return found;
}

- (void)presentHighlight {
    if (_session.highlight >= _visible.count || _presentedHighlight == _session.highlight) return;
    BOOL matches = [self indexForCandidate:_panel.selectedCandidateString] == _session.highlight;
    if (!matches) {
        NSInteger identifier = [_panel candidateStringIdentifier:_panelData[_session.highlight]];
        if (identifier != NSNotFound && [_panel selectCandidateWithIdentifier:identifier])
            matches = [self indexForCandidate:_panel.selectedCandidateString] == _session.highlight;
    }
    if (!matches && _panel.panelType != kIMKScrollingGridCandidatePanel) {
        // Resolve a compact row relative to its viewport when lookup by string fails.
        NSInteger firstID = [_panel candidateStringIdentifier:_panelData.firstObject];
        NSInteger firstLine = firstID == NSNotFound ? 0 : [_panel lineNumberForCandidateWithIdentifier:firstID];
        NSInteger line = firstLine == NSNotFound ? (NSInteger)_session.highlight : firstLine + (NSInteger)_session.highlight;
        NSInteger lineID = [_panel candidateIdentifierAtLineNumber:line];
        if (lineID != NSNotFound && [_panel selectCandidateWithIdentifier:lineID])
            matches = [self indexForCandidate:_panel.selectedCandidateString] == _session.highlight;
    }
    _presentedHighlight = matches ? _session.highlight : NSNotFound;
}

- (BOOL)pageMatchesState:(FluxState *)state {
    return [_sourceSpelling isEqual:state.spelling] && [_sourcePage isEqual:state.candidates] &&
           [_sourcePrefix isEqual:state.selectedPrefix];
}

- (void)syncCandidatesReposition:(BOOL)reposition {
    FluxState *state = _session.state;
    if (activeController != self || !state.spelling.length) {
        [self hideCandidates];
        return;
    }
    if (!state.candidates.count) { [self hideCandidates]; return; }
    BOOL firstPage = !_sourcePage;
    BOOL newPage = ![self pageMatchesState:state];
    if (newPage) {
        _sourceSpelling = [state.spelling copy];
        _sourcePrefix = [state.selectedPrefix copy];
        _sourcePage = [state.candidates copy];
        NSUInteger limit = self.enginePageSize;
        _visible = _sourcePage.count <= limit ? _sourcePage : [_sourcePage subarrayWithRange:NSMakeRange(0, limit)];
        _panelData = [self panelDataForWords:_visible];
        _presentedHighlight = NSNotFound;
    }
    IMKCandidatePanelType type = _verticalCandidates ? kIMKSingleColumnScrollingCandidatePanel :
        (self.usesNativeGrid ? kIMKScrollingGridCandidatePanel : kIMKSingleRowSteppingCandidatePanel);
    _applyingCandidates = YES;
    BOOL configure = !_panel || _panel.panelType != type;
    if (configure) _panel = serverCandidatePanel(self.server, type);
    BOOL opening = configure || !_panel.isVisible;
    if (newPage || opening) {
        _presentedHighlight = NSNotFound;
        [_panel setCandidateData:_panelData];
    }
    if (firstPage && type == kIMKScrollingGridCandidatePanel && FluxGridIsExpanded(_panel))
        FluxCollapseGrid(FluxGridValue(_panel, @"expandableWindowController"));
    if (opening || reposition) [_panel show:kIMKLocateCandidatesBelowHint];
    [self presentHighlight];
    _applyingCandidates = NO;
}

- (NSArray *)candidates:(__unused id)sender { return _panelData ?: @[]; }

- (void)candidateSelectionChanged:(NSAttributedString *)candidate {
    if (_applyingCandidates || activeController != self) return;
    NSUInteger index = [self indexForCandidate:candidate];
    if (index != NSNotFound && [self indexForCandidate:_panel.selectedCandidateString] == index) {
        if ([_session highlightCandidate:index]) _presentedHighlight = index;
    }
}

- (void)commitVisible:(NSUInteger)index client:(id)client {
    if (activeController != self || index >= _visible.count) return;
    if ([self pageMatchesState:_session.state]) [_session choose:index];
    [self syncClient:client];
}

- (void)candidateSelected:(NSAttributedString *)candidate {
    if (_applyingCandidates || activeController != self) return;
    [self commitVisible:[self indexForCandidate:candidate] client:self.client];
}

- (void)syncClient:(id<IMKTextInput>)client {
    NSString *insertion = _session.insertion;
    NSString *marked = _session.state.marked ?: @"";
    if (insertion.length) {
        [_session didSyncInsertion];
        [client insertText:insertion replacementRange:implicitRange()];
    }
    if (insertion.length ? marked.length != 0 : ![marked isEqualToString:_marked ?: @""]) {
        // Specify only the composition underline. Leave the insertion point at the end.
        NSAttributedString *preedit = [[NSAttributedString alloc] initWithString:marked attributes:@{
            NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
            NSUnderlineColorAttributeName: NSColor.controlAccentColor,
            NSBackgroundColorAttributeName: NSColor.clearColor
        }];
        [client setMarkedText:preedit selectionRange:NSMakeRange(marked.length, 0)
             replacementRange:implicitRange()];
    }
    _marked = marked;
    // Committing part of a phrase moves the remaining mark to a new anchor.
    [self syncCandidatesReposition:insertion.length && marked.length];
}

- (BOOL)configureVendor:(FluxVendor)vendor scheme:(FluxScheme)scheme client:(id<IMKTextInput>)client
                  error:(NSError **)error {
    id<FluxEngine> engine = engineForVendor(vendor);
    if (_session && _sessionEngine == engine && _scheme == scheme) return YES;
    // A switch within one engine resets its composition. Commit the spelling
    // first so it never disappears or becomes input for the other scheme.
    if (_session) {
        [_session finish];
        [self syncClient:client];
    }
    engine.pageSize = self.enginePageSize;
    if (![engine beginWithScheme:scheme error:error]) return NO;
    _session = [[FluxSession alloc] initWithEngine:engine];
    _sessionEngine = engine;
    if (engine == wetype) {
        __weak FluxInputController *controller = self;
        __weak FluxSession *session = _session;
        wetype.didRecover = ^{
            FluxInputController *owner = controller;
            FluxSession *input = session;
            if (!owner || !input || activeController != owner || owner->_session != input) return;
            [input engineDidUpdate];
            [owner syncClient:owner.client];
        };
    }
    _session.chinesePunctuation = prefersChinesePunctuation();
    if (englishMode) [_session toggleEnglish];
    _vendor = vendor;
    _scheme = scheme;
    return YES;
}

- (void)startInputForClient:(id)sender {
    FluxInputController *previous = activeController;
    if (previous && previous != self) [previous finishInputForClient:previous.client];
    activeController = self;
    if (previous != self) {
        // Caps Lock can carry across text sessions without a new modifier event.
        CGEventFlags capsLock = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & kCGEventFlagMaskAlphaShift;
        FluxShiftInterrupt(&_shiftTap, (NSEventModifierFlags)capsLock);
    }
    [self updateCandidatePanelOptions];
    NSError *error = nil;
    if (![self configureVendor:preferredVendor() scheme:preferredScheme() client:sender error:&error]) {
        NSLog(@"FluxPinyin: %@", error.localizedDescription);
    }
}

- (void)activateServer:(id)sender {
    [super activateServer:sender];
    [self startInputForClient:sender];
}

- (void)commitComposition:(id)sender {
    if (activeController != self) return;
    [_session finish];
    [self syncClient:sender];
}

- (void)finishInputForClient:(id)sender {
    if (activeController == self) {
        [modeHint dismiss];
        [self commitComposition:sender];
        activeController = nil;
    }
    _session = nil;
    _sessionEngine = nil;
    [self hideCandidates];
    _panel = nil;
    _shiftTap = (FluxShiftTap){0};
    _marked = nil;
}

- (void)deactivateServer:(id)sender {
    [self finishInputForClient:sender];
    [super deactivateServer:sender];
}

- (void)applyVendor:(FluxVendor)vendor scheme:(FluxScheme)scheme client:(id<IMKTextInput>)client {
    NSError *error = nil;
    if ([self configureVendor:vendor scheme:scheme client:client error:&error]) {
        [NSUserDefaults.standardUserDefaults setInteger:vendor forKey:VendorKey];
        [NSUserDefaults.standardUserDefaults setInteger:scheme forKey:SchemeKey];
    } else {
        presentError(@"无法切换输入内核或拼音方案", error);
    }
}

- (NSMenu *)menu {
    FluxInputController *controller = activeController ?: self;
    FluxScheme scheme = controller->_session ? controller->_scheme : preferredScheme();
    FluxVendor vendor = controller->_session ? controller->_vendor : preferredVendor();
    NSUInteger count = preferredCandidateCount();
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"流式拼音"];
    menu.autoenablesItems = NO;
    [menu addItemWithTitle:englishMode ? @"切换到中文" : @"切换到英文"
                    action:@selector(toggleLanguage:) keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:scheme == FluxSchemeXiaohe ? @"切换到全拼" : @"切换到小鹤双拼"
                    action:@selector(toggleScheme:) keyEquivalent:@""];
    [menu addItemWithTitle:prefersChinesePunctuation() ? @"切换到英文标点" : @"切换到中文标点"
                    action:@selector(togglePunctuation:) keyEquivalent:@""];

    if (!controller.usesNativeGrid) {
        NSString *countTitle = [NSString stringWithFormat:@"切换到 %lu 个候选词（当前 %lu）",
                                (unsigned long)nextCandidateCount(count), (unsigned long)count];
        [menu addItemWithTitle:countTitle action:@selector(cycleCandidateCount:) keyEquivalent:@""];
    }
    [menu addItemWithTitle:[NSUserDefaults.standardUserDefaults boolForKey:VerticalCandidatesKey]
                        ? @"切换到横排候选词" : @"切换到竖排候选词"
                    action:@selector(toggleCandidateLayout:) keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:vendor == FluxVendorWeType ? @"切换到豆包原版内核" : @"切换到微信原版内核"
                    action:@selector(toggleVendor:) keyEquivalent:@""];
    if (!FluxUpdateDownloadURL()) return menu;
    [menu addItem:NSMenuItem.separatorItem];
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *downloadTitle = version.length ? [NSString stringWithFormat:@"检查更新…（本机 %@）", version] : @"检查更新…";
    NSMenuItem *updateItem = [menu addItemWithTitle:FluxUpdateInProgress() ? @"正在检查更新…" : downloadTitle
                                             action:@selector(checkForUpdate:) keyEquivalent:@""];
    updateItem.enabled = !FluxUpdateInProgress();
    return menu;
}

- (void)checkForUpdate:(__unused NSDictionary *)info { FluxCheckForUpdate(); }

- (void)doCommandBySelector:(SEL)selector commandDictionary:(NSDictionary *)info {
    // InputMethodKit can deliver a menu command to a controller other than the
    // one owning the composition. Keep the controller and client paired.
    FluxInputController *controller = activeController;
    if (controller && controller != self) {
        NSMutableDictionary *command = [info mutableCopy] ?: [NSMutableDictionary dictionary];
        command[(NSString *)kIMKCommandClientName] = controller.client;
        [controller doCommandBySelector:selector commandDictionary:command];
        return;
    }
    [super doCommandBySelector:selector commandDictionary:info];
}

- (id<IMKTextInput>)menuClient:(NSDictionary *)info {
    return info[(NSString *)kIMKCommandClientName] ?: self.client;
}

- (void)toggleSchemeForClient:(id<IMKTextInput>)client {
    FluxScheme scheme = _session ? _scheme : preferredScheme();
    [self applyVendor:_session ? _vendor : preferredVendor()
               scheme:scheme == FluxSchemeXiaohe ? FluxSchemeFullPinyin : FluxSchemeXiaohe client:client];
}

- (void)toggleVendorForClient:(id<IMKTextInput>)client {
    FluxVendor vendor = _session ? _vendor : preferredVendor();
    [self applyVendor:vendor == FluxVendorWeType ? FluxVendorDoubao : FluxVendorWeType
               scheme:_session ? _scheme : preferredScheme() client:client];
}

- (void)toggleScheme:(NSDictionary *)info { [self toggleSchemeForClient:[self menuClient:info]]; }
- (void)toggleVendor:(NSDictionary *)info { [self toggleVendorForClient:[self menuClient:info]]; }

- (void)showModeHintForClient:(id<IMKTextInput>)client {
    if (activeController != self || IsSecureEventInputEnabled() ||
        ![(id)client respondsToSelector:@selector(attributesForCharacterIndex:lineHeightRectangle:)]) return;
    NSRect caret = NSZeroRect;
    [client attributesForCharacterIndex:0 lineHeightRectangle:&caret];
    if (!isfinite(caret.origin.x) || !isfinite(caret.origin.y) ||
        !isfinite(caret.size.width) || !isfinite(caret.size.height) ||
        caret.size.width < 0 || caret.size.height < 0 ||
        (caret.size.width == 0 && caret.size.height == 0)) return;
    NSRect location = NSMakeRect(NSMinX(caret), NSMinY(caret),
                                 MAX(1, NSWidth(caret)), MAX(1, NSHeight(caret)));
    for (NSScreen *screen in NSScreen.screens) {
        if (!NSIntersectsRect(location, screen.frame)) continue;
        if (!modeHint) modeHint = [FluxModeHint new];
        [modeHint showEnglish:englishMode atFrame:modeHintFrame(caret, screen.visibleFrame)];
        break;
    }
}

- (void)toggleEnglishForClient:(id<IMKTextInput>)client {
    if (_session) {
        [_session toggleEnglish];
        englishMode = _session.english;
        [self syncClient:client];
    } else {
        englishMode = !englishMode;
    }
    [modeHint dismiss];
    // Position the badge after the client has applied the composition update.
    BOOL switchedToEnglish = englishMode;
    __weak FluxInputController *controller = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (englishMode == switchedToEnglish) [controller showModeHintForClient:client];
    });
}

- (void)toggleLanguage:(NSDictionary *)info {
    [self toggleEnglishForClient:[self menuClient:info]];
}

- (void)togglePunctuation:(__unused NSDictionary *)info {
    BOOL chinese = !prefersChinesePunctuation();
    [NSUserDefaults.standardUserDefaults setBool:chinese forKey:ChinesePunctuationKey];
    _session.chinesePunctuation = chinese;
}

- (void)updateCandidatePanelOptions {
    NSUInteger count = preferredCandidateCount();
    BOOL vertical = [NSUserDefaults.standardUserDefaults boolForKey:VerticalCandidatesKey];
    if (count == _candidateCount && vertical == _verticalCandidates) return;

    if (vertical != _verticalCandidates) [self hideCandidates];
    _sourcePage = nil;
    _candidateCount = count;
    _verticalCandidates = vertical;
    [_session setPageSize:self.enginePageSize];
    [self syncCandidatesReposition:NO];
}

- (void)cycleCandidateCount:(__unused NSDictionary *)info {
    [NSUserDefaults.standardUserDefaults setInteger:(NSInteger)nextCandidateCount(preferredCandidateCount())
                                             forKey:CandidateCountKey];
    [self updateCandidatePanelOptions];
}

- (void)toggleCandidateLayout:(__unused NSDictionary *)info {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:![defaults boolForKey:VerticalCandidatesKey] forKey:VerticalCandidatesKey];
    [self updateCandidatePanelOptions];
}

- (NSUInteger)recognizedEvents:(__unused id)sender {
    return NSEventMaskKeyDown | NSEventMaskFlagsChanged | NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown;
}

- (void)handleShiftInput:(NSEvent *)event client:(id<IMKTextInput>)client {
    if (event.type != NSEventTypeFlagsChanged) {
        FluxShiftInterrupt(&_shiftTap, event.modifierFlags);
    } else if (FluxShiftChanged(&_shiftTap, event.keyCode, event.modifierFlags)) {
        [self toggleEnglishForClient:client];
    }
}

- (NSUInteger)indexForBadge:(NSUInteger)badge {
    if (badge >= _visible.count) return NSNotFound;
    // Compact panels show one ordered row or column. If it has scrolled,
    // number 1 refers to its first displayed word. A freshly opened panel
    // may have no native identifiers or selection yet.
    NSInteger first = [_panel candidateIdentifierAtLineNumber:0];
    if (first != NSNotFound) {
        for (NSUInteger start = 0; start < _panelData.count; ++start) {
            if ([_panel candidateStringIdentifier:_panelData[start]] == first)
                return badge < _visible.count - start ? start + badge : NSNotFound;
        }
    }
    NSInteger selected = _panel.selectedCandidate;
    if (selected != NSNotFound) {
        NSInteger line = [_panel lineNumberForCandidateWithIdentifier:selected];
        NSUInteger index = [self indexForCandidate:_panel.selectedCandidateString];
        if (index != NSNotFound && line >= 0 && (NSUInteger)line <= index) {
            NSUInteger start = index - (NSUInteger)line;
            return badge < _visible.count - start ? start + badge : NSNotFound;
        }
    }
    return badge;
}

static NSDictionary *gridBadgeMapping(id controller) {
    id view = FluxGridValue(controller, @"listView");
    id mapping = FluxGridValue(view, @"selectionKeyToCandidateMapping");
    return [mapping isKindOfClass:NSDictionary.class] ? mapping : nil;
}

// The compact row and expanded grid use the same engine snapshot. Only IMK knows
// which words received number badges after packing and scrolling the native rows.
- (BOOL)handleGridDigit:(unichar)digit client:(id)sender {
    id controller = FluxGridValue(_panel, @"expandableWindowController");
    id label = nil;
    if (FluxGridIsExpanded(_panel)) {
        NSDictionary *mapping = gridBadgeMapping(controller);
        if (!mapping.count) return NO;
        id item = mapping[[NSString stringWithCharacters:&digit length:1]];
        if (!item) return YES;
        label = FluxGridValue(item, @"text");
    } else {
        NSArray *row = FluxGridValue(controller, @"stringIdentifiersForVisibleItemsInFirstLine");
        if (![row isKindOfClass:NSArray.class] || !row.count) return NO;
        NSUInteger slot = digit - '1';
        if (slot >= row.count) return YES;
        label = row[slot];
    }
    NSString *word = [label isKindOfClass:NSAttributedString.class] ? [label string] : label;
    if (![word isKindOfClass:NSString.class]) return NO;
    NSUInteger index = [_visible indexOfObject:word];
    if (index == NSNotFound) return NO;
    NSRange rest = NSMakeRange(index + 1, _visible.count - index - 1);
    // For duplicate labels let IMK deliver the actual item to candidateSelected:.
    if ([_visible indexOfObject:word inRange:rest] != NSNotFound) return NO;
    [self commitVisible:index client:sender];
    return YES;
}

// IMK can supply a key code without translated text. A printable key on
// another layout keeps its own meaning, even if it occupies the US '=' position.
static BOOL gridEqualKey(NSEvent *event) {
    if (event.characters.length) return [event.characters isEqualToString:@"="];
    if (event.modifierFlags & NSEventModifierFlagShift) return NO;
    if (event.charactersIgnoringModifiers.length) return [event.charactersIgnoringModifiers isEqualToString:@"="];
    return event.keyCode == kVK_ANSI_Equal || event.keyCode == kVK_ANSI_KeypadEquals;
}

- (void)moveGridDownForClient:(id)sender {
    if (!FluxGridIsExpanded(_panel)) {
        [_panel expand];
        return;
    }
    if (_session.state.hasNext) {
        NSString *last = _visible.lastObject;
        BOOL atEnd = [self indexForCandidate:_panel.selectedCandidateString] == _visible.count - 1;
        if (!atEnd && [_visible indexOfObject:last] == _visible.count - 1) {
            id controller = FluxGridValue(_panel, @"expandableWindowController");
            for (id item in gridBadgeMapping(controller).allValues) {
                if ([FluxGridValue(item, @"text") isEqual:last]) { atEnd = YES; break; }
            }
        }
        if (atEnd) {
            [_session handleKey:FluxKeyNextPage character:@""];
            [self syncClient:sender];
            if (_panel.panelType == kIMKScrollingGridCandidatePanel && _panel.isVisible &&
                !FluxGridIsExpanded(_panel)) [_panel expand];
            return;
        }
    }
    [_panel moveDown:self];
}

- (void)moveGridUp {
    id<FluxGridDisclosureController> controller = FluxGridValue(_panel, @"expandableWindowController");
    NSNumber *row = FluxGridValue(controller, @"lineIndexForSelectedCandidate");
    if ([row isKindOfClass:NSNumber.class] && row.integerValue == 0 && FluxCollapseGrid(controller)) return;
    [_panel moveUp:self];
}

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
    NSEventType type = event.type;
    BOOL mouseDown = type == NSEventTypeLeftMouseDown || type == NSEventTypeRightMouseDown;
    if (!mouseDown && type != NSEventTypeKeyDown && type != NSEventTypeFlagsChanged) return NO;

    FluxInputController *controller = activeController;
    if (controller && controller != self) {
        // One application can deliver a modifier event through another text context.
        if ((type == NSEventTypeFlagsChanged || controller->_shiftTap.armed) &&
            [inputClientBundleID(sender) isEqualToString:inputClientBundleID(controller.client)] &&
            activeController == controller) {
            [controller handleShiftInput:event client:controller.client];
        }
        return NO;
    }
    if (mouseDown) {
        if (controller != self) return NO;
        if (_panel.isVisible && NSPointInRect(NSEvent.mouseLocation, _panel.candidateFrame)) return NO;
        FluxShiftInterrupt(&_shiftTap, event.modifierFlags);
        [modeHint dismiss];
        if (_session.state.spelling.length) [self commitComposition:sender];
        return NO;
    }
    if (!controller) {
        // Programmatic source switches can deliver a key before activation.
        if (![selectedInputSourceID() isEqual:SourceID]) return NO;
        [self startInputForClient:sender];
    }
    if (type == NSEventTypeFlagsChanged) {
        [self handleShiftInput:event client:sender];
        return NO;
    }
    NSEventModifierFlags flags = event.modifierFlags;
    FluxShiftInterrupt(&_shiftTap, flags);
    [modeHint dismiss];
    const NSEventModifierFlags modifiers = flags &
        (NSEventModifierFlagCommand | NSEventModifierFlagControl |
         NSEventModifierFlagOption | NSEventModifierFlagShift);
    const NSEventModifierFlags switchModifiers = NSEventModifierFlagControl | NSEventModifierFlagShift;
    if ((event.keyCode == kVK_ANSI_P || event.keyCode == kVK_Space) && modifiers == switchModifiers) {
        if (!event.isARepeat) {
            if (event.keyCode == kVK_ANSI_P) {
                [self toggleSchemeForClient:sender];
            } else {
                [self toggleVendorForClient:sender];
            }
        }
        return YES;
    }
    if (event.keyCode == kVK_Space && modifiers == NSEventModifierFlagShift && _session) {
        if (!event.isARepeat) {
            [self toggleEnglishForClient:sender];
        }
        return YES;
    }
    if (modifiers & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption)) {
        return NO;
    }
    if (!_session || _session.english) return NO;

    NSString *characters = event.characters;
    if (_visible.count && !_verticalCandidates && event.keyCode == kVK_Tab) return NO;
    unichar digit = characters.length == 1 ? [characters characterAtIndex:0] : 0;
    if (_visible.count && _panel.panelType == kIMKScrollingGridCandidatePanel) {
        if (digit >= '1' && digit <= '9') return [self handleGridDigit:digit client:sender];
        if (gridEqualKey(event) || digit == '+' || event.keyCode == kVK_DownArrow) {
            [self moveGridDownForClient:sender];
            return YES;
        }
        if ((digit == '-' || event.keyCode == kVK_UpArrow) && FluxGridIsExpanded(_panel)) {
            [self moveGridUp];
            return YES;
        }
        if (event.keyCode == kVK_LeftArrow || event.keyCode == kVK_RightArrow) {
            if (event.keyCode == kVK_LeftArrow) [_panel moveLeft:self];
            else [_panel moveRight:self];
            return YES;
        }
        if (event.keyCode == kVK_Space) {
            id selected = _panel.selectedCandidateString;
            NSUInteger index = [self indexForCandidate:selected];
            if (!selected && !FluxGridIsExpanded(_panel)) index = _session.highlight;
            if (index == NSNotFound) return NO;
            [self commitVisible:index client:sender];
            return YES;
        }
    }
    if (_visible.count && digit >= '1' && digit <= '9' && digit - '0' <= (NSInteger)_candidateCount) {
        NSUInteger index = [self indexForBadge:digit - '1'];
        if (index == NSNotFound) return NO;
        [self commitVisible:index client:sender];
        return YES;
    }
    FluxKey key = FluxKeyCharacter;
    switch (event.keyCode) {
        case kVK_Delete: key = FluxKeyBackspace; break;
        case kVK_Escape: key = FluxKeyEscape; break;
        case kVK_Space: key = FluxKeySpace; break;
        case kVK_Return:
        case kVK_ANSI_KeypadEnter: key = FluxKeyReturn; break;
        case kVK_LeftArrow: key = FluxKeyLeft; break;
        case kVK_RightArrow: key = FluxKeyRight; break;
        case kVK_UpArrow: key = _verticalCandidates ? FluxKeyLeft : FluxKeyPreviousPage; break;
        case kVK_DownArrow: key = _verticalCandidates ? FluxKeyRight : FluxKeyNextPage; break;
        case kVK_PageUp: key = FluxKeyPreviousPage; break;
        case kVK_PageDown: key = FluxKeyNextPage; break;
        default: break;
    }
    BOOL trace = _inputTrace && os_signpost_enabled(_inputTrace);
    os_signpost_id_t traceID = trace ? os_signpost_id_generate(_inputTrace) : OS_SIGNPOST_ID_NULL;
    if (trace) os_signpost_interval_begin(_inputTrace, traceID, "Key to IMK update");
    BOOL handled = [_session handleKey:key character:characters];
    if (trace) os_signpost_event_emit(_inputTrace, traceID, "Conversion finished");
    [self syncClient:sender];
    if (trace) os_signpost_interval_end(_inputTrace, traceID, "Key to IMK update");
    return handled;
}
@end

static BOOL sourceListed(BOOL includeDisabled) {
    NSDictionary *properties = @{(__bridge NSString *)kTISPropertyInputSourceID: SourceID};
    CFArrayRef sources = TISCreateInputSourceList((__bridge CFDictionaryRef)properties, includeDisabled);
    BOOL listed = sources && CFArrayGetCount(sources) > 0;
    if (sources) CFRelease(sources);
    return listed;
}

static BOOL checkGreeting(id<FluxEngine> engine, FluxScheme scheme, NSError **error) {
    if (![engine beginWithScheme:scheme error:error]) return NO;
    NSArray *keys = scheme == FluxSchemeXiaohe ? @[@"n", @"i", @"h", @"c"] : @[@"n", @"i", @"h", @"a", @"o"];
    for (NSString *key in keys) {
        if (![engine typeKey:key]) return NO;
    }
    NSUInteger index = [engine.state.candidates indexOfObject:@"你好"];
    return index != NSNotFound && [engine choose:index] == FluxSelectionCommitted &&
           [engine.state.commit isEqualToString:@"你好"] && !engine.state.spelling.length;
}

static int checkDoubao(void) {
    NSString *state = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *frameworks = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Vendor/Frameworks"];
    FluxDoubaoEngine *engine = [[FluxDoubaoEngine alloc] initWithFrameworks:frameworks stateDirectory:state];
    NSError *error = nil;
    BOOL ready = checkGreeting(engine, FluxSchemeFullPinyin, &error);
    engine = nil;
    [NSFileManager.defaultManager removeItemAtPath:state error:nil];
    if (!ready) {
        fprintf(stderr, "豆包内核自检失败。%s\n",
                error.localizedDescription.UTF8String ?: "测试输入 nihao 未能提交「你好」。");
        return 1;
    }
    puts("豆包原版内核自检通过，nihao → 你好。");
    return 0;
}

static int checkWeType(void) {
    NSString *state = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    FluxWeTypeEngine *engine = localWeTypeEngine(state);
    NSError *error = nil;
    BOOL ready = checkGreeting(engine, FluxSchemeFullPinyin, &error) && checkGreeting(engine, FluxSchemeXiaohe, &error);
    engine = nil;
    [NSFileManager.defaultManager removeItemAtPath:state error:nil];
    if (ready) puts("微信原版内核本机自检通过，全拼和小鹤双拼均可选词。");
    else fprintf(stderr, "微信原版内核自检失败。%s\n", error.localizedDescription.UTF8String ?: "");
    return ready ? 0 : 1;
}

static BOOL requestHostRestart(void) {
    NSURL *installed = NSBundle.mainBundle.bundleURL.URLByStandardizingPath;
    NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:SourceID];
    NSMutableArray<NSRunningApplication *> *previous = [NSMutableArray array];
    for (NSRunningApplication *app in apps) {
        if (app.processIdentifier == NSProcessInfo.processInfo.processIdentifier) continue;
        if (![app.bundleURL.URLByStandardizingPath isEqual:installed]) continue;
        if (app.isTerminated) continue;
        [previous addObject:app];
        [app terminate];
    }
    for (NSUInteger attempt = 0; attempt < 20 && previous.count; ++attempt) {
        NSIndexSet *terminated = [previous indexesOfObjectsPassingTest:^BOOL(NSRunningApplication *app,
                                                                          __unused NSUInteger index,
                                                                          __unused BOOL *stop) {
            return kill(app.processIdentifier, 0) == -1 && errno == ESRCH;
        }];
        [previous removeObjectsAtIndexes:terminated];
        if (previous.count) [NSThread sleepForTimeInterval:0.05];
    }
    if (previous.count) fputs("旧输入法进程未退出。注销再登录即可载入新版。\n", stderr);
    return previous.count == 0;
}

static int registerSource(void) {
    OSStatus status = TISRegisterInputSource((__bridge CFURLRef)NSBundle.mainBundle.bundleURL);
    if (status != noErr) {
        fprintf(stderr, "TISRegisterInputSource: %d\n", (int)status);
        return 1;
    }
    NSDictionary *properties = @{(__bridge NSString *)kTISPropertyInputSourceID: SourceID};
    CFDictionaryRef filter = (__bridge CFDictionaryRef)properties;
    CFArrayRef sources = TISCreateInputSourceList(filter, true);
    BOOL registered = sources && CFArrayGetCount(sources) > 0;
    if (registered) status = TISEnableInputSource((TISInputSourceRef)CFArrayGetValueAtIndex(sources, 0));
    if (sources) CFRelease(sources);
    if (status != noErr) {
        fprintf(stderr, "TISEnableInputSource: %d\n", (int)status);
        return 1;
    }
    if (!sourceListed(NO)) {
        fprintf(stderr, "FluxPinyin is installed and awaiting the macOS input-source refresh.\n");
        return 1;
    }
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc >= 2 && strcmp(argv[1], "--register") == 0) {
            BOOL refresh = argc == 3 && strcmp(argv[2], "--refresh-host") == 0;
            if (!refresh && argc != 2) return 2;
            BOOL stopped = !refresh || requestHostRestart();
            int status = registerSource();
            return stopped ? status : 75;
        }
        if (argc == 2 && strcmp(argv[1], "--check-doubao") == 0) return checkDoubao();
        if (argc == 2 && strcmp(argv[1], "--check-wetype") == 0) return checkWeType();
        if (argc == 2 && strcmp(argv[1], "--status") == 0) {
            NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
            printf("FluxPinyin=%s\n", version.UTF8String ?: "unknown");
            printf("macOS=%s\n", NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String);
            printf("registered=%d enabled=%d selected=%d\n", sourceListed(YES), sourceListed(NO),
                   [selectedInputSourceID() isEqual:SourceID]);
            printf("内核=%s 方案=%s\n", FluxVendorName(preferredVendor()).UTF8String,
                   FluxSchemeName(preferredScheme()).UTF8String);
            return 0;
        }
        NSApplication *app = NSApplication.sharedApplication;
        NSBundle *bundle = NSBundle.mainBundle;
        __attribute__((objc_precise_lifetime)) IMKServer *server = [[IMKServer alloc]
            initWithName:[bundle objectForInfoDictionaryKey:@"InputMethodConnectionName"]
         bundleIdentifier:bundle.bundleIdentifier];
        if (!server) return 1;
        NSDistributedNotificationCenter *notifications = NSDistributedNotificationCenter.defaultCenter;
        id inputSourceObserver = [notifications
            addObserverForName:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged
                        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *change) {
            FluxInputController *controller = activeController;
            if (!controller) return;
            NSString *identifier = selectedInputSourceID();
            // macOS can omit the controller callback for programmatic switches.
            if (identifier.length && ![identifier isEqual:SourceID]) {
                [controller finishInputForClient:controller.client];
            }
        }];
        [app run];
        [notifications removeObserver:inputSourceObserver];
    }
    return 0;
}
