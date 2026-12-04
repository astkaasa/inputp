#import <Foundation/Foundation.h>

#include "WeTypeCandidate.hpp"

#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <dlfcn.h>
#include <fstream>
#include <functional>
#include <future>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <unistd.h>
#include <vector>

using Clock = std::chrono::steady_clock;

template <typename Function>
static Function requireSymbol(void *image, const char *name) {
    auto fn = reinterpret_cast<Function>(dlsym(image, name));
    if (!fn) {
        fprintf(stderr, "%s\n", dlerror());
        exit(1);
    }
    return fn;
}

template <typename T>
static T get(const void *data, size_t offset) {
    T result;
    memcpy(&result, static_cast<const char *>(data) + offset, sizeof(result));
    return result;
}

template <typename T>
static void put(void *data, size_t offset, T value) {
    memcpy(static_cast<char *>(data) + offset, &value, sizeof(value));
}

static double elapsed(Clock::time_point start) {
    return std::chrono::duration<double, std::milli>(Clock::now() - start).count();
}

struct Readiness {
    std::mutex mutex;
    std::condition_variable changed;
    bool loaded = false;
};

static Readiness &readiness() {
    static Readiness state;
    return state;
}

static void logCore(int, const char *text) {
    if (!text || !strstr(text, "User hot word loaded")) return;
    auto &state = readiness();
    std::lock_guard lock(state.mutex);
    state.loaded = true;
    state.changed.notify_all();
}

static void logError(const char *text, unsigned length) {
    fprintf(stderr, "wxime: %.*s\n", static_cast<int>(length), text);
}

struct Dict {
    void *asset;
    const char *path;
    uint32_t type;
    uint32_t version;
};

struct DictConfig {
    Dict *entries;
    uint32_t count;
    uint32_t padding;
    const char *userPath;
};

struct SessionState {
    std::vector<Candidate> candidates;
    std::string commit;
    std::string pending;
    std::string display;
    std::string selected;
};

struct NativeSession {
    bool (*next)(void *, void *);
    void (*deleteIterator)(void *);
    std::mutex mutex;
    SessionState state;
};

// The original engine's initialization and operations stay on one thread.
class ConversionQueue {
    std::mutex mutex;
    std::condition_variable changed;
    std::deque<std::function<void()>> operations;
    bool closed = false;

public:
    void submit(std::function<void()> operation) {
        std::lock_guard lock(mutex);
        operations.push_back(std::move(operation));
        changed.notify_one();
    }

    void perform(const std::function<void()> &operation) {
        std::promise<void> finished;
        auto completion = finished.get_future();
        submit([&] {
            operation();
            finished.set_value();
        });
        completion.get();
    }

    bool canPreview() {
        std::lock_guard lock(mutex);
        return operations.size() < 12;
    }

    void discardPreviews() {
        std::lock_guard lock(mutex);
        // Only the protocol thread submits work and waits for synchronous calls.
        operations.clear();
    }

    void finish() {
        std::lock_guard lock(mutex);
        closed = true;
        changed.notify_one();
    }

    void run() {
        for (;;) {
            std::function<void()> operation;
            {
                std::unique_lock lock(mutex);
                changed.wait(lock, [&] { return closed || !operations.empty(); });
                if (operations.empty()) return;
                operation = std::move(operations.front());
                operations.pop_front();
            }
            @autoreleasepool {
                operation();
            }
        }
    }
};

struct Preview {
    SessionState state;
    Clock::time_point expires;
};

static void readPending(void *node, SessionState &state) {
    state.pending.clear();
    state.display.clear();
    state.selected.clear();
    for (unsigned count = 0; node && count < 4096; ++count, node = get<void *>(node, 8)) {
        uint32_t type = get<uint32_t>(node, 0);
        if (type <= 1) {
            const auto length = get<uint32_t>(node, 24);
            const auto text = get<const char *>(node, 32);
            if (!text || length > 4096) continue;
            if (type == 0) state.selected.append(text, length);
            else state.pending.append(text, length);
            state.display.append(text, length);
        } else if (type == 2 || type == 4 || type == 5 || type == 6) {
            char letter = get<char>(node, 24);
            if (letter) state.pending.push_back(letter);
            if (type == 6) state.display.push_back('\'');
            else if (letter) state.display.push_back(letter);
        }
    }
}

