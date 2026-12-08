#define main fluxPinyinMain
#import "../macos/main.m"
#undef main

#include <stdio.h>
#include <stdlib.h>

#define CHECK(condition) do { \
    if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); exit(1); } \
} while (0)

static void checkShift(void) {
    FluxShiftTap tap = {0};
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift));
    CHECK(FluxShiftChanged(&tap, kVK_Shift, 0));
    CHECK(!FluxShiftChanged(&tap, kVK_RightShift, NSEventModifierFlagShift));
    CHECK(FluxShiftChanged(&tap, kVK_RightShift, 0));

    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift));
    FluxShiftInterrupt(&tap, NSEventModifierFlagShift);
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, 0));
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift | NSEventModifierFlagControl));
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagControl));
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift));
    CHECK(!FluxShiftChanged(&tap, kVK_Command, NSEventModifierFlagCommand | NSEventModifierFlagShift));
    CHECK(!FluxShiftChanged(&tap, kVK_Command, NSEventModifierFlagShift));
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, 0));
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift));
    CHECK(!FluxShiftChanged(&tap, kVK_RightShift, NSEventModifierFlagShift));
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift));
    CHECK(!FluxShiftChanged(&tap, kVK_RightShift, 0));

    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift));
    // A client lost the release, but the following ordinary key shows Shift is up.
    FluxShiftInterrupt(&tap, 0);
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift));
    CHECK(FluxShiftChanged(&tap, kVK_Shift, 0));
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, 0));

    CHECK(!FluxShiftChanged(&tap, 0, NSEventModifierFlagShift));
    CHECK(FluxShiftChanged(&tap, 0, 0));
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift));
    CHECK(!FluxShiftChanged(&tap, kVK_Shift, NSEventModifierFlagShift));
    CHECK(FluxShiftChanged(&tap, 0, 0));
    CHECK(!FluxShiftChanged(&tap, 0, NSEventModifierFlagShift | NSEventModifierFlagCommand));
    CHECK(!FluxShiftChanged(&tap, 0, 0));
    CHECK(!FluxShiftChanged(&tap, 0, NSEventModifierFlagShift));
    FluxShiftInterrupt(&tap, NSEventModifierFlagShift);
    CHECK(!FluxShiftChanged(&tap, 0, 0));
    CHECK(!FluxShiftChanged(&tap, 0, NSEventModifierFlagShift));
    CHECK(!FluxShiftChanged(&tap, kVK_Control, 0));

    FluxShiftInterrupt(&tap, NSEventModifierFlagCapsLock);
    CHECK(!FluxShiftChanged(&tap, 0, NSEventModifierFlagShift | NSEventModifierFlagCapsLock));
    CHECK(FluxShiftChanged(&tap, 0, NSEventModifierFlagCapsLock));
}

static void checkModeHintPosition(void) {
    NSRect screen = NSMakeRect(-1400, 50, 1400, 800);
    NSRect caret = NSMakeRect(-500, 500, 1, 16);
    NSRect frame = modeHintFrame(caret, screen);
    CHECK(NSContainsRect(screen, frame) && NSMaxY(frame) < NSMinY(caret));
    caret = NSMakeRect(-2, 51, 1, 16);
    frame = modeHintFrame(caret, screen);
    CHECK(NSContainsRect(screen, frame) && NSMinY(frame) > NSMaxY(caret));
}

@interface FluxMenuTestController : FluxInputController
@property(nonatomic) BOOL legacyHorizontal;
@property(nonatomic) BOOL configured;
@property(nonatomic) BOOL openedUpdate;
@property(nonatomic) FluxVendor requestedVendor;
@property(nonatomic) FluxScheme requestedScheme;
@property(nonatomic, strong) id testClient;
@property(nonatomic, strong) id commandClient;
@end

@interface FluxTestInputClient : NSObject
@property(nonatomic, copy) NSString *bundleIdentifier;
@property(nonatomic, copy) NSString *inserted;
@property(nonatomic) NSUInteger insertCount;
@property(nonatomic, copy) NSAttributedString *preedit;
@property(nonatomic) NSRange cursorRange;
@end
@implementation FluxTestInputClient
- (NSDictionary *)attributesForCharacterIndex:(__unused NSUInteger)index lineHeightRectangle:(NSRect *)caret {
    NSRect screen = NSScreen.mainScreen.visibleFrame;
    if (caret) *caret = NSMakeRect(NSMaxX(screen) - 15, NSMinY(screen) + 10, 1, 18);
    return @{};
}
- (void)insertText:(NSString *)text replacementRange:(__unused NSRange)range { self.inserted = text; ++_insertCount; }
- (void)setMarkedText:(NSAttributedString *)text selectionRange:(NSRange)selection
     replacementRange:(__unused NSRange)range { self.preedit = text; self.cursorRange = selection; }
