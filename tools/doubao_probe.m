#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

@protocol DoubaoConvertParams <NSObject>
- (void)setPrecedingText:(NSString *)text;
- (void)setSelectedSyllables:(NSArray *)syllables;
- (void)setSessionLLMEnable:(signed char)enabled;
@end

@protocol DoubaoCandidate <NSObject>
- (NSString *)word_;
@end

@protocol DoubaoConvertResult <NSObject>
- (NSArray<id<DoubaoCandidate>> *)candidates;
@end

@protocol DoubaoEngine <NSObject>
- (signed char)setStoragePath:(NSString *)path;
- (void)launchEngine:(NSInteger)mode sysDictPath:(NSString *)sysDictPath
         userDictPath:(NSString *)userDictPath;
- (void)setPageSize:(NSInteger)size;
- (id<DoubaoConvertResult>)convert:(NSString *)pinyin :(id<DoubaoConvertParams>)parameters;
- (NSString *)commit:(NSInteger)candidateIndex;
@end

static BOOL hasMethods(id object, NSArray<NSString *> *methods) {
    for (NSString *method in methods) {
        if (![object respondsToSelector:NSSelectorFromString(method)]) {
            fprintf(stderr, "Missing Doubao selector: %s\n", method.UTF8String);
            return NO;
        }
    }
    return YES;
}

static int probe(NSString *root, NSString *pinyin, NSString *expected) {
    NSString *framework = [root stringByAppendingPathComponent:
        @"Frameworks/OimeEngine.framework/Versions/A"];
    NSString *library = [framework stringByAppendingPathComponent:@"OimeEngine"];
    if (!dlopen(library.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL)) {
        fprintf(stderr, "%s\n", dlerror());
        return 2;
    }
    id<DoubaoEngine> engine = [NSClassFromString(@"ImeEngine") new];
    id<DoubaoConvertParams> params = [NSClassFromString(@"OimeConvertParams") new];
    if (!hasMethods(engine, @[@"setStoragePath:", @"launchEngine:sysDictPath:userDictPath:",
                             @"setPageSize:", @"convert::", @"commit:"]) ||
        !hasMethods(params, @[@"setPrecedingText:", @"setSelectedSyllables:", @"setSessionLLMEnable:"])) {
        return 2;
    }
    NSString *resources = [framework stringByAppendingPathComponent:@"Resources/OimeEngineResources.bundle"];
    NSString *state = [root stringByAppendingPathComponent:@"probe-state"];
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:state withIntermediateDirectories:YES
                                                attributes:@{NSFilePosixPermissions: @0700} error:&error]) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
        return 2;
    }
    [engine setStoragePath:state];
    // In this pinned OimeEngine build, mode 0 selects the Mandarin text engine.
    [engine launchEngine:0 sysDictPath:resources userDictPath:state];
    [engine setPageSize:5];
    [params setPrecedingText:@""];
    [params setSelectedSyllables:@[]];
    [params setSessionLLMEnable:0];

    NSArray<id<DoubaoCandidate>> *candidates = nil;
    for (NSUInteger length = 1; length <= pinyin.length; ++length) {
        id<DoubaoConvertResult> result = [engine convert:[pinyin substringToIndex:length] :params];
        if (result && !hasMethods(result, @[@"candidates"])) {
            return 2;
        }
        candidates = [result candidates];
    }
    for (id<DoubaoCandidate> candidate in candidates) {
        if (!hasMethods(candidate, @[@"word_"])) return 2;
        NSString *word = [candidate word_];
        if (word) puts(word.UTF8String);
    }
    if (!candidates.count) {
        fprintf(stderr, "Doubao returned no candidates\n");
        return 1;
    }
    if (expected && ![[candidates.firstObject word_] isEqualToString:expected]) {
        fprintf(stderr, "Unexpected first candidate\n");
        return 1;
    }
    NSString *remaining = [engine commit:0];
    if (remaining.length) {
        fprintf(stderr, "Doubao kept pending spelling: %s\n", remaining.UTF8String);
        return 1;
    }
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3 && argc != 4) {
            fprintf(stderr, "usage: doubao-probe EXTRACTED_DIR PINYIN [EXPECTED_FIRST]\n");
            return 2;
        }
        NSString *root = [NSFileManager.defaultManager stringWithFileSystemRepresentation:argv[1]
                                                              length:strlen(argv[1])];
        NSString *pinyin = [NSString stringWithUTF8String:argv[2]];
        NSString *expected = argc == 4 ? [NSString stringWithUTF8String:argv[3]] : nil;
        if (!root || !pinyin.length || pinyin.length > 64 ||
            [pinyin rangeOfCharacterFromSet:
                [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz'"].invertedSet
            ].location != NSNotFound || (argc == 4 && !expected)) {
            return 2;
        }
        if (![root isAbsolutePath]) {
            root = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:root];
        }
        return probe(root.stringByStandardizingPath, pinyin, expected);
    }
}
