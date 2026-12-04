#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

#include <stdio.h>
#include <string.h>
#include <sysexits.h>
#include <unistd.h>

static const CFStringRef fluxSourceID = CFSTR("com.astkaasa.inputmethod.FluxPinyin");

static BOOL fluxIsSelected(void) {
    TISInputSourceRef source = TISCopyCurrentKeyboardInputSource();
    if (!source) return NO;
    CFStringRef identifier = TISGetInputSourceProperty(source, kTISPropertyInputSourceID);
    BOOL selected = identifier && CFEqual(identifier, fluxSourceID);
    CFRelease(source);
    return selected;
}

static BOOL prepareInputSource(void) {
    if (!fluxIsSelected()) return YES;
    TISInputSourceRef layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    if (!layout) return NO;
    OSStatus result = TISSelectInputSource(layout);
    CFRelease(layout);
    return result == noErr && !fluxIsSelected();
}

static NSURL *updatePayload(void) {
    return [NSBundle.mainBundle URLForResource:@"FluxPinyin-Update" withExtension:@"zip"];
}

static int runInstallation(NSString **output) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSURL *script = [bundle URLForResource:@"install_macos" withExtension:@"sh"];
    NSURL *update = updatePayload();
    NSURL *payload = update ?: [bundle URLForResource:@"FluxPinyin" withExtension:@"zip"];
    if (!script || !payload) {
        *output = @"安装器内的离线文件不完整。请重新下载整个安装包。";
        return EX_NOINPUT;
    }

    NSError *error = nil;
    NSPipe *log = [NSPipe pipe];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/bash"];
    task.arguments = @[script.path, update ? @"--update-payload" : @"--offline-payload", payload.path];
    task.standardOutput = log;
    task.standardError = log;
    if (![task launchAndReturnError:&error]) {
        *output = error.localizedDescription;
        return EX_OSERR;
    }
    NSData *data = [log.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    *output = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    return task.terminationReason == NSTaskTerminationReasonExit ? task.terminationStatus : EX_OSERR;
}

@interface FluxInstaller : NSObject <NSApplicationDelegate, NSWindowDelegate>
@end

@implementation FluxInstaller {
    NSWindow *_window;
    NSTextField *_heading;
    NSTextField *_detail;
    NSProgressIndicator *_progress;
    NSButton *_primary;
    NSButton *_settings;
    NSButton *_copy;
    NSString *_diagnostic;
    BOOL _updating;
    BOOL _installing;
    BOOL _installed;
}