@end

@interface FluxCandidateTestEngine : NSObject <FluxEngine>
@property(nonatomic, strong) FluxState *state;
@property(nonatomic) NSUInteger pageSize;
@property(nonatomic) NSUInteger chosenIndex;
@property(nonatomic) BOOL refreshOnChoose;
@property(nonatomic, copy) NSArray *previousPage;
@end

@implementation FluxCandidateTestEngine
- (BOOL)beginWithScheme:(__unused FluxScheme)scheme error:(__unused NSError **)error { return YES; }
- (BOOL)typeKey:(__unused NSString *)key { return NO; }
- (BOOL)deleteBackward { return NO; }
- (BOOL)movePage:(NSInteger)direction {
    if (direction < 0 && self.state.hasPrevious && self.previousPage) {
        self.state.candidates = self.previousPage;
        self.state.hasNext = YES;
        self.state.hasPrevious = NO;
        return YES;
    }
    if (direction > 0 && self.state.hasNext) {
        self.previousPage = self.state.candidates;
        self.state.candidates = @[@"下一页"];
        self.state.hasPrevious = YES;
        self.state.hasNext = NO;
        return YES;
    }
    return NO;
}
- (FluxSelectionResult)choose:(NSUInteger)index {
    if (self.refreshOnChoose) {
        self.refreshOnChoose = NO;
        self.state.candidates = @[@"更新候选"];
        self.state.commit = @"";
        return FluxSelectionRefreshed;
    }
    self.chosenIndex = index;
    self.state.commit = self.state.candidates[index];
    [self reset];
    return FluxSelectionCommitted;
}
- (void)reset {
    self.state.spelling = @"";
    self.state.marked = @"";
    self.state.candidates = @[];
}
@end

@interface FluxRecoveryTestPeer : FluxWeTypeEngine
@property(nonatomic, strong) FluxState *testState;
@property(nonatomic) BOOL testConnected;
@property(nonatomic) BOOL failNextKey;
@property(nonatomic) BOOL failStart;
@end

@implementation FluxRecoveryTestPeer
- (BOOL)isAvailable { return YES; }
- (BOOL)isConnected { return self.testConnected; }
- (FluxState *)state { return self.testState; }
- (BOOL)beginWithScheme:(__unused FluxScheme)scheme error:(__unused NSError **)error {
    if (self.failStart) return NO;
    self.testConnected = YES;
    [self reset];
    return YES;
}
- (BOOL)typeKey:(NSString *)key {
    if (self.failNextKey) {
        self.failNextKey = NO;
        self.testConnected = NO;
        [self reset];
        return NO;
    }
    self.state.spelling = [self.state.spelling stringByAppendingString:key];
    self.state.marked = self.state.spelling;
    self.state.candidates = [self.state.spelling isEqualToString:@"nihao"] ? @[@"你好"] : @[];
    return YES;
}
- (FluxSelectionResult)choose:(NSUInteger)index {
    NSString *text = self.state.candidates[index];
    [self reset];
    self.state.commit = text;
    return FluxSelectionCommitted;
}
- (void)reset { self.testState = [FluxState new]; }
@end

static void pumpUntil(BOOL (^finished)(void)) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 3;
    while (!finished() && NSProcessInfo.processInfo.systemUptime < deadline) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    CHECK(finished());
}

static void checkInteractiveRecovery(void) {
    __block FluxRecoveryTestPeer *peer;
    __block NSUInteger peers = 0;
    __block NSUInteger recovered = 0;
    FluxInteractiveWeTypeEngine *engine = [[FluxInteractiveWeTypeEngine alloc] initWithFactory:^{
        ++peers;
        peer = [[FluxRecoveryTestPeer alloc] initWithBridge:nil];
        return peer;
    }];
    FluxSession *session = [[FluxSession alloc] initWithEngine:engine];
    __weak FluxSession *input = session;
    engine.didRecover = ^{ [input engineDidUpdate]; ++recovered; };
    CHECK([engine beginWithScheme:FluxSchemeFullPinyin error:nil]);
    for (NSString *key in @[@"n", @"i", @"h", @"a", @"o"]) CHECK([session handleKey:FluxKeyCharacter character:key]);
    CHECK([session handleKey:FluxKeySpace character:nil]);
    CHECK(!session.insertion.length);
    pumpUntil(^BOOL { return recovered == 1; });
    CHECK([session.insertion isEqualToString:@"你好"] && peers == 1);

    CHECK([session handleKey:FluxKeyCharacter character:@"n"]);
    peer.failNextKey = YES;
    for (NSString *key in @[@"i", @"h", @"a", @"o"]) CHECK([session handleKey:FluxKeyCharacter character:key]);
    CHECK([session.state.spelling isEqualToString:@"nihao"]);
    pumpUntil(^BOOL { return recovered == 2; });
    CHECK(peers == 2 && [session.state.candidates isEqual:@[@"你好"]]);
    CHECK([session handleKey:FluxKeySpace character:nil] && [session.insertion isEqualToString:@"你好"]);

    // The first warm-up fails before any typing. Input within the retry window
    // still has to wake the worker and deliver the deferred selection.
    peers = recovered = 0;
    engine = [[FluxInteractiveWeTypeEngine alloc] initWithFactory:^{
        peer = [[FluxRecoveryTestPeer alloc] initWithBridge:nil];
        peer.failStart = ++peers == 1;
        return peer;
    }];
    session = [[FluxSession alloc] initWithEngine:engine];
    input = session;
    engine.didRecover = ^{ [input engineDidUpdate]; ++recovered; };
    CHECK([engine beginWithScheme:FluxSchemeFullPinyin error:nil]);
    pumpUntil(^BOOL { return [[engine valueForKey:@"warmFailures"] integerValue] == 1; });
    for (NSString *key in @[@"n", @"i", @"h", @"a", @"o"]) CHECK([session handleKey:FluxKeyCharacter character:key]);
    CHECK([session handleKey:FluxKeySpace character:nil]);
    pumpUntil(^BOOL { return recovered == 1; });
    CHECK([session.insertion isEqual:@"你好"] && peers == 2);
}

