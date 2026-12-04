#import "WeTypeEngine.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

static NSString *stringValue(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static NSTimeInterval nativeStartupTimeout(void) {
#if defined(__x86_64__)
    int translated = 0;
    size_t length = sizeof(translated);
    if (sysctlbyname("sysctl.proc_translated", &translated, &length, NULL, 0) == 0 && translated) {
        return 30.0;
    }
#endif
    // The worker allows its user dictionary up to 15 seconds after loading the image.
    return 18.0;
}

@implementation FluxWeTypeEngine {
    NSString *_executable;
    NSArray<NSString *> *_arguments;
    NSTask *_process;
    NSFileHandle *_input;
    NSFileHandle *_output;
    NSMutableData *_buffer;
    NSUInteger _sequence;
    NSInteger _revision;
    NSUInteger _page;
    NSArray<NSString *> *_results;
    FluxState *_state;
    BOOL _configured;
    BOOL _selectionRefreshed;
    BOOL _diagnostics;
    FluxScheme _configuredScheme;
}

@synthesize state = _state;
@synthesize pageSize = _pageSize;

- (BOOL)isAvailable {
    return _executable.isAbsolutePath && [NSFileManager.defaultManager isExecutableFileAtPath:_executable];
}

- (BOOL)isConnected { return _process.running && _configured; }

- (instancetype)initWithBridge:(NSString *)executable {
    return [self initWithBridge:executable arguments:@[]];
}

- (instancetype)initWithBridge:(NSString *)executable arguments:(NSArray<NSString *> *)arguments {
    if ((self = [super init])) {
        _executable = [executable copy];
        _arguments = [arguments copy];
        _diagnostics = [NSProcessInfo.processInfo.environment[@"FLUX_WETYPE_DIAGNOSTICS"] boolValue];
        _state = [FluxState new];
        _pageSize = FluxDefaultPageSize;
        _buffer = [NSMutableData new];
    }
    return self;
}

- (void)disconnect {
    if (_process.running) [_process terminate];
    [_input closeFile];
    [_output closeFile];
    _input = nil;
    _output = nil;
    _process = nil;
    _configured = NO;
    _buffer.length = 0;
    _results = @[];
    _page = 0;
    _state = [FluxState new];
}

- (void)dealloc {
    [self disconnect];
}

- (NSDictionary *)readBefore:(NSTimeInterval)deadline {
    while (NSProcessInfo.processInfo.systemUptime < deadline) {
        const void *newline = _buffer.length ? memchr(_buffer.bytes, '\n', _buffer.length) : NULL;
        if (newline) {
            NSUInteger length = (const unsigned char *)newline - (const unsigned char *)_buffer.bytes;
            NSData *line = [_buffer subdataWithRange:NSMakeRange(0, length)];
            [_buffer replaceBytesInRange:NSMakeRange(0, length + 1) withBytes:NULL length:0];
            id reply = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
            return [reply isKindOfClass:NSDictionary.class] ? reply : nil;
        }
        int wait = (int)((deadline - NSProcessInfo.processInfo.systemUptime) * 1000);
        if (wait < 1) return nil;
        struct pollfd readReady = {.fd = _output.fileDescriptor, .events = POLLIN};
        int ready = poll(&readReady, 1, wait);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0 || !(readReady.revents & POLLIN)) return nil;
        unsigned char bytes[4096];
        ssize_t size = read(readReady.fd, bytes, sizeof(bytes));
        if (size <= 0 || _buffer.length + (NSUInteger)size > 256 * 1024) return nil;
        [_buffer appendBytes:bytes length:(NSUInteger)size];
    }
    return nil;
}

