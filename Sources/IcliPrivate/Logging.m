#import "IcliPrivate.h"
#import "Settle.h"
#import "IcliJSON.h"
#import "Syslog.h"
#import <math.h>

// Live events are forwarding proxies (respondsToSelector: returns NO), so call directly.
static id msgId(id o, NSString *s) { return ((id (*)(id, SEL))objc_msgSend)(o, NSSelectorFromString(s)); }
static void msgVoid(id o, NSString *s) { ((void (*)(id, SEL))objc_msgSend)(o, NSSelectorFromString(s)); }
static void msgSet(id o, SEL s, id v) { ((void (*)(id, SEL, id))objc_msgSend)(o, s, v); }
static NSString *strOrNil(id v) { return [v isKindOfClass:NSString.class] ? v : nil; }
static NSString *filterStr(const char *s) { return s && *s ? icli_str(s) : nil; }

// Replace lone UTF-16 surrogates with U+FFFD (-canBeConvertedToEncoding: says YES, -UTF8String returns NULL).
static NSString *wellFormed(NSString *value) {
    if (!value) return @"";
    CFStringRef s = (__bridge CFStringRef)value; CFIndex len = CFStringGetLength(s);
    CFStringInlineBuffer buf; CFStringInitInlineBuffer(s, &buf, CFRangeMake(0, len));
    NSMutableString *repaired = nil;
    for (CFIndex i = 0; i < len; i++) {
        UniChar u = CFStringGetCharacterFromInlineBuffer(&buf, i);
        if (CFStringIsSurrogateHighCharacter(u) && i + 1 < len
            && CFStringIsSurrogateLowCharacter(CFStringGetCharacterFromInlineBuffer(&buf, i + 1))) i++;
        else if (CFStringIsSurrogateHighCharacter(u) || CFStringIsSurrogateLowCharacter(u)) {
            if (!repaired) repaired = [value mutableCopy];
            [repaired replaceCharactersInRange:NSMakeRange((NSUInteger)i, 1) withString:@"\uFFFD"];
        }
    }
    return repaired ?: value;
}

int icli_syslog_level_rank(const char *level) {
    if (!level) return 0;
    NSNumber *r = @{@"all": @0, @"debug": @0, @"info": @1, @"default": @2, @"notice": @2, @"error": @3, @"fault": @4}[icli_str(level) ?: @""];
    return r ? r.intValue : -1;
}
int icli_syslog_type_rank(unsigned long long t) { return t == 0x02 ? 0 : t == 0x01 ? 1 : t == 0x10 ? 3 : t == 0x11 ? 4 : 2; }
NSString *icli_syslog_severity(unsigned long long t) {
    return t == 0x00 ? @"notice" : t == 0x01 ? @"info" : t == 0x02 ? @"debug" : t == 0x10 ? @"error" : t == 0x11 ? @"fault" : @"default";
}

@implementation IcliSyslogMatcher {
    NSString *_process, *_subsystem, *_subsystemChildren, *_category, *_message;
    int _pid, _rank;
}
- (instancetype)initWithProcess:(const char *)process pid:(int)pid subsystem:(const char *)subsystem
    category:(const char *)category messageContains:(const char *)message level:(const char *)level {
    int rank = icli_syslog_level_rank(level);
    if (rank < 0 || !(self = [super init])) return nil;
    _process = filterStr(process); _pid = pid > 0 ? pid : 0; _rank = rank;
    _subsystem = filterStr(subsystem); _subsystemChildren = [_subsystem stringByAppendingString:@"."];
    _category = filterStr(category); _message = filterStr(message);
    return self;
}
- (BOOL)matchesProcess:(NSString *)process pid:(int)pid subsystem:(NSString *)subsystem
    category:(NSString *)category type:(unsigned long long)type message:(NSString *)message {
    return icli_syslog_type_rank(type) >= _rank && (!_pid || pid == _pid)
        && (!_process || (process && [process rangeOfString:_process options:NSCaseInsensitiveSearch].location != NSNotFound))
        && (!_subsystem || [subsystem isEqualToString:_subsystem] || [subsystem hasPrefix:_subsystemChildren])
        && (!_category || [category isEqualToString:_category])
        && (!_message || (message && [message rangeOfString:_message options:NSLiteralSearch].location != NSNotFound));
}
@end

