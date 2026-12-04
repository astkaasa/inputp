#import "Session.h"

@implementation FluxSession {
    id<FluxEngine> _engine;
    BOOL _openingQuote;
    NSString *_pendingPunctuation;
    BOOL _deferredChoice;
    BOOL _deferredSpace;
}

- (instancetype)initWithEngine:(id<FluxEngine>)engine {
    if ((self = [super init])) {
        _engine = engine;
        _openingQuote = YES;
        _chinesePunctuation = YES;
        _insertion = @"";
    }
    return self;
}

- (FluxState *)state { return _engine.state; }

- (void)setPageSize:(NSUInteger)pageSize {
    if (_engine.pageSize == pageSize) return;
    _engine.pageSize = pageSize;
    _highlight = 0;
}

- (void)didSyncInsertion { _insertion = @""; }

- (void)engineDidUpdate {
    NSString *prefix = self.state.commit ?: @"";
    _insertion = prefix;
    if (_highlight >= self.state.candidates.count) _highlight = 0;
    if (!_deferredChoice || self.state.awaitingCandidates) return;
    BOOL addSpace = _deferredSpace;
    _deferredChoice = _deferredSpace = NO;
    if (self.state.candidates.count) {
        [self choose:_highlight];
    } else {
        [self finish];
        if (addSpace) _insertion = [_insertion stringByAppendingString:@" "];
    }
    _insertion = [prefix stringByAppendingString:_insertion];
}

- (void)finish {
    _insertion = self.state.spelling ?: @"";
    if (_pendingPunctuation) _insertion = [_insertion stringByAppendingString:_pendingPunctuation];
    _pendingPunctuation = nil;
    _deferredChoice = _deferredSpace = NO;
    [_engine reset];
    _highlight = 0;
}

- (void)cancel {
    _insertion = @"";
    _pendingPunctuation = nil;
    _deferredChoice = _deferredSpace = NO;
    [_engine reset];
    _highlight = 0;
}

- (void)toggleEnglish {
    if (self.state.spelling.length) [self finish];
    else _insertion = @"";
    _english = !_english;
}

- (BOOL)highlightCandidate:(NSUInteger)index {
    if (_english || index >= self.state.candidates.count) return NO;
    _highlight = index;
    return YES;
}

- (FluxSelectionResult)choose:(NSUInteger)index {
    _insertion = @"";
    if (index >= self.state.candidates.count) return FluxSelectionFailed;
    NSString *previous = self.state.spelling;
    FluxSelectionResult result = [_engine choose:index];
    if (result == FluxSelectionFailed) {
        if (!self.state.spelling.length) {
            _insertion = [previous stringByAppendingString:_pendingPunctuation ?: @""];
            _pendingPunctuation = nil;
        }
        return result;
    }
    _highlight = 0;
    if (result == FluxSelectionCommitted) {
        _insertion = self.state.commit;
        if (!self.state.spelling.length && _pendingPunctuation) {
            _insertion = [_insertion stringByAppendingString:_pendingPunctuation];
            _pendingPunctuation = nil;
        }
    }
    return result;
}

- (BOOL)movePage:(NSInteger)direction {
    if (self.state.awaitingCandidates) return YES;
    if ([_engine movePage:direction]) {
        _highlight = 0;
        return YES;
    }
    return self.state.candidates.count != 0;
}

- (BOOL)moveHighlight:(NSInteger)direction {
    NSUInteger count = self.state.candidates.count;
    if (!count) return self.state.awaitingCandidates;
    NSInteger newIndex = (NSInteger)_highlight + direction;
    if (newIndex >= 0 && (NSUInteger)newIndex < count) {
        _highlight = (NSUInteger)newIndex;
    } else if ([_engine movePage:direction]) {
        _highlight = direction < 0 && self.state.candidates.count ? self.state.candidates.count - 1 : 0;
    }
    return YES;
}