static NSEvent *keyboardEvent(CGEventType type, unsigned short code, CGEventFlags flags) {
    CGEventRef raw = CGEventCreateKeyboardEvent(NULL, code, true);
    CHECK(raw);
    CGEventSetType(raw, type);
    CGEventSetFlags(raw, flags);
    NSEvent *event = [NSEvent eventWithCGEvent:raw];
    CFRelease(raw);
    CHECK(event);
    return event;
}

static void checkClientShiftRouting(FluxMenuTestController *active, FluxMenuTestController *other) {
    FluxTestInputClient *primary = active.testClient;
    FluxTestInputClient *secondary = other.testClient;
    secondary.bundleIdentifier = primary.bundleIdentifier;
    NSEvent *press = keyboardEvent(kCGEventFlagsChanged, 0, kCGEventFlagMaskShift);
    NSEvent *release = keyboardEvent(kCGEventFlagsChanged, 0, 0);
    BOOL startingMode = englishMode;
    [active handleEvent:keyboardEvent(kCGEventFlagsChanged, kVK_CapsLock, 0) client:primary];

    [other handleEvent:press client:secondary];
    [active startInputForClient:primary];
    [active handleEvent:release client:primary];
    CHECK(englishMode != startingMode);

    [active handleEvent:press client:primary];
    [other handleEvent:release client:secondary];
    CHECK(englishMode == startingMode);

    [active handleEvent:press client:primary];
    [other handleEvent:keyboardEvent(kCGEventKeyDown, kVK_ANSI_A, kCGEventFlagMaskShift) client:secondary];
    [active handleEvent:release client:primary];
    CHECK(englishMode == startingMode);

    secondary.bundleIdentifier = @"test.Flux.Unrelated";
    [other handleEvent:press client:secondary];
    [active handleEvent:release client:primary];
    CHECK(englishMode == startingMode);
}

@implementation FluxMenuTestController
- (BOOL)usesNativeGrid { return !self.legacyHorizontal && [super usesNativeGrid]; }
- (id)client { return self.testClient; }

- (void)checkForUpdate:(__unused NSDictionary *)info { self.openedUpdate = YES; }

- (BOOL)configureVendor:(FluxVendor)vendor scheme:(FluxScheme)scheme client:(id<IMKTextInput>)client
                  error:(__unused NSError **)error {
    self.configured = YES;
    self.requestedVendor = vendor;
    self.requestedScheme = scheme;
    self.commandClient = client;
    return YES;
}
@end

static void selectMenuItem(FluxInputController *controller, SEL action, id client) {
    NSMenu *menu = controller.menu;
    for (NSMenuItem *item in menu.itemArray) {
        if (item.action == action) {
            CHECK(item.enabled && !item.hasSubmenu);
            [controller doCommandBySelector:action commandDictionary:@{
                (NSString *)kIMKCommandMenuItemName: item,
                (NSString *)kIMKCommandClientName: client,
            }];
            return;
        }
    }
    CHECK(NO);
}

static NSEvent *candidateKey(unsigned short code, NSString *characters) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
                           timestamp:0 windowNumber:0 context:nil characters:characters
         charactersIgnoringModifiers:characters isARepeat:NO keyCode:code];
}