- (BOOL)connectWithError:(NSError **)error {
    if (_process.running) return YES;
    if (_process) [self disconnect];
    if (!self.available) {
        if (error) *error = FluxError(@"请安装内置微信原版内核的离线安装包。");
        return NO;
    }

    NSTask *task = [NSTask new];
    NSPipe *toProcess = [NSPipe pipe];
    NSPipe *fromProcess = [NSPipe pipe];
    task.executableURL = [NSURL fileURLWithPath:_executable];
    task.arguments = _arguments;
    task.standardInput = toProcess;
    task.standardOutput = fromProcess;
    task.standardError = _diagnostics ? NSFileHandle.fileHandleWithStandardError : NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:error]) return NO;
    _process = task;
    _input = toProcess.fileHandleForWriting;
    _output = fromProcess.fileHandleForReading;
    fcntl(_input.fileDescriptor, F_SETNOSIGPIPE, 1);
    int flags = fcntl(_input.fileDescriptor, F_GETFL);
    if (flags >= 0) fcntl(_input.fileDescriptor, F_SETFL, flags | O_NONBLOCK);
    NSTimeInterval startup = _arguments.count ? nativeStartupTimeout() : 2.5;
    NSDictionary *ready = [self readBefore:NSProcessInfo.processInfo.systemUptime + startup];
    if (![ready[@"event"] isEqual:@"ready"] || ![ready[@"protocol"] isEqual:@1]) {
        if (_diagnostics) {
            NSLog(@"WeType ready response: %@ (worker running=%d)", ready, _process.running);
            if (!_process.running) NSLog(@"WeType worker exit status: %d", _process.terminationStatus);
        }
        [self disconnect];
        if (error) *error = FluxError(@"本机微信内核启动超时或载入失败。");
        return NO;
    }
    return YES;
}

- (void)showPage {
    NSUInteger start = _page * _pageSize;
    NSUInteger size = MIN(_pageSize, _results.count - start);
    _state.candidates = [_results subarrayWithRange:NSMakeRange(start, size)] ?: @[];
    _state.hasPrevious = _page != 0;
    _state.hasNext = start + size < _results.count;
}

- (void)setPageSize:(NSUInteger)pageSize {
    if (!pageSize || pageSize > FluxMaximumEnginePageSize || _pageSize == pageSize) return;
    _pageSize = pageSize;
    _page = 0;
    [self showPage];
}

- (BOOL)execute:(NSString *)operation fields:(NSDictionary *)fields {
    if (!_process.running) {
        [self disconnect];
        return NO;
    }
    NSMutableDictionary *request = [fields mutableCopy] ?: [NSMutableDictionary dictionary];
    request[@"op"] = operation;
    request[@"session"] = @1;
    request[@"epoch"] = @1;
    NSNumber *sequence = @(++_sequence);
    request[@"seq"] = sequence;
    NSMutableData *command = [[NSJSONSerialization dataWithJSONObject:request options:0 error:nil] mutableCopy];
    [command appendBytes:"\n" length:1];
    // This small message fits in the pipe's atomic write size. There is only
    // one outstanding request on each bridge.
    ssize_t written;
    do {
        written = write(_input.fileDescriptor, command.bytes, command.length);
    } while (written < 0 && errno == EINTR);
    if (written != (ssize_t)command.length) {
        [self disconnect];
        return NO;
    }

    // A cached page can require replay of up to twelve earlier keys before
    // the original worker answers a new composition or a selection.
    NSTimeInterval allowance = self.replyBudget ?: (_arguments.count ? 1.0 : 0.18);
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + allowance;
    NSDictionary *reply;
    do {
        reply = [self readBefore:deadline];
    } while (reply && ![reply[@"seq"] isEqual:sequence]);
    if (!reply || ![reply[@"session"] isEqual:@1]) {
        if (_diagnostics) NSLog(@"WeType %@ received no reply (worker running=%d)", operation, _process.running);
        [self disconnect];
        return NO;
    }
    if (reply[@"error"]) {
        if (_diagnostics) NSLog(@"WeType %@: %@", operation, reply[@"error"]);
        return NO;
    }
    _state.spelling = stringValue(reply[@"preedit"]);
    _state.selectedPrefix = stringValue(reply[@"selected_prefix"]);
    _state.marked = reply[@"display_preedit"] ? stringValue(reply[@"display_preedit"]) : _state.spelling;
    NSMutableString *commit = [NSMutableString string];
    NSMutableArray *results = [NSMutableArray array];
    if ([reply[@"commits"] isKindOfClass:NSArray.class]) {
        for (id part in reply[@"commits"]) [commit appendString:stringValue(part)];
    }
    if ([reply[@"candidates"] isKindOfClass:NSArray.class]) {
        for (id candidate in reply[@"candidates"]) [results addObject:stringValue(candidate)];
    }
    _revision = [reply[@"revision"] integerValue];
    _selectionRefreshed = [reply[@"selection_refreshed"] boolValue];
    _state.commit = commit;
    _results = results;
    _page = 0;
    [self showPage];
    return YES;
}

