#import "../macos/NativeGrid.h"
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

#include <stdio.h>
#include <string.h>
#include <unistd.h>

static NSString *const FluxInputSourceID = @"com.astkaasa.inputmethod.FluxPinyin";
static NSString *const ApplePinyinID = @"com.apple.inputmethod.SCIM.ITABC";
enum { SourceNotEnabled = 77 };

static void pump(NSTimeInterval seconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (deadline.timeIntervalSinceNow > 0) {
        NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:deadline
                                              inMode:NSDefaultRunLoopMode dequeue:YES];
        if (event) [NSApp sendEvent:event];
    }
}

static TISInputSourceRef copySource(NSString *identifier, BOOL includeDisabled) {
    NSDictionary *properties = @{(__bridge NSString *)kTISPropertyInputSourceID: identifier};
    for (NSInteger attempt = 0; attempt < 20; ++attempt) {
        CFArrayRef sources = TISCreateInputSourceList((__bridge CFDictionaryRef)properties, includeDisabled);
        TISInputSourceRef source = NULL;
        if (sources && CFArrayGetCount(sources)) {
            source = (TISInputSourceRef)CFRetain(CFArrayGetValueAtIndex(sources, 0));
        }
        if (sources) CFRelease(sources);
        if (source) return source;
        pump(0.1);
    }
    return NULL;
}

static void sendKey(CGKeyCode key, CGEventFlags modifiers) {
    for (int down = 1; down >= 0; --down) {
        CGEventRef event = CGEventCreateKeyboardEvent(NULL, key, down != 0);
        if (!event) break;
        CGEventSetFlags(event, modifiers);
        CGEventPostToPid(getpid(), event);
        CFRelease(event);
    }
    pump(0.05);
}

static BOOL matches(NSTextView *text, NSString *expected, BOOL marked) {
    if ([text.string isEqualToString:expected] && text.hasMarkedText == marked) return YES;
    fprintf(stderr, "Expected %s with marked=%d, received %s with marked=%d\n",
            expected.UTF8String, marked, text.string.UTF8String, text.hasMarkedText);
    return NO;
}

// Match the Flux panel at this editor's caret. Ignore unrelated windows and ambiguous matches.
static CGFloat fluxPanelHeight(NSTextView *text) {
    NSRect caret = [text firstRectForCharacterRange:text.selectedRange actualRange:NULL];
    CGFloat desktopTop = NSMaxY(NSScreen.screens.firstObject.frame);
    CGFloat top = desktopTop - NSMaxY(caret), bottom = desktopTop - NSMinY(caret);
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly |
        kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    CGFloat height = 0;
    for (NSDictionary *info in windows) {
        CGRect rect;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &rect)) continue;
        if (CGRectGetWidth(rect) < 30 || CGRectGetHeight(rect) < 12 ||
            NSMinX(caret) < CGRectGetMinX(rect) - 30 || NSMinX(caret) > CGRectGetMaxX(rect) + 30 ||
            MIN(fabs(CGRectGetMinY(rect) - bottom), fabs(CGRectGetMaxY(rect) - top)) > 35) continue;
        pid_t pid = [info[(id)kCGWindowOwnerPID] intValue];
        NSString *owner = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleIdentifier;
        if (![owner isEqual:FluxInputSourceID] && ![owner.lowercaseString hasPrefix:@"com.apple.textinput"] &&
            ![owner.lowercaseString hasPrefix:@"com.apple.inputmethodkit"]) continue;
        if (height > 0) return 0;
        height = CGRectGetHeight(rect);
    }
    return height;
}

static BOOL editorReady(NSTextView *text, NSString *source) {
    return NSApp.isActive && text.window.isKeyWindow && text.window.firstResponder == text &&
           [text.inputContext.selectedKeyboardInputSource isEqual:source];
}