static void checkCandidateNumbers(FluxMenuTestController *controller, FluxTestInputClient *client) {
    NSArray *words = @[@"我", @"窝", @"喔", @"握", @"卧", @"沃", @"硪", @"蜗", @"涡"];
    NSArray *digits = @[@(kVK_ANSI_1), @(kVK_ANSI_2), @(kVK_ANSI_3), @(kVK_ANSI_4), @(kVK_ANSI_5),
                        @(kVK_ANSI_6), @(kVK_ANSI_7), @(kVK_ANSI_8), @(kVK_ANSI_9)];
    FluxCandidateTestEngine *engine = [FluxCandidateTestEngine new];
    engine.pageSize = preferredCandidateCount();
    engine.state = [FluxState new];
    FluxSession *session = [[FluxSession alloc] initWithEngine:engine];
    [controller setValue:session forKey:@"session"];
    engine.state.spelling = @"wo";
    engine.state.candidates = words;
    [controller syncCandidatesReposition:NO];

    // The engine fixture deliberately supplies all nine even when the configured page is smaller.
    for (NSNumber *size in @[@7, @9, @3, @5, @7, @9]) {
        selectMenuItem(controller, @selector(cycleCandidateCount:), client);
        CHECK(engine.pageSize == size.unsignedIntegerValue);
        NSArray *page = [words subarrayWithRange:NSMakeRange(0, engine.pageSize)];
        CHECK([[controller candidates:client] isEqual:page]);
        IMKCandidates *panel = [controller valueForKey:@"panel"];
        CHECK(panel.panelType == kIMKSingleRowSteppingCandidatePanel && [panel.selectionKeys isEqual:digits]);
    }
    IMKCandidates *horizontal = [controller valueForKey:@"panel"];
    selectMenuItem(controller, @selector(toggleCandidateLayout:), client);
    IMKCandidates *panel = [controller valueForKey:@"panel"];
    CHECK(panel == horizontal);
    CHECK(panel.panelType == kIMKSingleColumnScrollingCandidatePanel && [panel.selectionKeys isEqual:digits]);
    CHECK(![panel.attributes[(NSString *)IMKCandidatesSendServerKeyEventFirst] boolValue]);
    CHECK([[controller candidates:client] isEqual:words]);
    // Without an OS input session the test process must position the actual panel itself.
    if (!panel.isVisible) [panel showCandidates];
    CHECK([controller handleEvent:candidateKey(kVK_ANSI_9, @"9") client:client]);
    CHECK(engine.chosenIndex == 8 && [client.inserted isEqual:@"涡"] && !panel.isVisible);

    engine.state.spelling = @"wo";
    engine.state.candidates = words;
    [controller syncCandidatesReposition:NO];
    NSInteger third = [panel candidateIdentifierAtLineNumber:2];
    CHECK(third != NSNotFound && [panel selectCandidateWithIdentifier:third]);
    [controller candidateSelectionChanged:panel.selectedCandidateString];
    CHECK(session.highlight == 2);
    CHECK([controller handleEvent:candidateKey(kVK_Space, @" ") client:client]);
    CHECK(engine.chosenIndex == 2 && [client.inserted isEqual:@"喔"]);

    engine.state.spelling = @"hd";
    engine.state.marked = @"hd";
    engine.state.candidates = @[@"还", @"嗨", @"海"];
    [controller syncClient:(id<IMKTextInput>)client];
    CHECK(NSEqualRanges(client.cursorRange, NSMakeRange(2, 0)));
    CHECK([client.preedit.string isEqual:@"hd"]);
    CHECK([[client.preedit attribute:NSUnderlineStyleAttributeName atIndex:0 effectiveRange:NULL] integerValue] == NSUnderlineStyleSingle);
    CHECK([[client.preedit attribute:NSBackgroundColorAttributeName atIndex:0 effectiveRange:NULL] isEqual:NSColor.clearColor]);
    CHECK([controller handleEvent:candidateKey(kVK_RightArrow, @"") client:client]);
    CHECK([controller handleEvent:candidateKey(kVK_RightArrow, @"") client:client]);
    CHECK([controller handleEvent:candidateKey(kVK_LeftArrow, @"") client:client]);
    CHECK([controller handleEvent:candidateKey(kVK_Space, @" ") client:client]);
    CHECK(engine.chosenIndex == 1 && [client.inserted isEqual:@"嗨"]);

    // Identical labels may correspond to different engine choices.
    engine.state.spelling = @"shi";
    engine.state.candidates = @[@"市", @"市", @"事"];
    [controller syncCandidatesReposition:NO];
    NSInteger second = [panel candidateIdentifierAtLineNumber:1];
    CHECK(second != NSNotFound && [panel selectCandidateWithIdentifier:second]);
    [controller candidateSelected:panel.selectedCandidateString];
    CHECK(engine.chosenIndex == 1 && [client.inserted isEqual:@"市"]);

    engine.state.spelling = @"wo";
    engine.state.candidates = words;
    engine.state.hasNext = YES;
    [controller syncCandidatesReposition:NO];
    CHECK([controller handleEvent:candidateKey(kVK_PageDown, @"") client:client]);
    CHECK(([[controller candidates:client] isEqual:@[@"下一页"]]));
    [controller candidateSelected:[[NSAttributedString alloc] initWithString:@"喔"]];
    CHECK(engine.state.candidates.count == 1 && [client.inserted isEqual:@"市"]);
    selectMenuItem(controller, @selector(toggleCandidateLayout:), client);

    engine.refreshOnChoose = YES;
    CHECK([session handleKey:FluxKeyCharacter character:@"."]);
    CHECK(!session.insertion.length && [session.state.spelling isEqual:@"wo"]);
    CHECK([session.state.candidates isEqual:@[@"更新候选"]]);
    CHECK([session choose:0] == FluxSelectionCommitted);
    CHECK([session.insertion isEqual:@"更新候选。"]);
    [controller syncCandidatesReposition:NO];
}