- (BOOL)beginWithScheme:(FluxScheme)scheme error:(NSError **)error {
    if (![self connectWithError:error]) return NO;
    if (_configured && _configuredScheme == scheme) {
        if (!_state.spelling.length && !_state.candidates.count && !_state.commit.length) return YES;
        if ([self execute:@"reset" fields:nil]) return YES;
    } else if ([self execute:@"reconfigure" fields:@{@"double_scheme": scheme == FluxSchemeXiaohe ? @3 : @0,
                                                     @"emoji_recommend": @0, @"v_mode": @0}]) {
        _configured = YES;
        _configuredScheme = scheme;
        return YES;
    }
    if (error) *error = FluxError(@"微信内核无法初始化当前拼音方案。");
    return NO;
}

- (BOOL)typeKey:(NSString *)key {
    if (_state.spelling.length >= FluxCompositionLimit) return NO;
    return [self execute:@"key" fields:@{@"key": key}];
}

- (BOOL)deleteBackward {
    return _state.spelling.length && [self execute:@"backspace" fields:nil];
}

- (FluxSelectionResult)choose:(NSUInteger)index {
    if (index >= _state.candidates.count) return FluxSelectionFailed;
    NSString *spelling = _state.spelling;
    NSString *marked = _state.marked;
    if (![self execute:@"select" fields:@{@"index": @(_page * _pageSize + index), @"revision": @(_revision)}]) {
        return FluxSelectionFailed;
    }
    if (!_state.commit.length && (_selectionRefreshed || ([_state.spelling isEqualToString:spelling] &&
                                                         [_state.marked isEqualToString:marked]))) return FluxSelectionRefreshed;
    return FluxSelectionCommitted;
}

- (BOOL)movePage:(NSInteger)direction {
    if (direction > 0 && _state.hasNext) ++_page;
    else if (direction < 0 && _state.hasPrevious) --_page;
    else return NO;
    _state.commit = @"";
    [self showPage];
    return YES;
}

- (void)reset {
    if (_process.running) [self execute:@"reset" fields:nil];
    _state = [FluxState new];
    _results = @[];
    _page = 0;
}
@end

@implementation FluxInteractiveWeTypeEngine {
    FluxWeTypeEngine *(^_factory)(void);
    FluxWeTypeEngine *_live;
    FluxState *_pending;
    FluxScheme _scheme;
    NSUInteger _generation;
    BOOL _warming;
    NSUInteger _warmFailures;
}

@synthesize pageSize = _pageSize;

- (instancetype)initWithFactory:(FluxWeTypeEngine *(^)(void))factory {
    if ((self = [super init])) {
        _factory = [factory copy];
        _pending = [FluxState new];
        _pageSize = FluxDefaultPageSize;
    }
    return self;
}

- (FluxState *)state { return _live ? _live.state : _pending; }

- (void)setPageSize:(NSUInteger)pageSize {
    _pageSize = pageSize;
    _live.pageSize = pageSize;
}