static void receive(uint64_t, int32_t *types, void **data, uint32_t count, void *context) {
    auto &session = *static_cast<NativeSession *>(context);
    for (uint32_t i = 0; i < count; ++i) {
        if (types[i] == 5) {
            std::lock_guard lock(session.mutex);
            readPending(data[i], session.state);
            continue;
        }
        if (!data[i]) continue;
        if (types[i] == 0) {
            void *iterator = get<void *>(data[i], 0);
            void *cloud = get<void *>(data[i], 16);
            std::vector<Candidate> candidates;
            candidates.reserve(50);
            for (unsigned n = 0; iterator && n < 50; ++n) {
                alignas(16) unsigned char record[512]{};
                if (!session.next(iterator, record)) break;
                const auto word = get<const char *>(record, 0);
                const auto length = get<uint32_t>(record, 8);
                const auto id = get<const char *>(record, 0x20);
                const auto bytes = get<uint32_t>(record, 0x28);
                if (word && length && length < 65536 && (id || !bytes) && bytes < 65536) {
                    candidates.push_back({std::string(word, length),
                        bytes ? std::string(id, bytes) : std::string(), get<uint32_t>(record, 0x64)});
                }
            }
            if (iterator) session.deleteIterator(iterator);
            if (cloud && cloud != iterator) session.deleteIterator(cloud);
            std::lock_guard lock(session.mutex);
            session.state.candidates = std::move(candidates);
        } else if (types[i] == 2) {
            const char *word = get<const char *>(data[i], 0);
            const auto length = get<uint32_t>(data[i], 8);
            if (word && length && length < 65536) {
                std::lock_guard lock(session.mutex);
                session.state.commit.append(word, length);
            }
        }
    }
}

static NSString *stringFor(const std::string &value) {
    return [[NSString alloc] initWithBytes:value.data() length:value.size() encoding:NSUTF8StringEncoding] ?: @"";
}

static bool reply(FILE *output, NSDictionary *message) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:0 error:nullptr];
    return data && fwrite(data.bytes, 1, data.length, output) == data.length && fputc('\n', output) != EOF;
}