static void checkCompactPaging(FluxMenuTestController *controller, FluxTestInputClient *client) {
    FluxCandidateTestEngine *engine = [FluxCandidateTestEngine new];
    engine.state = [FluxState new];
    engine.pageSize = preferredCandidateCount();
    FluxSession *session = [[FluxSession alloc] initWithEngine:engine];
    [controller setValue:session forKey:@"session"];
    NSArray *first = @[@"我", @"窝", @"喔"];
    engine.state.spelling = engine.state.marked = @"wo";
    engine.state.candidates = first;
    engine.state.hasNext = YES;
    [controller syncCandidatesReposition:NO];
    IMKCandidates *panel = [controller valueForKey:@"panel"];
    CHECK(panel.panelType == kIMKSingleRowSteppingCandidatePanel);

    for (NSEvent *forward in @[candidateKey(kVK_ANSI_Equal, @"="), candidateKey(kVK_ANSI_Equal, @"+"),
                                candidateKey(kVK_ANSI_KeypadPlus, @"+"), candidateKey(kVK_DownArrow, @""),
                                candidateKey(kVK_PageDown, @"")]) {
        CHECK([controller handleEvent:forward client:client]);
        CHECK(([[controller candidates:client] isEqual:@[@"下一页"]]));
        CHECK([controller handleEvent:forward client:client]); // End of results.
        CHECK(([[controller candidates:client] isEqual:@[@"下一页"]]));
        CHECK([controller handleEvent:candidateKey(kVK_ANSI_Minus, @"-") client:client]);
        CHECK([[controller candidates:client] isEqual:first]);
        CHECK([controller valueForKey:@"panel"] == panel && engine.pageSize == preferredCandidateCount());
        CHECK([engine.state.marked isEqual:@"wo"]);
    }
    CHECK([controller handleEvent:candidateKey(kVK_ANSI_2, @"2") client:client]);
    CHECK(engine.chosenIndex == 1 && [client.inserted isEqual:@"窝"] && !engine.state.spelling.length);
    // The local WeType worker can still be preparing the first page.
    engine.state.spelling = engine.state.marked = @"wo";
    engine.state.awaitingCandidates = YES;
    for (NSString *key in @[@"=", @"+", @"-"])
        CHECK([session handleKey:FluxKeyCharacter character:key] && !session.insertion.length);
    CHECK([session handleKey:FluxKeyRight character:@""] && [engine.state.spelling isEqual:@"wo"]);
    engine.state.awaitingCandidates = NO;
    CHECK([session handleKey:FluxKeyEscape character:@""] && !engine.state.spelling.length);
    for (NSString *key in @[@"=", @"+", @"-"]) CHECK(![session handleKey:FluxKeyCharacter character:key]);
}

@interface FluxTestBadgePanel : NSObject
@property(nonatomic, copy) NSArray<NSNumber *> *lines;
@property(nonatomic, copy) NSDictionary *ids;
@property(nonatomic, copy) NSDictionary<NSNumber *, NSNumber *> *rows;
@property(nonatomic) NSInteger selectedCandidate;
@property(nonatomic, copy) NSAttributedString *selectedCandidateString;
@end
@implementation FluxTestBadgePanel
- (BOOL)isVisible { return NO; }
- (IMKCandidatePanelType)panelType {
    return kIMKSingleRowSteppingCandidatePanel;
}
- (NSInteger)lineNumberForCandidateWithIdentifier:(NSInteger)identifier {
    NSNumber *row = _rows[@(identifier)];
    return row ? row.integerValue : NSNotFound;
}
- (NSInteger)candidateIdentifierAtLineNumber:(NSUInteger)line {
    return line < _lines.count ? _lines[line].integerValue : NSNotFound;
}
- (NSInteger)candidateStringIdentifier:(id)word {
    NSNumber *identifier = _ids[word];
    return identifier ? identifier.integerValue : NSNotFound;
}
@end