- (void)warm:(FluxWeTypeEngine *)engine replaying:(NSString *)previous commits:(NSString *)commits {
    if (_warming || _live) return;
    _warming = YES;
    NSUInteger generation = _generation;
    FluxScheme scheme = _scheme;
    NSString *spelling = _pending.spelling;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ready = previous.length ? engine.connected : [engine beginWithScheme:scheme error:nil];
        NSUInteger start = previous.length;
        NSMutableString *insertions = [commits mutableCopy];
        if (ready && ![spelling hasPrefix:previous]) {
            [engine reset];
            ready = engine.connected;
            start = 0;
            [insertions setString:@""];
        }
        for (NSUInteger i = start; ready && i < spelling.length; ++i) {
            ready = [engine typeKey:[spelling substringWithRange:NSMakeRange(i, 1)]];
            if (ready && engine.state.commit.length) [insertions appendString:engine.state.commit];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_warming = NO;
            if (generation != self->_generation) {
                [self warm:engine replaying:@"" commits:@""];
                return;
            }
            if (!ready) {
                if (++self->_warmFailures < 3 && self->_pending.spelling.length) {
                    self->_warming = YES;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
                        self->_warming = NO;
                        if (self->_pending.spelling.length || generation != self->_generation) {
                            [self warm:self->_factory() replaying:@"" commits:@""];
                        }
                    });
                } else {
                    self->_pending.awaitingCandidates = NO;
                    self->_pending.commit = @""; // Any fallback text was delivered with its key event.
                    if (self.didRecover && self->_pending.spelling.length) self.didRecover();
                }
                return;
            }
            if (![self->_pending.spelling isEqualToString:spelling]) {
                [self warm:engine replaying:spelling commits:insertions];
                return;
            }
            engine.pageSize = self->_pageSize;
            engine.replyBudget = 0.020;
            engine.state.commit = insertions;
            self->_live = engine;
            self->_pending = [FluxState new];
            self->_warmFailures = 0;
            if (self.didRecover) self.didRecover();
        });
    });
}

- (BOOL)beginWithScheme:(FluxScheme)scheme error:(NSError **)error {
    if ((_live.connected || _warming) && _scheme == scheme) return YES;
    FluxWeTypeEngine *engine = _live ?: (_warming ? nil : _factory());
    if (engine && !engine.available) {
        if (error) *error = FluxError(@"请安装内置微信原版内核的离线安装包。");
        return NO;
    }
    _live = nil;
    _pending = [FluxState new];
    _scheme = scheme;
    ++_generation;
    _warmFailures = 0;
    if (engine) {
        engine.replyBudget = 0;
        [self warm:engine replaying:@"" commits:@""];
    }
    return YES;
}

- (void)resumeWithSpelling:(NSString *)spelling {
    _live = nil;
    _pending.spelling = spelling;
    _pending.marked = spelling;
    _pending.commit = @"";
    _pending.awaitingCandidates = spelling.length > 0;
    if (!_warming) {
        if (_warmFailures >= 3) _warmFailures = 0;
        [self warm:_factory() replaying:@"" commits:@""];
    }
}

- (BOOL)typeKey:(NSString *)key {
    NSString *previous = self.state.spelling;
    if (_live && [_live typeKey:key]) return YES;
    if (_live.connected) return NO;
    BOOL replayable = [previous rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz'"].invertedSet].location == NSNotFound;
    [self resumeWithSpelling:replayable ? [previous stringByAppendingString:key] : key];
    if (!replayable) _pending.commit = previous;
    return YES;
}

- (BOOL)deleteBackward {
    NSString *previous = self.state.spelling;
    if (!previous.length) return NO;
    if (_live && [_live deleteBackward]) return YES;
    if (_live.connected) return NO;
    NSRange last = [previous rangeOfComposedCharacterSequenceAtIndex:previous.length - 1];
    NSString *remaining = [previous substringToIndex:last.location];
    if ([remaining rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz'"].invertedSet].location != NSNotFound) {
        [self resumeWithSpelling:@""];
        return NO;
    }
    [self resumeWithSpelling:remaining];
    return YES;
}

- (FluxSelectionResult)choose:(NSUInteger)index {
    FluxSelectionResult result = [_live choose:index];
    if (_live && !_live.connected) [self resumeWithSpelling:@""];
    return result;
}

- (BOOL)movePage:(NSInteger)direction { return [_live movePage:direction]; }

- (void)reset {
    if (_live) {
        [_live reset];
        if (!_live.connected) [self resumeWithSpelling:@""];
    } else {
        ++_generation;
        _pending = [FluxState new];
    }
}
@end
