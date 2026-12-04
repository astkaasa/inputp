#import "DoubaoEngine.h"
#import "Session.h"
#import "WeTypeEngine.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(condition) do { \
    if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); exit(1); } \
} while (0)

static void keyString(FluxSession *input, NSString *keys) {
    for (NSUInteger i = 0; i < keys.length; ++i) {
        CHECK([input handleKey:FluxKeyCharacter character:[keys substringWithRange:NSMakeRange(i, 1)]]);
    }
}

static void expectFirst(FluxSession *input, NSString *typing, NSString *expected) {
    keyString(input, typing);
    NSArray *candidates = input.state.candidates;
    if (![candidates.firstObject isEqual:expected]) {
        fprintf(stderr, "%s -> %s, expected %s\n", typing.UTF8String, candidates.description.UTF8String,
                expected.UTF8String);
        exit(1);
    }
    CHECK([input handleKey:FluxKeySpace character:@" "]);
    CHECK([input.insertion isEqual:expected]);
    CHECK(!input.state.spelling.length);
    printf("%s → %s\n", typing.UTF8String, input.insertion.UTF8String);
}

static void checkFirstDoubaoKey(FluxDoubaoEngine *engine) {
    engine.pageSize = 3;
    NSError *error = nil;
    CHECK([engine beginWithScheme:FluxSchemeXiaohe error:&error]);
    FluxSession *input = [[FluxSession alloc] initWithEngine:engine];
    keyString(input, @"w");
    CHECK([input.state.marked isEqual:@"w"] && !input.insertion.length);
    CHECK(input.state.candidates.count > 0 && input.state.candidates.count <= 3);
    [input cancel];
    engine.pageSize = FluxDefaultPageSize;
}