- (void)applicationDidFinishLaunching:(__unused NSNotification *)notification {
    _updating = updatePayload() != nil;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 426, 205)
                                        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                          backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"流式拼音";
    _window.delegate = self;
    _window.releasedWhenClosed = NO;

    _heading = [NSTextField labelWithString:_updating ? @"更新流式拼音" : @"安装流式拼音"];
    _heading.font = [NSFont systemFontOfSize:20 weight:NSFontWeightSemibold];
    _detail = [NSTextField wrappingLabelWithString:_updating
        ? @"为当前账户更新流式拼音，复用已安装的文字内核。"
        : @"为当前账户安装流式拼音及包内的文字内核。安装过程离线进行，无需管理员密码。"];
    BOOL sameBuild = NO;
    if (_updating) {
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Input Methods/FluxPinyin.app"];
        NSBundle *installed = [NSBundle bundleWithPath:path];
        NSString *current = [installed objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        NSString *target = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        NSString *currentBuild = [installed objectForInfoDictionaryKey:@"CFBundleVersion"];
        sameBuild = [currentBuild isEqualToString:[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"]];
        if (sameBuild) {
            _heading.stringValue = [NSString stringWithFormat:@"已安装 %@", current];
            _detail.stringValue = @"可以关闭此窗口。需要修复宿主时，可点击「重新安装」。";
        } else if (current.length && target.length) {
            _heading.stringValue = [NSString stringWithFormat:@"从 %@ 更新到 %@", current, target];
        }
    }
    _detail.font = [NSFont systemFontOfSize:13];

    _progress = [NSProgressIndicator new];
    _progress.style = NSProgressIndicatorStyleSpinning;
    _progress.controlSize = NSControlSizeSmall;
    _progress.displayedWhenStopped = NO;
    [_progress sizeToFit];
    _copy = [NSButton buttonWithTitle:@"复制错误详情" target:self action:@selector(copyDiagnostic:)];
    _copy.hidden = YES;
    _settings = [NSButton buttonWithTitle:@"打开键盘设置" target:self action:@selector(openKeyboardSettings:)];
    _settings.hidden = YES;
    _primary = [NSButton buttonWithTitle:_updating ? @"更新" : @"安装" target:self action:@selector(installOrFinish:)];
    if (sameBuild) _primary.title = @"重新安装";
    else _primary.keyEquivalent = @"\r";

    NSStackView *buttons = [NSStackView stackViewWithViews:@[_progress, _copy, _settings, _primary]];
    buttons.spacing = 8;
    buttons.alignment = NSLayoutAttributeCenterY;
    buttons.translatesAutoresizingMaskIntoConstraints = NO;
    NSStackView *message = [NSStackView stackViewWithViews:@[_heading, _detail]];
    message.orientation = NSUserInterfaceLayoutOrientationVertical;
    message.alignment = NSLayoutAttributeLeading;
    message.spacing = 9;
    message.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *content = _window.contentView;
    [content addSubview:message];
    [content addSubview:buttons];
    [NSLayoutConstraint activateConstraints:@[
        [message.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24],
        [message.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
        [message.topAnchor constraintEqualToAnchor:content.topAnchor constant:27],
        [_detail.widthAnchor constraintEqualToAnchor:message.widthAnchor],
        [buttons.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24],
        [buttons.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-22],
    ]];
    [_window center];
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)installOrFinish:(__unused id)sender {
    if (_installed) {
        [NSApp terminate:nil];
        return;
    }
    if (_installing) return;
    if (!prepareInputSource()) {
        _detail.stringValue = _updating ? @"请先从菜单栏切换到 ABC，再点击「更新」。"
                                        : @"请先从菜单栏切换到 ABC，再点击「安装」。";
        return;
    }
    _installing = YES;
    _copy.hidden = YES;
    _primary.enabled = NO;
    _heading.stringValue = _updating ? @"正在更新" : @"正在安装";
    _detail.stringValue = @"正在准备文件并注册输入法。";
    [_progress startAnimation:nil];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSString *output = nil;
            int status = runInstallation(&output);
            dispatch_async(dispatch_get_main_queue(), ^{ [self finishWithStatus:status diagnostic:output]; });
        }
    });
}

- (void)finishWithStatus:(int)status diagnostic:(NSString *)output {
    _installing = NO;
    _primary.enabled = YES;
    [_progress stopAnimation:nil];
    _diagnostic = output;
    if (status != EX_OK && status != EX_TEMPFAIL) {
        _heading.stringValue = _updating ? @"更新未完成" : @"安装未完成";
        _detail.stringValue = status == EX_NOINPUT || status == EX_DATAERR
            ? [output stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
            : @"可重试，或复制错误详情以便排查。";
        _copy.hidden = NO;
        _primary.title = @"重试";
        return;
    }
    _installed = YES;
    _settings.hidden = NO;
    _primary.title = @"完成";
    _heading.stringValue = _updating ? @"更新完成" : @"安装完成";
    _detail.stringValue = status == EX_OK
        ? @"从菜单栏选择「流式拼音」，输入 nihao 后按空格试用。"
        : @"需要刷新输入源。请注销再登录。如果列表里没有流式拼音，请在键盘设置里添加。";
    if (status == EX_TEMPFAIL) {
        _primary.keyEquivalent = @"";
        _settings.keyEquivalent = @"\r";
    }
}

- (void)copyDiagnostic:(__unused id)sender {
    NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
    [pasteboard clearContents];
    [pasteboard setString:_diagnostic ?: @"" forType:NSPasteboardTypeString];
}

- (void)openKeyboardSettings:(__unused id)sender {
    NSURL *settings = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.Keyboard-Settings.extension?InputSources"];
    [NSWorkspace.sharedWorkspace openURL:settings];
}

- (BOOL)windowShouldClose:(__unused NSWindow *)window { return !_installing; }

- (NSApplicationTerminateReply)applicationShouldTerminate:(__unused NSApplication *)sender {
    return _installing ? NSTerminateCancel : NSTerminateNow;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(__unused NSApplication *)sender { return YES; }
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 2 && strcmp(argv[1], "--install") == 0) {
            if (!prepareInputSource()) {
                fputs("请先切换到 ABC，再运行安装。\n", stderr);
                return EX_UNAVAILABLE;
            }
            NSString *output = nil;
            int status = runInstallation(&output);
            if (output.length) fputs(output.UTF8String, status == EX_OK ? stdout : stderr);
            return status;
        }
        NSApplication *app = NSApplication.sharedApplication;
        FluxInstaller *delegate = [FluxInstaller new];
        app.delegate = delegate;
        [app run];
    }
    return EX_OK;
}
