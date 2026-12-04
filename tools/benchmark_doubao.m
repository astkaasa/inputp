#import "DoubaoEngine.h"
#import "Session.h"

#include <time.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t now(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static double milliseconds(uint64_t duration) {
    return duration / 1000000.0;
}

static NSArray<NSArray<NSString *> *> *corpus(NSString *path) {
    NSString *contents = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray *cases = [NSMutableArray array];
    NSArray *lines = [contents componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    for (NSUInteger i = 1; i < lines.count; ++i) {
        NSString *line = lines[i];
        if (!line.length) continue;
        NSArray *fields = [line componentsSeparatedByString:@"\t"];
        if (fields.count != 3 || ![fields[0] length] || ![fields[1] length] || ![fields[2] length]) return nil;
        [cases addObject:fields];
    }
    return cases;
}

static void record(NSMutableArray<NSNumber *> *samples, uint64_t duration) {
    if (samples) [samples addObject:@(duration)];
}

static NSDictionary *summary(NSArray<NSNumber *> *samples) {
    NSArray *sorted = [samples sortedArrayUsingSelector:@selector(compare:)];
    NSUInteger count = sorted.count;
    return @{@"n": @(count),
             @"p50": @(milliseconds([sorted[(NSUInteger)ceil(count * 0.50) - 1] unsignedLongLongValue])),
             @"p95": @(milliseconds([sorted[(NSUInteger)ceil(count * 0.95) - 1] unsignedLongLongValue])),
             @"p99": @(milliseconds([sorted[(NSUInteger)ceil(count * 0.99) - 1] unsignedLongLongValue]))};
}

static void pauseBetweenKeys(NSTimeInterval interval) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:interval];
    NSTimer *timer = [NSTimer timerWithTimeInterval:interval repeats:NO block:^(__unused NSTimer *elapsed) {}];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSDefaultRunLoopMode];
    [NSRunLoop.mainRunLoop runUntilDate:deadline];
    [timer invalidate];
}

static BOOL type(FluxSession *session, NSString *keys, NSMutableArray *samples,
                 NSTimeInterval interval, uint64_t *active) {
    for (NSUInteger i = 0; i < keys.length; ++i) {
        NSString *key = [keys substringWithRange:NSMakeRange(i, 1)];
        uint64_t start = now();
        BOOL handled = [session handleKey:FluxKeyCharacter character:key];
        uint64_t duration = now() - start;
        record(samples, duration);
        if (active) *active += duration;
        if (!handled) return NO;
        if (interval > 0) pauseBetweenKeys(interval);
    }
    return YES;
}

static NSDictionary *benchmark(NSString *frameworks, NSArray *cases,
                               FluxScheme scheme, NSUInteger rounds, NSString *state,
                               BOOL preview, NSTimeInterval interval) {
    NSError *error = nil;
    NSUInteger column = scheme == FluxSchemeXiaohe ? 1 : 0;
    uint64_t coldStart = now();
    FluxDoubaoEngine *engine = [[FluxDoubaoEngine alloc] initWithFrameworks:frameworks stateDirectory:state];
    engine.candidateCacheEnabled = preview;
    if (![engine beginWithScheme:scheme error:&error]) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        return nil;
    }
    FluxSession *session = [[FluxSession alloc] initWithEngine:engine];
    if (!type(session, @"n", nil, 0, NULL) || !session.state.candidates.count) {
        fprintf(stderr, "no candidate from the first key\n");
        return nil;
    }
    double cold = milliseconds(now() - coldStart);
    [session cancel];

    NSUInteger hits = 0;
    NSMutableArray *firstPass = [NSMutableArray array];
    for (NSArray *entry in cases) {
        if (!type(session, entry[column], firstPass, 0, NULL)) return nil;
        if ([session.state.candidates containsObject:entry[2]]) ++hits;
        [session cancel];
    }

    NSMutableArray *keys = [NSMutableArray array];
    NSMutableArray *selections = [NSMutableArray array];
    NSMutableArray *phrases = [NSMutableArray array];
    NSUInteger refreshes = 0;
    for (NSUInteger round = 0; round < rounds; ++round) {
        @autoreleasepool {
            for (NSUInteger i = 0; i < cases.count; ++i) {
                NSArray *entry = cases[(i + round) % cases.count];
                uint64_t active = 0;
                if (!type(session, entry[column], keys, interval, &active)) return nil;
                NSString *expected = entry[2];
                NSUInteger index = [session.state.candidates indexOfObject:expected];
                uint64_t start = now();
                if (index == NSNotFound || [session choose:index] == FluxSelectionFailed) return nil;
                if (!session.insertion.length) {
                    ++refreshes;
                    index = [session.state.candidates indexOfObject:expected];
                    if (index == NSNotFound || [session choose:index] != FluxSelectionCommitted) return nil;
                }
                uint64_t selection = now() - start;
                record(selections, selection);
                if (![session.insertion isEqual:expected] || session.state.spelling.length) {
                    fprintf(stderr, "expected a complete commit of %s, got %s\n",
                            expected.UTF8String, session.insertion.UTF8String);
                    return nil;
                }
                record(phrases, active + selection);
                [session cancel];
            }
        }
    }
    if (!selections.count) return nil;
    return @{@"scheme": scheme == FluxSchemeXiaohe ? @"xiaohe" : @"full", @"preview": @(preview),
             @"interval_ms": @(interval * 1000),
             @"cold_to_first_ms": @(cold), @"key_ms": summary(keys),
             @"first_pass_key_ms": summary(firstPass), @"phrase_ms": summary(phrases),
             @"selection_ms": summary(selections), @"selection_refreshes": @(refreshes),
             @"top5_hits": @(hits), @"cases": @(cases.count)};
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 6 && argc != 7) {
            fprintf(stderr, "usage: flux-doubao-bench FRAMEWORKS CORPUS full|xiaohe ROUNDS off|on [INTERVAL_MS]\n");
            return 2;
        }
        BOOL xiaohe = strcmp(argv[3], "xiaohe") == 0;
        if (!xiaohe && strcmp(argv[3], "full") != 0) return 2;
        BOOL preview = strcmp(argv[5], "on") == 0;
        if (!preview && strcmp(argv[5], "off") != 0) return 2;
        char *end = NULL;
        unsigned long rounds = strtoul(argv[4], &end, 10);
        if (*end || !rounds || rounds > 10000) return 2;
        double interval = 0;
        if (argc == 7) {
            interval = strtod(argv[6], &end);
            if (end == argv[6] || *end || !isfinite(interval) || interval < 0 || interval > 1000) return 2;
        }
        NSString *state = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSArray *cases = corpus([NSString stringWithUTF8String:argv[2]]);
        if (!cases.count) return 2;
        NSDictionary *result = benchmark([NSString stringWithUTF8String:argv[1]], cases,
                                         xiaohe ? FluxSchemeXiaohe : FluxSchemeFullPinyin,
                                         rounds, state, preview, interval / 1000);
        [NSFileManager.defaultManager removeItemAtPath:state error:nil];
        if (!result) return 1;
        NSData *data = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:nil];
        fwrite(data.bytes, 1, data.length, stdout);
        fputc('\n', stdout);
        return 0;
    }
}