// A native row can fit six of nine labels. The badge numbers start over on the next row.
@interface FluxGridFixture : FluxTestBadgePanel
@property(nonatomic) BOOL isExpanded;
@property(nonatomic) NSInteger lineIndexForSelectedCandidate;
@property(nonatomic, copy) NSArray *words;
@end
@implementation FluxGridFixture
- (IMKCandidatePanelType)panelType { return kIMKScrollingGridCandidatePanel; }
- (id)expandableWindowController { return self; }
- (void)expand { self.isExpanded = YES; }
- (void)collapse { self.isExpanded = NO; }
- (void)moveDown:(__unused id)sender { self.lineIndexForSelectedCandidate = 1; }
- (void)moveUp:(__unused id)sender { self.lineIndexForSelectedCandidate = 0; }
- (NSArray *)stringIdentifiersForVisibleItemsInFirstLine {
    return [self.words subarrayWithRange:NSMakeRange(0, 6)];
}
- (id)listView { return self; }
- (NSDictionary *)selectionKeyToCandidateMapping {
    return self.lineIndexForSelectedCandidate == 1
        ? @{@"1": @{@"text": self.words[6]}, @"2": @{@"text": self.words[7]}, @"3": @{@"text": self.words[8]}}
        : @{@"1": @{@"text": self.words[0]}};
}
@end

static void checkGridRouting(FluxMenuTestController *controller, FluxTestInputClient *client) {
    FluxCandidateTestEngine *engine = [FluxCandidateTestEngine new];
    engine.state = [FluxState new];
    engine.pageSize = FluxMaximumEnginePageSize;
    engine.state.spelling = engine.state.marked = @"thhv";
    NSArray *words = @[@"同回话", @"通回话", @"同辉", @"通惠", @"通汇", @"童辉", @"桐辉", @"同晖", @"铜灰"];
    engine.state.hasNext = YES;
    FluxGridFixture *grid = [FluxGridFixture new];
    grid.words = engine.state.candidates = words;
    [controller setValue:[[FluxSession alloc] initWithEngine:engine] forKey:@"session"];
    [controller setValue:grid forKey:@"panel"];
    [controller setValue:words forKey:@"sourcePage"];
    [controller setValue:engine.state.spelling forKey:@"sourceSpelling"];
    [controller setValue:engine.state.selectedPrefix forKey:@"sourcePrefix"];
    [controller setValue:words forKey:@"visible"];
    [controller setValue:words forKey:@"panelData"];
    CHECK([controller handleEvent:candidateKey(kVK_ANSI_7, @"7") client:client]);
    CHECK(!gridEqualKey(candidateKey(kVK_ANSI_Equal, @";")));
    CHECK(!gridEqualKey(candidateKey(kVK_ANSI_A, @"")));
    for (NSString *characters in @[@"=", @""]) {
        NSUInteger inserts = client.insertCount;
        CHECK([controller handleEvent:candidateKey(kVK_ANSI_Equal, characters) client:client]);
        CHECK(grid.isExpanded && [engine.state.spelling isEqual:@"thhv"]);
        CHECK(client.insertCount == inserts && !grid.lineIndexForSelectedCandidate && engine.state.candidates == words);
        [grid collapse];
    }
    CHECK([controller handleEvent:candidateKey(kVK_ANSI_Equal, @"=") client:client]);
    CHECK([controller handleEvent:candidateKey(kVK_ANSI_KeypadPlus, @"+") client:client]);
    CHECK(grid.lineIndexForSelectedCandidate == 1 && engine.state.candidates == words);
    CHECK([controller handleEvent:candidateKey(kVK_UpArrow, @"") client:client]);
    CHECK(!grid.lineIndexForSelectedCandidate && grid.isExpanded);
    CHECK([controller handleEvent:candidateKey(kVK_ANSI_Minus, @"-") client:client]);
    CHECK(!grid.isExpanded);
    CHECK([controller handleEvent:candidateKey(kVK_DownArrow, @"") client:client] && grid.isExpanded);
    CHECK([controller handleEvent:candidateKey(kVK_ANSI_Equal, @"=") client:client]);
    CHECK([controller handleEvent:candidateKey(kVK_ANSI_2, @"2") client:client]);
    CHECK(engine.chosenIndex == 7 && [client.inserted isEqual:words[7]] && !engine.state.spelling.length);
    CHECK([controller valueForKey:@"panel"] == grid);

    engine.state.spelling = engine.state.marked = @"thhv";
    engine.state.candidates = words;
    grid.isExpanded = YES;
    grid.lineIndexForSelectedCandidate = 1;
    [controller setValue:words forKey:@"visible"];
    CHECK([controller handleEvent:candidateKey(kVK_ANSI_Equal, @"=") client:client]);
    CHECK(([engine.state.candidates isEqual:@[@"下一页"]]) && engine.state.spelling.length);
    [controller hideCandidates];
}