static int serve(void *image, FILE *output, ConversionQueue &queue) {
    using Select = void (*)(uint64_t, const char *, uint32_t, const void *, uint32_t,
                            const char *, uint32_t, const void *, uint32_t, const void *, uint32_t, const void *);
    auto create = requireSymbol<uint64_t (*)(void *)>(image, "wxime_create_session");
    auto listen = requireSymbol<void (*)(uint64_t, decltype(&receive), void *)>(image, "wxime_add_session_listener");
    auto key = requireSymbol<void (*)(uint64_t, const char *, uint32_t, const void *, uint32_t)>(image, "wxime_process_input");
    auto select = requireSymbol<Select>(image, "wxime_select_candidate");
    auto drop = requireSymbol<bool (*)(uint64_t, uint8_t, const void *, uint32_t)>(image, "wxime_drop_last");
    auto reset = requireSymbol<void (*)(uint64_t)>(image, "wxime_reset_session");
    auto destroy = requireSymbol<void (*)(uint64_t)>(image, "wxime_destroy_session");
    NativeSession session{};
    session.next = requireSymbol<bool (*)(void *, void *)>(image, "wxime_candidate_next");
    session.deleteIterator = requireSymbol<void (*)(void *)>(image, "wxime_delete_candidate_iterator");

    uint64_t handle = 0;
    uint64_t revision = 0;
    std::string raw;
    std::vector<Candidate> published;
    std::unordered_map<std::string, Preview> previews;
    const bool usePreviews = getenv("FLUX_WETYPE_DISABLE_PREVIEWS") == nullptr;
    bool publishedPreview = false;
    const auto lookup = [&](const std::string &spelling) -> const Preview * {
        if (!usePreviews || !queue.canPreview()) return nullptr;
        {
            std::lock_guard lock(session.mutex);
            if (!session.state.selected.empty() || !session.state.commit.empty()) return nullptr;
        }
        const auto found = previews.find(spelling);
        return found != previews.end() && found->second.expires > Clock::now() ? &found->second : nullptr;
    };
    char *line = nullptr;
    const char *trace = getenv("FLUX_WETYPE_DIAGNOSTICS");
    const bool diagnostics = trace && strcmp(trace, "2") == 0;
    size_t capacity = 0;
    ssize_t length;
    if (!reply(output, @{@"event": @"ready", @"protocol": @1})) return 1;
    while ((length = getline(&line, &capacity, stdin)) > 0 && length < 256 * 1024) {
        @autoreleasepool {
            NSData *data = [NSData dataWithBytes:line length:static_cast<NSUInteger>(length)];
            NSDictionary *request = [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr];
            if (![request isKindOfClass:NSDictionary.class]) break;
            NSString *operation = request[@"op"];
            if (diagnostics) fprintf(stderr, "WeType request %llu %s\n",
                [request[@"seq"] unsignedLongLongValue], operation.UTF8String);
            NSMutableDictionary *response = [NSMutableDictionary dictionary];
            for (NSString *field in @[@"session", @"epoch", @"seq"]) {
                if (request[field]) response[field] = request[field];
            }
            const Preview *preview = nullptr;
            if ([operation isEqual:@"reconfigure"] || [operation isEqual:@"open"]) {
                raw.clear();
                previews.clear();
                alignas(16) unsigned char options[2048]{};
                options[1] = 1;
                put(options, 0x20, [request[@"double_scheme"] intValue] == 3 ? uint32_t{3} : uint32_t{0});
                options[0xf8] = 1;
                queue.discardPreviews();
                queue.perform([&] {
                    if (handle) destroy(handle);
                    {
                        std::lock_guard lock(session.mutex);
                        session.state = {};
                    }
                    handle = create(options);
                    if (handle) listen(handle, receive, &session);
                });
                if (!handle) break;
            } else if (!handle) {
                response[@"error"] = @"The WeType session is not open.";
            } else if ([operation isEqual:@"key"]) {
                NSString *character = request[@"key"];
                char letter = character.length == 1 && [character characterAtIndex:0] < 128
                    ? static_cast<char>([character characterAtIndex:0]) : '\0';
                if (((letter >= 'a' && letter <= 'z') || letter == '\'') && raw.size() < 64) {
                    raw.push_back(letter);
                    preview = lookup(raw);
                    const auto convert = [=] { key(handle, &letter, 1, nullptr, 0); };
                    if (preview) queue.submit(convert);
                    else queue.perform(convert);
                } else {
                    response[@"error"] = @"Invalid Pinyin key.";
                }
            } else if ([operation isEqual:@"backspace"]) {
                bool hadSelection;
                {
                    std::lock_guard lock(session.mutex);
                    hadSelection = !session.state.selected.empty();
                }
                if (hadSelection || !raw.empty()) {
                    if (!raw.empty() && !hadSelection) raw.pop_back();
                    preview = hadSelection ? nullptr : lookup(raw);
                    const auto erase = [=] { drop(handle, 1, nullptr, 0); };
                    if (preview) queue.submit(erase);
                    else queue.perform(erase);
                    if (hadSelection) {
                        std::lock_guard lock(session.mutex);
                        raw = session.state.pending;
                    }
                }
            } else if ([operation isEqual:@"reset"]) {
                raw.clear();
                queue.discardPreviews();
                queue.perform([&] {
                    reset(handle);
                    std::lock_guard lock(session.mutex);
                    session.state = {};
                });
            } else if ([operation isEqual:@"select"]) {
                NSUInteger index = [request[@"index"] unsignedIntegerValue];
                if ([request[@"revision"] unsignedLongLongValue] != revision || index >= published.size()) {
                    response[@"error"] = @"Stale candidate selection.";
                } else {
                    std::string selectedSpelling = raw;
                    bool needsRefresh = false;
                    queue.perform([&] {
                        Candidate choice = published[index];
                        if (publishedPreview) {
                            std::lock_guard lock(session.mutex);
                            const auto &live = session.state;
                            const Candidate *match = resolvePreviewCandidate(choice, published, live.candidates);
                            if (!match || !live.commit.empty() || !live.selected.empty()) {
                                needsRefresh = true;
                                return;
                            }
                            choice = *match;
                        }
                        select(handle, choice.text.data(), static_cast<uint32_t>(choice.text.size()),
                               choice.id.data(), static_cast<uint32_t>(choice.id.size()),
                               nullptr, 0, nullptr, 0, nullptr, 0, nullptr);
                        std::lock_guard lock(session.mutex);
                        if (!session.state.commit.empty() || session.state.pending.empty()) raw.clear();
                        else raw = session.state.pending;
                    });
                    if (needsRefresh || index != 0) previews.erase(selectedSpelling);
                    if (needsRefresh) response[@"selection_refreshed"] = @YES;
                }
            } else {
                response[@"error"] = @"Unsupported WeType operation.";
            }
            SessionState shown;
            if (preview) shown = preview->state;
            else {
                std::lock_guard lock(session.mutex);
                shown = session.state;
                session.state.commit.clear();
                if (([operation isEqual:@"key"] && !shown.commit.empty()) || response[@"selection_refreshed"])
                    raw = shown.pending;
            }
            if (usePreviews && !preview && [operation isEqual:@"key"] && !raw.empty() &&
                shown.selected.empty() && shown.commit.empty() && !shown.candidates.empty()) {
                if (previews.size() >= 512) previews.clear();
                previews.insert_or_assign(raw, Preview{shown, Clock::now() + std::chrono::seconds(30)});
            }
            {
                NSString *spelling = stringFor(shown.selected + raw);
                response[@"preedit"] = spelling;
                response[@"selected_prefix"] = stringFor(shown.selected);
                response[@"display_preedit"] = spelling.length && !shown.display.empty()
                    ? stringFor(shown.display) : spelling;
                response[@"commits"] = shown.commit.empty() ? @[] : @[stringFor(shown.commit)];
                NSMutableArray *candidates = [NSMutableArray array];
                published.clear();
                if (spelling.length) {
                    for (const auto &candidate : shown.candidates) {
                        NSString *label = stringFor(candidate.text);
                        if (!label.length) continue;
                        [candidates addObject:label];
                        published.push_back(candidate);
                    }
                }
                response[@"candidates"] = candidates;
            }
            publishedPreview = preview != nullptr;
            if (publishedPreview) response[@"preview"] = @YES;
            response[@"revision"] = @(++revision);
            if (!reply(output, response)) break;
            if (diagnostics) fprintf(stderr, "WeType replied %llu\n", [request[@"seq"] unsignedLongLongValue]);
        }
    }
    free(line);
    queue.discardPreviews();
    if (handle) queue.perform([&] { destroy(handle); });
    return 0;
}