@implementation IcliSyslogStream {
    id _stream; IcliSyslogMatcher *_matcher;
    IcliSyslogEntryHandler _entry; IcliSyslogEndHandler _end;
    NSRecursiveLock *_lock; // recursive so the entry handler may stop the stream
    long _maxEntries, _delivered; BOOL _finished;
}
- (instancetype)initWithStream:(id)stream matcher:(IcliSyslogMatcher *)matcher maxEntries:(long)maxEntries
    entry:(IcliSyslogEntryHandler)entry end:(IcliSyslogEndHandler)end {
    if (!(self = [super init])) return nil;
    _stream = stream; _matcher = matcher; _maxEntries = maxEntries > 0 ? maxEntries : 0;
    _entry = [entry copy]; _end = [end copy]; _lock = NSRecursiveLock.new;
    return self;
}
- (long)delivered { [_lock lock]; long d = _delivered; [_lock unlock]; return d; }
- (void)startWithSeconds:(double)seconds {
    __weak IcliSyslogStream *weakSelf = self;
    msgSet(_stream, NSSelectorFromString(@"setEventHandler:"), ^(id event) { [weakSelf deliver:event]; });
    SEL setInv = NSSelectorFromString(@"setInvalidationHandler:");
    // Zero-arg block ignores private arguments whose signature varies across OS releases.
    if ([_stream respondsToSelector:setInv]) msgSet(_stream, setInv, ^{ [weakSelf stopWithReason:IcliSyslogEndInterrupted]; });
    msgVoid(_stream, @"activate");
    if (seconds > 0)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)),
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [weakSelf stopWithReason:IcliSyslogEndDuration]; });
}
- (void)deliver:(id)event {
    @autoreleasepool {
        NSString *message = strOrNil(msgId(event, @"composedMessage"));
        if (!message) return;
        NSString *proc = strOrNil(msgId(event, @"process")), *sub = strOrNil(msgId(event, @"subsystem")), *cat = strOrNil(msgId(event, @"category"));
        unsigned long long type = ((unsigned long long (*)(id, SEL))objc_msgSend)(event, NSSelectorFromString(@"logType"));
        int pid = ((int (*)(id, SEL))objc_msgSend)(event, NSSelectorFromString(@"processIdentifier"));
        if (![_matcher matchesProcess:proc pid:pid subsystem:sub category:cat type:type message:message]) return;
        id date = msgId(event, @"date");
        double secs = [date isKindOfClass:NSDate.class] ? [(NSDate *)date timeIntervalSince1970] : NAN;
        NSString *sp = wellFormed(proc), *ss = wellFormed(sub), *sc = wellFormed(cat), *sm = wellFormed(message);
        [_lock lock];
        if (!_finished) {
            _delivered++; // counted before callback so a stop inside _entry includes this entry
            bool more = _entry((__bridge CFStringRef)sp, pid, (__bridge CFStringRef)ss, (__bridge CFStringRef)sc,
                (__bridge CFStringRef)icli_syslog_severity(type), (__bridge CFStringRef)sm, secs);
            if (!_finished && !more) [self endLocked:IcliSyslogEndStopped];
            else if (!_finished && _maxEntries && _delivered >= _maxEntries) [self endLocked:IcliSyslogEndEntryLimit];
        }
        [_lock unlock];
    }
}
- (void)stopWithReason:(IcliSyslogEnd)reason { [_lock lock]; if (!_finished) [self endLocked:reason]; [_lock unlock]; }
// Invalidate and notify off-lock on a utility queue; caller may be the stream's own handler.
- (void)endLocked:(IcliSyslogEnd)reason {
    _finished = YES; long delivered = _delivered; id stream = _stream; IcliSyslogEndHandler end = _end;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ msgVoid(stream, @"invalidate"); if (end) end(reason, delivered); });
}
- (void)dealloc { if (!_finished) { msgVoid(_stream, @"invalidate"); if (_end) _end(IcliSyslogEndCancelled, _delivered); } }
@end