static BOOL waitUntil(NSTimeInterval seconds, BOOL (^condition)(void)) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + seconds;
    while (!condition()) {
        if (NSProcessInfo.processInfo.systemUptime >= deadline) return NO;
        pump(0.02);
    }
    return YES;
}

static BOOL hasSpelling(NSTextView *text, NSString *expected) {
    if (!text.hasMarkedText || !NSEqualRanges(text.markedRange, NSMakeRange(0, text.string.length))) return NO;
    return [text.string isEqualToString:expected];
}

static BOOL checkWindowRoundTrip(NSTextView *first, NSTextView *second) {
    BOOL passed = YES;
    for (NSTextView *editor in @[first, second, first]) {
        NSTextView *other = editor == first ? second : first;
        NSString *untouched = other.string.copy;
        NSString *prefix = editor.string.copy;
        [editor.window makeKeyAndOrderFront:nil];
        [editor.window makeFirstResponder:editor];
        // Only focus the window; reselecting Flux here would mask the regression.
        if (!waitUntil(2, ^BOOL{ return editorReady(editor, FluxInputSourceID); })) {
            fprintf(stderr, "Window %s did not become the Flux text client (source=%s)\n",
                    editor == first ? "A" : "B", editor.inputContext.selectedKeyboardInputSource.UTF8String ?: "unknown");
            passed = NO;
            continue;
        }
        sendKey(kVK_ANSI_W, 0);
        BOOL marked = waitUntil(2, ^BOOL{
            return editor.hasMarkedText && [editor.string isEqual:[prefix stringByAppendingString:@"w"]] &&
                NSEqualRanges(editor.markedRange, NSMakeRange(prefix.length, 1));
        });
        BOOL panel = marked && waitUntil(2, ^BOOL{ return fluxPanelHeight(editor) > 0; });
        if (marked) sendKey(kVK_Space, 0);
        BOOL committed = marked && waitUntil(2, ^BOOL{
            if (editor.hasMarkedText || ![editor.string hasPrefix:prefix]) return NO;
            NSString *word = [editor.string substringFromIndex:prefix.length];
            return [word rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0x3400, 0xA000 - 0x3400)]].location != NSNotFound;
        });
        fprintf(stderr, "window %s: marked=%d, panel=%d, committed=%d\n", editor == first ? "A" : "B", marked, panel, committed);
        passed &= panel && committed && [other.string isEqual:untouched] && !other.hasMarkedText;
        if (editor.hasMarkedText) sendKey(kVK_Escape, 0);
    }
    return passed;
}