- (NSString *)punctuationForCharacter:(NSString *)character {
    if (character.length != 1) return nil;
    unichar c = [character characterAtIndex:0];
    NSString *symbol = nil;
    switch (c) {
        case ',': symbol = @"，"; break;
        case '.': symbol = @"。"; break;
        case '?': symbol = @"？"; break;
        case '!': symbol = @"！"; break;
        case ':': symbol = @"："; break;
        case ';': symbol = @"；"; break;
        case '(': symbol = @"（"; break;
        case ')': symbol = @"）"; break;
        case '[': symbol = @"【"; break;
        case ']': symbol = @"】"; break;
        case '<': symbol = @"《"; break;
        case '>': symbol = @"》"; break;
        case '\\': symbol = @"、"; break;
        case '"':
            symbol = _openingQuote ? @"“" : @"”";
            if (_chinesePunctuation) _openingQuote = !_openingQuote;
            break;
        default: break;
    }
    return symbol && !_chinesePunctuation ? character : symbol;
}

- (BOOL)handleKey:(FluxKey)key character:(NSString *)character {
    if (!_deferredChoice || key == FluxKeyEscape) return [self applyKey:key character:character];
    // A second edit during recovery must stay after the earlier selection attempt.
    // Commit its original spelling before processing the new edit when the worker is still unavailable.
    BOOL addSpace = _deferredSpace;
    [self finish];
    NSString *prefix = addSpace ? [_insertion stringByAppendingString:@" "] : _insertion;
    BOOL handled = [self applyKey:key character:character];
    _insertion = [prefix stringByAppendingString:_insertion];
    return handled;
}

- (BOOL)applyKey:(FluxKey)key character:(NSString *)character {
    _insertion = @"";
    if (!_engine || _english) return NO;
    NSString *raw = self.state.spelling;
    BOOL active = raw.length != 0;
    switch (key) {
        case FluxKeyEscape:
            if (active) [self cancel];
            return active;
        case FluxKeyReturn:
            if (active) [self finish];
            return active;
        case FluxKeyBackspace:
            if (!active) return NO;
            if ([_engine deleteBackward]) {
                _highlight = 0;
                if (!self.state.spelling.length) _pendingPunctuation = nil;
                return YES;
            }
            if (!self.state.spelling.length) _insertion = raw;
            return NO;
        case FluxKeySpace:
            if (!active) return NO;
            if (self.state.awaitingCandidates) {
                _deferredChoice = _deferredSpace = YES;
                return YES;
            }
            if (self.state.candidates.count) {
                [self choose:_highlight];
                return YES;
            }
            [self finish];
            _insertion = [_insertion stringByAppendingString:@" "];
            return YES;
        case FluxKeyLeft: return [self moveHighlight:-1];
        case FluxKeyRight: return [self moveHighlight:1];
        case FluxKeyPreviousPage: return [self movePage:-1];
        case FluxKeyNextPage: return [self movePage:1];
        case FluxKeyCharacter: break;
    }

    unichar c = character.length == 1 ? [character characterAtIndex:0] : 0;
    if ((c >= 'a' && c <= 'z') || (active && c == '\'')) {
        if (raw.length >= FluxCompositionLimit || (c == '\'' && [raw hasSuffix:@"'"])) return YES;
        if ([_engine typeKey:character]) {
            _insertion = self.state.commit;
            _highlight = 0;
            return YES;
        }
        if (!self.state.spelling.length) _insertion = raw;
        return NO;
    }
    if (active && c >= '1' && c <= '9' && c < '1' + (NSInteger)_engine.pageSize && self.state.candidates.count) {
        if ((NSUInteger)(c - '1') < self.state.candidates.count) [self choose:c - '1'];
        return YES;
    }
    if (active && (c == '-' || c == '=' || c == '+' || (_chinesePunctuation && (c == '[' || c == ']'))) &&
        (self.state.candidates.count || self.state.awaitingCandidates)) {
        return [self movePage:(c == '-' || c == '[') ? -1 : 1];
    }

    NSString *symbol = [self punctuationForCharacter:character];
    if (!symbol) {
        if (active) [self finish];
        return NO;
    }

    if (active && self.state.awaitingCandidates) {
        _pendingPunctuation = [(_pendingPunctuation ?: @"") stringByAppendingString:symbol];
        _deferredChoice = YES;
        return YES;
    }
    if (active && self.state.candidates.count) {
        FluxSelectionResult result = [self choose:_highlight];
        if (self.state.spelling.length) {
            _pendingPunctuation = [(_pendingPunctuation ?: @"") stringByAppendingString:symbol];
            if (result == FluxSelectionRefreshed) _highlight = 0;
            return YES;
        }
    } else if (active) {
        [self finish];
    }
    _insertion = [(_insertion ?: @"") stringByAppendingString:symbol];
    return YES;
}
@end