static int run(void *image, const std::string &runtime, const std::string &state, Clock::time_point start, FILE *output) {
    auto version = requireSymbol<const char *(*)()>(image, "wxime_get_version");
    Dl_info location{};
    if (!dladdr(reinterpret_cast<void *>(version), &location)) return 1;
    fprintf(stderr, "Loaded native wxime %s in %.2f ms\n", version(), elapsed(start));
    NSData *list = [NSData dataWithContentsOfFile:
        [NSString stringWithUTF8String:(runtime + "/initializers.json").c_str()]];
    if (!list) return 1;
    NSArray *initializers = [NSJSONSerialization JSONObjectWithData:list options:0 error:nullptr];
    if (![initializers isKindOfClass:NSArray.class] || !initializers.count) return 1;
    for (NSNumber *offset in initializers) {
        uintptr_t address = reinterpret_cast<uintptr_t>(location.dli_fbase) + offset.unsignedLongLongValue;
        reinterpret_cast<void (*)()>(address)();
    }
    fprintf(stderr, "Core initializers returned.\n");
    NSString *statePath = [NSString stringWithUTF8String:state.c_str()];
    if (![NSFileManager.defaultManager createDirectoryAtPath:statePath withIntermediateDirectories:YES
                                                    attributes:nil error:nullptr]) return 1;

    alignas(16) unsigned char config[1024]{};
    put(config, 0, &logCore);
    config[8] = 1;
    put(config, 0x18, state.c_str());
    put(config, 0x50, uint32_t{5});
    const auto putString = [&](size_t offset, const char *value) {
        put(config, offset, value);
        put(config, offset + 8, static_cast<uint32_t>(strlen(value)));
    };
    putString(0x58, "3.0.3.697");
    putString(0x68, "MAC");
    putString(0x78, NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String);
    put(config, 0x88, &logError);
    put(config, 0xc0, uint32_t{3});
    requireSymbol<void (*)(void *)>(image, "wxime_initialize")(config);

    std::ifstream input(runtime + "/dicts.txt");
    std::vector<std::string> paths;
    std::vector<Dict> dictionaries;
    std::string name;
    uint32_t type, dictVersion;
    while (input >> type >> dictVersion >> name) {
        if (type == 524291) continue;
        paths.push_back(runtime + "/resources/" + name);
        dictionaries.push_back({nullptr, nullptr, type, dictVersion});
    }
    for (size_t i = 0; i < paths.size(); ++i) dictionaries[i].path = paths[i].c_str();
    std::string users = state + "/userDict";
    DictConfig dicts{dictionaries.data(), static_cast<uint32_t>(dictionaries.size()), 0, users.c_str()};
    if (!dictionaries.size() || !requireSymbol<bool (*)(const DictConfig *)>(image, "wxime_config_dict")(&dicts)) {
        fputs("wxime_config_dict failed\n", stderr);
        return 1;
    }
    {
        auto &status = readiness();
        std::unique_lock lock(status.mutex);
        if (!status.changed.wait_for(lock, std::chrono::seconds(15), [&] { return status.loaded; })) {
            fputs("wxime user dictionary did not finish loading\n", stderr);
            return 1;
        }
    }
    fprintf(stderr, "Ready in %.2f ms\n", elapsed(start));
    ConversionQueue queue;
    int status = 1;
    std::thread protocol([&] {
        @autoreleasepool {
            status = serve(image, output, queue);
        }
        queue.finish();
    });
    queue.run();
    protocol.join();
    requireSymbol<void (*)()>(image, "wxime_finalize")();
    return status;
}
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 3) return 2;
        // Keep diagnostic output from linked original frameworks out of the pipe protocol.
        int descriptor = dup(STDOUT_FILENO);
        if (descriptor < 0) return 1;
        if (dup2(STDERR_FILENO, STDOUT_FILENO) < 0) { close(descriptor); return 1; }
        FILE *output = fdopen(descriptor, "w");
        if (!output) { close(descriptor); return 1; }
        setvbuf(output, nullptr, _IONBF, 0);
        const auto start = Clock::now();
        std::string module = std::string(argv[1]) + "/engine.bundle";
        void *image = dlopen(module.c_str(), RTLD_LAZY | RTLD_LOCAL);
        if (!image) {
            fprintf(stderr, "dlopen: %s\n", dlerror());
            fclose(output);
            return 1;
        }
        // Native framework callbacks can be dispatched to the main run loop.
        // Keep it available while the serial text thread waits on stdin.
        CFRunLoopSourceContext context{};
        context.perform = [](void *) {};
        CFRunLoopSourceRef source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context);
        if (!source) { fclose(output); return 1; }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopDefaultMode);
        CFRelease(source);
        std::thread([=] {
            @autoreleasepool {
                _Exit(run(image, argv[1], argv[2], start, output));
            }
        }).detach();
        CFRunLoopRun();
        return 1;
    }
}