static int runDesktopCheck(BOOL applePinyin) {
    @autoreleasepool {
        NSString *identifier = applePinyin ? ApplePinyinID : FluxInputSourceID;
        NSApplication *app = NSApp;
        TISInputSourceRef original = TISCopyCurrentKeyboardInputSource();
        TISInputSourceRef source = copySource(identifier, YES);
        if (!source) {
            fprintf(stderr, "%s was not registered\n", identifier.UTF8String);
            if (original) CFRelease(original);
            return 1;
        }
        OSStatus enabledStatus = TISEnableInputSource(source);
        TISInputSourceRef enabled = copySource(identifier, NO);
        if (!enabled) {
            CFStringRef type = TISGetInputSourceProperty(source, kTISPropertyInputSourceType);
            NSString *typeName = (__bridge NSString *)type;
            fprintf(stderr, "%s is registered (%s) but absent from enabled sources (enable status %d)\n",
                    identifier.UTF8String, typeName.UTF8String ?: "unknown", (int)enabledStatus);
            CFRelease(source);
            if (original) CFRelease(original);
            return SourceNotEnabled;
        }
        CFRelease(source);
        source = enabled;
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 430, 200)
                                                       styleMask:NSWindowStyleMaskTitled
                                                         backing:NSBackingStoreBuffered defer:NO];
        window.releasedWhenClosed = NO;
        NSTextView *text = [[NSTextView alloc] initWithFrame:window.contentView.bounds];
        window.contentView = text;
        [window center];
        NSWindow *secondWindow = nil;
        NSTextView *second = nil;
        if (!applePinyin) {
            // Give B a real editing context before Flux is chosen in A.
            secondWindow = [[NSWindow alloc] initWithContentRect:NSOffsetRect(window.frame, 90, -60)
                styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
            secondWindow.releasedWhenClosed = NO;
            second = [[NSTextView alloc] initWithFrame:secondWindow.contentView.bounds];
            secondWindow.contentView = second;
            [secondWindow makeKeyAndOrderFront:nil];
            [secondWindow makeFirstResponder:second];
            [app activateIgnoringOtherApps:YES];
            if (!waitUntil(2, ^BOOL{
                return app.isActive && secondWindow.isKeyWindow && secondWindow.firstResponder == second &&
                    second.inputContext.selectedKeyboardInputSource.length > 0;
            })) {
                fprintf(stderr, "Unable to establish the initial text context in window B\n");
                [secondWindow close];
                [window close];
                CFRelease(source);
                if (original) CFRelease(original);
                return 78;
            }
        }
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:text];
        [app activateIgnoringOtherApps:YES];
        for (NSInteger attempt = 0; attempt < 20 && (!app.isActive || !window.isKeyWindow); ++attempt) {
            pump(0.05);
        }
        if (!app.isActive || !window.isKeyWindow) {
            fprintf(stderr, "The desktop test editor could not become the frontmost window\n");
            [secondWindow close];
            [window close];
            CFRelease(source);
            if (original) CFRelease(original);
            return 78;
        }
        NSTextInputContext *context = text.inputContext;
        [context activate];
        OSStatus selectedStatus = TISSelectInputSource(source);
        if (selectedStatus != noErr && [context.keyboardInputSources containsObject:identifier]) {
            context.selectedKeyboardInputSource = identifier;
            pump(0.2);
        }
        if (selectedStatus != noErr && ![context.selectedKeyboardInputSource isEqual:identifier]) {
            CFBooleanRef enabled = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled);
            CFBooleanRef selectable = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsSelectCapable);
            fprintf(stderr, "%s selection failed (%d, enabled=%d, selectable=%d)\n",
                    identifier.UTF8String, (int)selectedStatus, enabled && CFBooleanGetValue(enabled),
                    selectable && CFBooleanGetValue(selectable));
            [secondWindow close];
            [window close];
            CFRelease(source);
            if (original) CFRelease(original);
            return 1;
        }
        [text.inputContext activate];
        pump(0.6);
        fprintf(stdout, "%s test editor: active=%d, key window=%d, context source=%s, event posting=%d\n",
                identifier.UTF8String, app.isActive, window.isKeyWindow,
                context.selectedKeyboardInputSource.UTF8String ?: "unavailable", CGPreflightPostEventAccess());
        // A checked input source can outlive its host. Observe the process that
        // was serving the editor before the first key, as well as the marked text.
        BOOL firstKeyHealthy = YES;
        if (!applePinyin) {
            NSArray<NSRunningApplication *> *hosts = [NSRunningApplication runningApplicationsWithBundleIdentifier:FluxInputSourceID];
            NSRunningApplication *host = hosts.count == 1 ? hosts.firstObject : nil;
            sendKey(kVK_ANSI_N, 0);
            firstKeyHealthy = waitUntil(2, ^BOOL{
                return !host.terminated && editorReady(text, identifier) && hasSpelling(text, @"n") &&
                    fluxPanelHeight(text) > 0;
            });
            if (!host) {
                // Some systems launch the host lazily on the first key.
                NSArray *running = [NSRunningApplication runningApplicationsWithBundleIdentifier:FluxInputSourceID];
                if (running.count == 1) host = running.firstObject;
            }
            pump(0.3);
            firstKeyHealthy = firstKeyHealthy && host && !host.terminated && hasSpelling(text, @"n") && fluxPanelHeight(text) > 0;
            if (!firstKeyHealthy) fprintf(stderr, "Flux first key: hosts before=%lu pid=%d exited=%d marked=%d panel=%.0f pt\n",
                (unsigned long)hosts.count, host.processIdentifier, host.terminated, text.hasMarkedText, fluxPanelHeight(text));
        } else {
            sendKey(kVK_ANSI_N, 0);
        }
        sendKey(kVK_ANSI_I, 0);
        sendKey(kVK_ANSI_H, 0);
        sendKey(kVK_ANSI_A, 0);
        sendKey(kVK_ANSI_O, 0);
        BOOL full = applePinyin ? text.hasMarkedText : matches(text, @"nihao", YES);
        sendKey(kVK_Space, 0);
        BOOL committed = matches(text, @"你好", NO);
        if (applePinyin) {
            if (original) {
                TISSelectInputSource(original);
                CFRelease(original);
            }
            [window close];
            CFRelease(source);
            fprintf(stdout, "Apple Pinyin test: marked=%d, committed=%d\n", full, committed);
            return (full && committed) ? 0 : 1;
        }
        sendKey(kVK_ANSI_P, kCGEventFlagMaskControl | kCGEventFlagMaskShift);
        sendKey(kVK_ANSI_N, 0);
        sendKey(kVK_ANSI_I, 0);
        sendKey(kVK_ANSI_H, 0);
        sendKey(kVK_ANSI_C, 0);
        BOOL xiaohe = matches(text, @"你好nihc", YES);
        sendKey(kVK_ANSI_1, 0);
        BOOL selected = matches(text, @"你好你好", NO);
        sendKey(kVK_ANSI_W, 0);
        sendKey(kVK_ANSI_O, 0);
        BOOL compact = matches(text, @"你好你好wo", YES);
        sendKey(kVK_ANSI_2, 0);
        NSString *compactResult = [text.string copy];
        compact = compact && !text.hasMarkedText && [compactResult hasPrefix:@"你好你好"] &&
            compactResult.length > 4 &&
            [compactResult rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"wo2"]].location == NSNotFound;
        sendKey(kVK_ANSI_W, 0);
        sendKey(kVK_ANSI_O, 0);
        NSString *marked = [compactResult stringByAppendingString:@"wo"];
        __block CGFloat rowHeight = 0;
        BOOL browsing = waitUntil(2, ^BOOL{
            rowHeight = fluxPanelHeight(text);
            return rowHeight > 0 && text.hasMarkedText && [text.string isEqual:marked];
        });
        BOOL requireGrid = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 || FluxSupportsNativeGrid();
        if (requireGrid && !FluxSupportsNativeGrid())
            fprintf(stderr, "This system did not expose the native disclosure interface.\n");
        // A second '=' can mask the first leaking into the document. Cancel after
        // exactly one press and verify the entire original text, including its suffix.
        if (requireGrid) {
            sendKey(kVK_ANSI_Equal, 0);
            BOOL (^gridAtMarkedText)(void) = ^BOOL{
                return NSEqualRanges(text.markedRange, NSMakeRange(compactResult.length, 2)) &&
                    [text.string isEqual:marked] &&
                    fluxPanelHeight(text) > rowHeight * 1.5;
            };
            BOOL firstExpanded = waitUntil(1, gridAtMarkedText);
            // Check again after animation; a transient window cannot receive the next key.
            pump(0.4);
            firstExpanded = firstExpanded && gridAtMarkedText();
            sendKey(kVK_Escape, 0);
            BOOL cancelledCleanly = waitUntil(1, ^BOOL{
                return !text.hasMarkedText && [text.string isEqual:compactResult];
            });
            browsing &= firstExpanded && cancelledCleanly;
            if (!firstExpanded || !cancelledCleanly)
                fprintf(stderr, "First '=' followed by Escape: expanded=%d, original text restored=%d\n",
                        firstExpanded, cancelledCleanly);
            sendKey(kVK_ANSI_W, 0);
            sendKey(kVK_ANSI_O, 0);
            browsing &= waitUntil(2, ^BOOL{
                return [text.string isEqual:marked] && text.hasMarkedText && fluxPanelHeight(text) > 0;
            });
        }
        const struct { CGKeyCode code; CGEventFlags flags; } pageKeys[] = {
            {kVK_ANSI_Equal, 0}, {kVK_ANSI_Equal, 0}, {kVK_ANSI_Equal, kCGEventFlagMaskShift},
            {kVK_RightArrow, 0}, {kVK_DownArrow, 0}, {kVK_LeftArrow, 0}, {kVK_UpArrow, 0}
        };
        for (size_t i = 0; i < sizeof(pageKeys) / sizeof(pageKeys[0]); ++i) {
            sendKey(pageKeys[i].code, pageKeys[i].flags);
            BOOL expectedPanel = waitUntil(1, ^BOOL{
                CGFloat height = fluxPanelHeight(text);
                BOOL sizeMatches = requireGrid ? height > rowHeight * 1.5 : height > 0 && height <= rowHeight * 1.5;
                return [text.string isEqual:marked] && text.hasMarkedText && sizeMatches;
            });
            if (!expectedPanel) fprintf(stderr, "Navigation step %zu, initial %.0f pt, actual %.0f pt, marked=%d\n",
                i + 1, rowHeight, fluxPanelHeight(text), text.hasMarkedText);
            browsing &= expectedPanel;
        }
        sendKey(kVK_ANSI_2, 0);
        NSString *prefix = [text.string copy];
        BOOL pagedSelection = browsing && !text.hasMarkedText && [prefix hasPrefix:compactResult] && prefix.length > compactResult.length &&
            [prefix rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"wo2"]].location == NSNotFound;
        BOOL windowRoundTrip = checkWindowRoundTrip(text, second);
        [secondWindow close];
        prefix = text.string.copy;
        sendKey(kVK_ANSI_N, 0);
        sendKey(kVK_ANSI_I, 0);
        NSString *remaining = [prefix stringByAppendingString:@"ni"];
        BOOL beforeSwitch = matches(text, remaining, YES);
        BOOL switched = NO;
        if (original) {
            if (TISSelectInputSource(original) == noErr) {
                pump(0.4);
                switched = matches(text, remaining, NO);
            } else {
                fprintf(stderr, "Unable to return to the original input source\n");
            }
            CFRelease(original);
        }
        [window close];
        CFRelease(source);
        return (firstKeyHealthy && full && committed && xiaohe && selected && compact && pagedSelection && windowRoundTrip && beforeSwitch && switched) ? 0 : 1;
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        BOOL applePinyin = NO;
        NSString *statusPath = nil;
        for (int index = 1; index < argc; ++index) {
            if (strcmp(argv[index], "--apple-pinyin") == 0) {
                applePinyin = YES;
            } else if (strcmp(argv[index], "--status-file") == 0 && index + 1 < argc) {
                statusPath = [NSString stringWithUTF8String:argv[++index]];
            } else {
                return 2;
            }
        }
        NSApplication *app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        __block int result = 1;
        // IMK and AppKit can deliver replies on the main dispatch queue. Start
        // from a run-loop timer so the event pump can service that queue.
        [NSTimer scheduledTimerWithTimeInterval:0 repeats:NO block:^(__unused NSTimer *timer) {
            result = runDesktopCheck(applePinyin);
            if (statusPath) {
                NSString *status = [NSString stringWithFormat:@"%d\n", result];
                if (![status writeToFile:statusPath atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
                    fprintf(stderr, "Unable to write the desktop test status\n");
                    result = 1;
                }
            }
            [app stop:nil];
            [app postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint
                                       modifierFlags:0 timestamp:0 windowNumber:0 context:nil
                                             subtype:0 data1:0 data2:0] atStart:NO];
        }];
        [app run];
        return result;
    }
}