static void checkVisibleBadgeMapping(FluxMenuTestController *controller) {
    FluxTestBadgePanel *panel = [FluxTestBadgePanel new];
    id oldPanel = [controller valueForKey:@"panel"];
    NSArray *words = @[@"我", @"窝", @"握"];
    [controller setValue:panel forKey:@"panel"];
    [controller setValue:words forKey:@"visible"];
    [controller setValue:words forKey:@"panelData"];
    panel.ids = @{@"我": @7, @"窝": @8, @"握": @9};
    panel.lines = @[@8, @9];
    CHECK([controller indexForBadge:0] == 1);
    CHECK([controller indexForBadge:1] == 2);
    CHECK([controller indexForBadge:2] == NSNotFound);
    panel.lines = @[@11];
    panel.selectedCandidate = NSNotFound;
    CHECK([controller indexForBadge:0] == 0);
    panel.selectedCandidate = 9;
    panel.selectedCandidateString = [[NSAttributedString alloc] initWithString:@"握"];
    panel.rows = @{@9:@1};
    CHECK([controller indexForBadge:0] == 1 && [controller indexForBadge:1] == 2);
    CHECK([controller indexForBadge:2] == NSNotFound);
    [controller setValue:oldPanel forKey:@"panel"];
    [controller hideCandidates];
}

static void checkCompactDigitEvents(FluxMenuTestController *controller, FluxTestInputClient *client) {
    NSArray *words = @[@"我", @"窝", @"窝", @"握", @"卧", @"沃", @"硪", @"蜗", @"涡"];
    const unsigned short mainKeys[] = {kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
        kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9};
    const unsigned short keypad[] = {kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3,
        kVK_ANSI_Keypad4, kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9};
    FluxCandidateTestEngine *engine = [FluxCandidateTestEngine new];
    engine.state = [FluxState new];
    engine.pageSize = words.count;
    [controller setValue:[[FluxSession alloc] initWithEngine:engine] forKey:@"session"];
    FluxTestBadgePanel *unresolved = [FluxTestBadgePanel new];
    unresolved.selectedCandidate = NSNotFound;
    for (NSUInteger i = 0; i < words.count; ++i) {
        for (NSNumber *key in @[@(mainKeys[i]), @(keypad[i])]) {
            engine.state.spelling = @"wo";
            engine.state.candidates = words;
            [controller syncCandidatesReposition:NO];
            IMKCandidates *realPanel = [controller valueForKey:@"panel"];
            CHECK(realPanel.panelType == kIMKSingleRowSteppingCandidatePanel);
            [realPanel hide];
            [controller setValue:unresolved forKey:@"panel"];
            NSUInteger before = client.insertCount;
            NSEvent *event = candidateKey(key.unsignedShortValue, @(i + 1).stringValue);
            CHECK([controller handleEvent:event client:client]);
            CHECK(client.insertCount == before + 1 && engine.chosenIndex == i && [client.inserted isEqual:words[i]]);
            CHECK(!engine.state.spelling.length && ![controller candidates:client].count);
            [controller setValue:realPanel forKey:@"panel"];
        }
    }
}

static void checkNumbersAcrossClients(FluxMenuTestController *first, FluxMenuTestController *second) {
    FluxCandidateTestEngine *engine = [FluxCandidateTestEngine new];
    engine.pageSize = preferredCandidateCount();
    engine.state = [FluxState new];
    NSArray *words = @[@"5G", @"2号线"];
    FluxMenuTestController *previous = nil;
    __weak IMKCandidates *sharedPanel = nil;
    for (FluxMenuTestController *controller in @[first, second, first]) {
        FluxTestInputClient *client = controller.testClient;
        FluxTestInputClient *oldClient = previous.testClient;
        NSUInteger oldCount = oldClient.insertCount, newCount = client.insertCount;
        [controller startInputForClient:client];
        if (previous) {
            CHECK(oldClient.insertCount == oldCount + 1 && [oldClient.inserted isEqual:@"g"]);
            CHECK(client.insertCount == newCount && ![[previous valueForKey:@"panel"] isVisible]);
        }
        [controller setValue:[[FluxSession alloc] initWithEngine:engine] forKey:@"session"];
        engine.state.spelling = @"g";
        engine.state.candidates = words;
        [controller syncCandidatesReposition:NO];
        IMKCandidates *current = [controller valueForKey:@"panel"];
        CHECK(current && (!previous || current == sharedPanel));
        if (current.panelType == kIMKScrollingGridCandidatePanel && [current respondsToSelector:@selector(setSortingModes:)]) {
            NSArray<NSString *> *modes = FluxGridValue(current, @"sortingModes");
            CHECK(modes.count == 1 && modes.firstObject.length > 0);
        }
        sharedPanel = current;
        if (previous) {
            CHECK(![previous handleEvent:candidateKey(kVK_ANSI_O, @"o") client:oldClient]);
            [previous candidateSelected:[[NSAttributedString alloc] initWithString:@"2号线"]];
            [previous finishInputForClient:oldClient];
            CHECK(![previous candidates:oldClient].count && oldClient.insertCount == oldCount + 1);
        }
        CHECK([[controller candidates:client] isEqual:words] && client.insertCount == newCount);
        previous = controller;
    }
    [first candidateSelected:[[NSAttributedString alloc] initWithString:@"2号线"]];
    CHECK(engine.chosenIndex == 1 && [((FluxTestInputClient *)first.testClient).inserted isEqual:@"2号线"]);
}