id icli_syslog_live_stream(void) {
    icli_priv_framework("LoggingSupport");
    id s = [[NSClassFromString(@"OSLogEventLiveStream") alloc] init];
    return [s respondsToSelector:NSSelectorFromString(@"setEventHandler:")]
        && [s respondsToSelector:NSSelectorFromString(@"activate")]
        && [s respondsToSelector:NSSelectorFromString(@"invalidate")] ? s : nil;
}
NSDictionary *icli_syslog_capture(id live, IcliSyslogMatcher *matcher, double seconds, int maxLines) {
    NSMutableArray *entries = NSMutableArray.new;
    NSISO8601DateFormatter *fmt = NSISO8601DateFormatter.new;
    __block BOOL truncated = NO;
    IcliSyslogStream *stream = [[IcliSyslogStream alloc] initWithStream:live matcher:matcher maxEntries:0
        entry:^bool(CFStringRef name, int pid, CFStringRef sub, CFStringRef cat, CFStringRef sev, CFStringRef msg, double d) {
            if (entries.count >= (NSUInteger)maxLines) { truncated = YES; return true; }
            NSDate *stamp = isnan(d) ? nil : [NSDate dateWithTimeIntervalSince1970:d];
            [entries addObject:@{@"process": (__bridge NSString *)name, @"pid": @(pid),
                @"message": (__bridge NSString *)msg, @"subsystem": (__bridge NSString *)sub,
                @"category": (__bridge NSString *)cat, @"level": (__bridge NSString *)sev,
                @"date": stamp ? [fmt stringFromDate:stamp] : @""}];
            return true;
        } end:nil];
    [stream startWithSeconds:0]; icli_settle(seconds); [stream stopWithReason:IcliSyslogEndDuration];
    return @{@"entries": entries.copy, @"count": @(entries.count), @"truncated": @(truncated),
        @"source": @"unified_log", @"seconds": @(seconds)};
}
char *icli_syslog_json(double seconds, const char *process, int pid, const char *subsystem, const char *category,
    const char *message_contains, const char *level, int max_lines) {
    IcliSyslogMatcher *m = [[IcliSyslogMatcher alloc] initWithProcess:process pid:pid subsystem:subsystem
        category:category messageContains:message_contains level:level];
    if (!m) return icli_err_json(@"unknown log level");
    id live = icli_syslog_live_stream();
    return live ? icli_json(icli_syslog_capture(live, m, seconds, max_lines)) : icli_err_json(@"unified log stream unavailable");
}
void *icli_syslog_stream_open(const char *process, int pid, const char *subsystem, const char *category,
    const char *message_contains, const char *level, double seconds, long max_entries,
    IcliSyslogEntryHandler entry, IcliSyslogEndHandler end) {
    IcliSyslogMatcher *m = [[IcliSyslogMatcher alloc] initWithProcess:process pid:pid subsystem:subsystem
        category:category messageContains:message_contains level:level];
    id live = m && entry ? icli_syslog_live_stream() : nil;
    if (!live) return NULL;
    IcliSyslogStream *s = [[IcliSyslogStream alloc] initWithStream:live matcher:m maxEntries:max_entries entry:entry end:end];
    [s startWithSeconds:seconds]; return (void *)CFBridgingRetain(s);
}
void icli_syslog_stream_cancel(void *s) { if (s) [(__bridge IcliSyslogStream *)s stopWithReason:IcliSyslogEndCancelled]; }
void icli_syslog_stream_release(void *s) { if (s) { icli_syslog_stream_cancel(s); CFBridgingRelease(s); } }