static void check(id<FluxEngine> engine) {
    NSError *error = nil;
    if (![engine beginWithScheme:FluxSchemeFullPinyin error:&error]) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        exit(1);
    }
    FluxSession *input = [[FluxSession alloc] initWithEngine:engine];
    expectFirst(input, @"nihao", @"你好");
    keyString(input, @"nihao");
    CHECK([input handleKey:FluxKeyBackspace character:@""]);
    CHECK([input.state.spelling isEqual:@"niha"]);
    CHECK([input handleKey:FluxKeyEscape character:@""]);
    CHECK(input.state.spelling.length == 0);

    keyString(input, @"shi");
    NSArray *firstPage = input.state.candidates;
    CHECK(input.state.hasNext);
    CHECK([input handleKey:FluxKeyNextPage character:@""]);
    CHECK(input.state.hasPrevious);
    CHECK(![firstPage isEqual:input.state.candidates]);
    CHECK([input handleKey:FluxKeyPreviousPage character:@""]);
    CHECK([firstPage isEqual:input.state.candidates]);
    CHECK([input handleKey:FluxKeyRight character:@""]);
    CHECK(input.highlight == 1);
    CHECK([input handleKey:FluxKeyEscape character:@""]);

    keyString(input, @"shi");
    CHECK([firstPage isEqual:input.state.candidates]);
    CHECK([input handleKey:FluxKeyCharacter character:@"="]);
    CHECK(input.state.hasPrevious);
    CHECK([input handleKey:FluxKeyCharacter character:@"-"]);
    CHECK([firstPage isEqual:input.state.candidates]);
    CHECK([input handleKey:FluxKeyCharacter character:@"]"]);
    CHECK(input.state.hasPrevious);
    CHECK([input handleKey:FluxKeyCharacter character:@"["]);
    CHECK([firstPage isEqual:input.state.candidates]);
    CHECK([input handleKey:FluxKeyEscape character:@""]);
    CHECK([input handleKey:FluxKeyCharacter character:@"["]);
    CHECK([input.insertion isEqual:@"【"]);
    CHECK([input handleKey:FluxKeyCharacter character:@"]"]);
    CHECK([input.insertion isEqual:@"】"]);

    keyString(input, @"shi");
    CHECK([input highlightCandidate:1]);
    CHECK(![input highlightCandidate:input.state.candidates.count] && input.highlight == 1);
    NSString *highlighted = input.state.candidates[1];
    CHECK([input handleKey:FluxKeySpace character:@" "]);
    CHECK([input.insertion isEqual:highlighted]);
    if ([(id)engine isKindOfClass:FluxDoubaoEngine.class]) {
        keyString(input, @"shi");
        CHECK(![(FluxDoubaoEngine *)engine valueForKey:@"preview"]);
        [input cancel];
    }

    keyString(input, @"nihao");
    CHECK([input handleKey:FluxKeyCharacter character:@"."]);
    CHECK([input.insertion isEqual:@"你好。"]);
    input.chinesePunctuation = NO;
    keyString(input, @"nihao");
    CHECK([input handleKey:FluxKeyCharacter character:@"."]);
    CHECK([input.insertion isEqual:@"你好."]);
    keyString(input, @"nihao");
    CHECK([input handleKey:FluxKeyCharacter character:@"["]);
    CHECK([input.insertion isEqual:@"你好["]);
    CHECK([input handleKey:FluxKeyCharacter character:@"\""]);
    CHECK([input.insertion isEqual:@"\""]);
    input.chinesePunctuation = YES;
    CHECK([input handleKey:FluxKeyCharacter character:@"\""]);
    CHECK([input.insertion isEqual:@"“"]);
    CHECK([input handleKey:FluxKeyCharacter character:@"\""]);
    CHECK([input.insertion isEqual:@"”"]);

    keyString(input, @"shi");
    CHECK([input handleKey:FluxKeyNextPage character:@""]);
    [input setPageSize:3];
    CHECK([input.state.spelling isEqual:@"shi"] && input.highlight == 0);
    CHECK(input.state.candidates.count == 3 && !input.state.hasPrevious && input.state.hasNext);
    CHECK([input handleKey:FluxKeyNextPage character:@""]);
    CHECK(input.state.candidates.count == 3 && input.state.hasPrevious);
    NSString *third = input.state.candidates[2];
    CHECK([input handleKey:FluxKeyCharacter character:@"3"]);
    CHECK([input.insertion isEqual:third]);
    keyString(input, @"shi");
    [input setPageSize:9];
    CHECK(input.state.candidates.count == 9 && !input.state.hasPrevious);
    NSString *ninth = input.state.candidates[8];
    CHECK([input handleKey:FluxKeyCharacter character:@"9"]);
    CHECK([input.insertion isEqual:ninth]);
    [input setPageSize:FluxDefaultPageSize];

    keyString(input, @"ni");
    [input toggleEnglish];
    CHECK([input.insertion isEqual:@"ni"] && input.english);
    CHECK(![input handleKey:FluxKeyCharacter character:@"x"]);
    [input toggleEnglish];
    CHECK(!input.english);
    keyString(input, @"abc");
    CHECK([input handleKey:FluxKeyReturn character:@""]);
    CHECK([input.insertion isEqual:@"abc"]);

    CHECK([engine beginWithScheme:FluxSchemeFullPinyin error:&error]);
    expectFirst(input, @"nihao", @"你好");
    CHECK([engine beginWithScheme:FluxSchemeXiaohe error:&error]);
    expectFirst(input, @"nihc", @"你好");
    expectFirst(input, @"vsgo", @"中国");
    expectFirst(input, @"ulpb", @"双拼");
    CHECK([engine beginWithScheme:FluxSchemeFullPinyin error:&error]);
    expectFirst(input, @"nihao", @"你好");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        CHECK(argc == 3 || argc == 4);
        NSString *location = [NSString stringWithUTF8String:argv[2]];
        if (strcmp(argv[1], "doubao") == 0) {
            NSString *state = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            FluxDoubaoEngine *engine = [[FluxDoubaoEngine alloc] initWithFrameworks:location stateDirectory:state];
            checkFirstDoubaoKey(engine);
            check(engine);
            [NSFileManager.defaultManager removeItemAtPath:state error:nil];
        } else if (strcmp(argv[1], "wetype-native") == 0) {
            CHECK(argc == 4);
            NSString *runtime = [NSString stringWithUTF8String:argv[3]];
            NSString *state = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            check([[FluxWeTypeEngine alloc] initWithBridge:@"/usr/bin/sandbox-exec"
                  arguments:@[@"-p", @"(version 1)(allow default)(deny network*)", location, runtime, state]]);
            [NSFileManager.defaultManager removeItemAtPath:state error:nil];
        } else {
            CHECK(strcmp(argv[1], "wetype") == 0);
            CHECK(argc == 3);
            check([[FluxWeTypeEngine alloc] initWithBridge:location]);
        }
    }
}