static void checkMenu(void) {
    [NSApplication sharedApplication];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setInteger:FluxVendorDoubao forKey:VendorKey];
    [defaults setInteger:FluxSchemeFullPinyin forKey:SchemeKey];
    [defaults setInteger:5 forKey:CandidateCountKey];
    [defaults setBool:YES forKey:ChinesePunctuationKey];
    [defaults setBool:NO forKey:VerticalCandidatesKey];
    NSBundle *bundle = NSBundle.mainBundle;
    IMKServer *server = [[IMKServer alloc] initWithName:[bundle objectForInfoDictionaryKey:@"InputMethodConnectionName"]
                                      bundleIdentifier:bundle.bundleIdentifier];
    CHECK(server);
    FluxMenuTestController *active = [[FluxMenuTestController alloc] initWithServer:server delegate:nil client:nil];
    FluxMenuTestController *other = [[FluxMenuTestController alloc] initWithServer:server delegate:nil client:nil];
    CHECK(active && other);
    // Exercise the single-row fallback on SDKs that also provide the expandable grid.
    active.legacyHorizontal = other.legacyHorizontal = YES;
    FluxTestInputClient *primary = [FluxTestInputClient new];
    primary.bundleIdentifier = @"test.Flux.Primary";
    active.testClient = primary;
    other.testClient = [FluxTestInputClient new];
    [active startInputForClient:active.testClient];
    checkClientShiftRouting(active, other);
    active.configured = NO;

    for (NSMenuItem *item in other.menu.itemArray) CHECK(!item.hasSubmenu);
    selectMenuItem(other, @selector(checkForUpdate:), other.testClient);
    CHECK(active.openedUpdate && !other.openedUpdate);
    selectMenuItem(other, @selector(toggleLanguage:), other.testClient);
    CHECK(englishMode);
    selectMenuItem(other, @selector(togglePunctuation:), other.testClient);
    CHECK(!prefersChinesePunctuation());
    for (NSNumber *count in @[@7, @9, @3, @5]) {
        selectMenuItem(other, @selector(cycleCandidateCount:), other.testClient);
        CHECK(preferredCandidateCount() == count.unsignedIntegerValue);
        CHECK([[active valueForKey:@"candidateCount"] isEqual:count]);
    }
    selectMenuItem(other, @selector(toggleCandidateLayout:), other.testClient);
    CHECK([[active valueForKey:@"verticalCandidates"] boolValue]);
    selectMenuItem(other, @selector(toggleCandidateLayout:), other.testClient);
    CHECK(![[active valueForKey:@"verticalCandidates"] boolValue]);
    selectMenuItem(other, @selector(toggleScheme:), other.testClient);
    CHECK(active.configured && !other.configured && active.commandClient == active.testClient);
    CHECK(active.requestedScheme == FluxSchemeXiaohe && preferredScheme() == FluxSchemeXiaohe);
    active.configured = NO;
    selectMenuItem(other, @selector(toggleVendor:), other.testClient);
    CHECK(active.configured && !other.configured && active.commandClient == active.testClient);
    CHECK(active.requestedVendor == FluxVendorWeType && preferredVendor() == FluxVendorWeType);
    CHECK(active.requestedScheme == FluxSchemeXiaohe);

    checkCandidateNumbers(active, primary);
    checkCompactPaging(active, primary);
    checkVisibleBadgeMapping(active);
    checkCompactDigitEvents(active, primary);
    checkGridRouting(active, primary);
    active.legacyHorizontal = other.legacyHorizontal = NO;
    if (FluxSupportsNativeGrid()) {
        CHECK(active.enginePageSize == FluxMaximumEnginePageSize);
        for (NSMenuItem *item in active.menu.itemArray) CHECK(item.action != @selector(cycleCandidateCount:));
    }
    checkNumbersAcrossClients(active, other);
    [active finishInputForClient:active.testClient];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 4 && strcmp(argv[1], "--verify-update") == 0) {
            NSData *archive = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[2]]];
            NSData *key = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[3]]];
            return FluxVerifyUpdate(archive, key) ? 0 : 1;
        }
        checkShift();
        checkModeHintPosition();
        checkMenu();
        checkInteractiveRecovery();
        puts("Shift tap, menu routing, candidate layout and paging, and WeType recovery passed.");
    }
    return 0;
}
