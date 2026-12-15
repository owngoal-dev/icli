#import <Foundation/Foundation.h>
#import <stdatomic.h>
#import "Syslog.h"
#import "IcliJSON.h"

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)
#define PRECISE __attribute__((objc_precise_lifetime))
#define ALL M(NULL, 0, NULL, NULL, NULL, NULL)
#define LVL(l) M(NULL, 0, NULL, NULL, NULL, l)

@interface FakeEvent : NSObject
@property (copy) NSString *composedMessage, *process, *subsystem, *category;
@property unsigned long long logType;
@property int processIdentifier;
@property (copy) NSDate *date;
@end
@implementation FakeEvent
@end

static FakeEvent *ev(NSString *p, int pid, NSString *s, NSString *c, unsigned long long t, NSString *m) {
    FakeEvent *e = [FakeEvent new];
    e.process = p; e.processIdentifier = pid; e.subsystem = s; e.category = c;
    e.logType = t; e.composedMessage = m; e.date = [NSDate date];
    return e;
}
static FakeEvent *noiseEv(void) { return ev(@"noise", 9, @"com.example.noise", @"n", 0, @"noise"); }

@interface FakeStream : NSObject
@property (copy) void (^eventHandler)(id);
@property (copy) void (^invalidationHandler)(void);
@property (copy) NSArray<FakeEvent *> *events;
@property (atomic) BOOL invalidated, noise;
@property (atomic) int invalidations, threads;
@end
@implementation FakeStream
- (void)activate {
    void (^h)(id) = self.eventHandler; NSArray *events = self.events;
    [NSThread detachNewThreadWithBlock:^{
        for (FakeEvent *e in events) { if (self.invalidated) return; @autoreleasepool { h(e); } }
        while (self.noise && !self.invalidated) { @autoreleasepool { h(noiseEv()); } usleep(200); }
    }];
    for (int i = 1; i < self.threads; i++)
        [NSThread detachNewThreadWithBlock:^{ while (self.noise && !self.invalidated) @autoreleasepool { h(noiseEv()); } }];
}
- (void)finish:(BOOL)count { self.invalidated = YES; if (count) self.invalidations++; if (self.invalidationHandler) self.invalidationHandler(); }
- (void)invalidate { [self finish:YES]; }
- (void)dropConnection { [self finish:NO]; }
@end

static FakeStream *makeFake(NSArray *events, BOOL noise, int threads) {
    FakeStream *f = [FakeStream new]; f.events = events; f.noise = noise; f.threads = threads; return f;
}
static IcliSyslogMatcher *M(const char *p, int pid, const char *s, const char *c, const char *m, const char *l) {
    return [[IcliSyslogMatcher alloc] initWithProcess:p pid:pid subsystem:s category:c messageContains:m level:l];
}
static BOOL hit(IcliSyslogMatcher *m, FakeEvent *e) {
    return [m matchesProcess:e.process pid:e.processIdentifier subsystem:e.subsystem category:e.category type:e.logType message:e.composedMessage];
}

@interface Counters : NSObject { @public atomic_long entries, delivered; atomic_int ends, reason; } @end
@implementation Counters
- (instancetype)init {
    if ((self = [super init])) { atomic_init(&entries, 0); atomic_init(&delivered, 0); atomic_init(&ends, 0); atomic_init(&reason, 0); }
    return self;
}
@end
typedef struct { long entries, delivered; int ends, reason; } Result;
static Result snap(Counters *c) { return (Result){atomic_load(&c->entries), atomic_load(&c->delivered), atomic_load(&c->ends), atomic_load(&c->reason)}; }
static void waitEnd(Counters *c) { for (int i = 0; i < 400 && !atomic_load(&c->ends); i++) usleep(5000); }

static IcliSyslogStream *openListen(FakeStream *fake, IcliSyslogMatcher *m, long max, Counters *c, bool (^body)(long, CFStringRef)) {
    atomic_store(&c->delivered, -1);
    return [[IcliSyslogStream alloc] initWithStream:fake matcher:m maxEntries:max
        entry:^bool(CFStringRef p, int pid, CFStringRef s, CFStringRef cat, CFStringRef l, CFStringRef msg, double d) {
            long n = atomic_fetch_add(&c->entries, 1) + 1;
            return body ? body(n, msg) : true;
        }
        end:^(IcliSyslogEnd reason, long delivered) {
            atomic_store(&c->reason, reason); atomic_store(&c->delivered, delivered); atomic_fetch_add(&c->ends, 1);
        }];
}

static Result runStream(FakeStream *fake, IcliSyslogMatcher *m, long max, double secs, useconds_t settle,
                        bool (^body)(long, CFStringRef), void (^act)(IcliSyslogStream *, Counters *)) {
    Counters *c = [Counters new];
    PRECISE IcliSyslogStream *s = openListen(fake, m, max, c, body);
    [s startWithSeconds:secs];
    if (act) act(s, c); else { waitEnd(c); if (settle) usleep(settle); }
    return snap(c);
}

static void filtersAndCap(void) {
    FakeEvent *net = ev(@"SpringBoard", 50, @"com.example.net", @"http", 0x10, @"Marker-42 loaded");
    struct { const char *p; int pid; const char *s, *c, *m, *l; BOOL want; } cases[] = {
        {NULL, 0, NULL, NULL, NULL, NULL, YES}, {"", 0, "", "", "", "all", YES},
        {NULL, 0, "com.example", NULL, NULL, NULL, YES}, {NULL, 0, "com.example.net", NULL, NULL, NULL, YES},
        {NULL, 0, "com.exam", NULL, NULL, NULL, NO}, {NULL, 0, "com.example.net.http", NULL, NULL, NULL, NO},
        {NULL, 0, NULL, "http", NULL, NULL, YES}, {NULL, 0, NULL, "htt", NULL, NULL, NO},
        {NULL, 0, NULL, NULL, "Marker-42", NULL, YES}, {NULL, 0, NULL, NULL, "marker-42", NULL, NO},
        {"springb", 0, NULL, NULL, NULL, NULL, YES}, {"backboardd", 0, NULL, NULL, NULL, NULL, NO},
        {NULL, 50, NULL, NULL, NULL, NULL, YES}, {NULL, 51, NULL, NULL, NULL, NULL, NO},
    };
    for (size_t i = 0; i < sizeof(cases)/sizeof(*cases); i++)
        CHECK(hit(M(cases[i].p, cases[i].pid, cases[i].s, cases[i].c, cases[i].m, cases[i].l), net) == cases[i].want, "filter %zu", i);
    CHECK(!hit(M(NULL, 0, "com.example", NULL, NULL, NULL), ev(@"x", 1, nil, nil, 0, @"m")), "nil subsystem");
    unsigned long long types[] = {0x02, 0x01, 0x00, 0x10, 0x11};
    const char *levels[] = {"debug", "info", "default", "error", "fault"};
    for (int l = 0; l < 5; l++) for (int t = 0; t < 5; t++)
        CHECK(hit(LVL(levels[l]), ev(@"p", 1, @"s", @"c", types[t], @"m")) == (t >= l), "%s/%llx", levels[l], types[t]);
    CHECK(hit(LVL("notice"), ev(@"p", 1, @"s", @"c", 0, @"m")), "notice == default");
    CHECK(!hit(LVL("error"), ev(@"p", 1, @"s", @"c", 0x40, @"m")), "unknown type ranks default");
    CHECK(LVL("verbose") == nil, "unknown level refused");
    CHECK([icli_syslog_severity(0) isEqual:@"notice"] && [icli_syslog_severity(0x11) isEqual:@"fault"], "severity names");

    NSMutableArray *events = [NSMutableArray array];
    for (int i = 0; i < 4001; i++)
        [events addObject:i == 2000 ? ev(@"Target", 77, @"com.example.tweak", @"load", 0, @"Marker-42 loaded")
                                    : ev(@"noise", 9, @"com.example.noise", @"n", 0x10, @"unrelated")];
    FakeStream *s = makeFake(events, NO, 1);
    NSDictionary *r = icli_syslog_capture(s, M(NULL, 0, "com.example.tweak", NULL, "Marker-42", NULL), 1.0, 5);
    NSArray *e = r[@"entries"];
    CHECK(e.count == 1 && [e[0][@"message"] isEqual:@"Marker-42 loaded"], "marker behind flood: %s", r.description.UTF8String);
    CHECK([r[@"truncated"] isEqual:@NO] && [e.firstObject[@"pid"] isEqual:@77] && [e.firstObject[@"level"] isEqual:@"notice"], "entry fields");
    for (int i = 0; i < 200 && !s.invalidated; i++) usleep(5000);
    CHECK(s.invalidations == 1, "capture invalidates once");
    r = icli_syslog_capture(makeFake(events, NO, 1), M("noise", 0, NULL, NULL, NULL, "error"), 1.0, 5);
    CHECK([r[@"count"] isEqual:@5] && [r[@"truncated"] isEqual:@YES], "cap counts matches and sets truncated");
}

static void lifecycleAndConcurrency(void) {
    IcliSyslogMatcher *all = ALL;
    FakeStream *fake = makeFake(nil, YES, 1);
    runStream(fake, all, 0, 0, 0, nil, ^(IcliSyslogStream *s, Counters *c) {
        for (int i = 0; i < 2000 && atomic_load(&c->entries) < 50; i++) usleep(1000);
        [s stopWithReason:IcliSyslogEndCancelled];
        long atStop = atomic_load(&c->entries); usleep(50000); waitEnd(c);
        CHECK(atomic_load(&c->entries) == atStop && atomic_load(&c->ends) == 1 && atomic_load(&c->reason) == IcliSyslogEndCancelled, "cancel");
        [s stopWithReason:IcliSyslogEndCancelled]; usleep(20000);
        CHECK(atomic_load(&c->ends) == 1 && fake.invalidations == 1, "second stop is a no-op");
    });
    {
        Counters *c = [Counters new]; __block IcliSyslogStream *s;
        s = openListen(makeFake(nil, YES, 1), all, 0, c, ^bool(long n, CFStringRef m) { if (n == 10) [s stopWithReason:IcliSyslogEndCancelled]; return true; });
        [s startWithSeconds:0]; waitEnd(c); usleep(20000);
        Result r = snap(c); s = nil;
        CHECK(r.entries == 10 && r.reason == IcliSyslogEndCancelled && r.delivered == 10, "stop in handler: %ld/%ld", r.entries, r.delivered);
    }
    runStream(makeFake(nil, YES, 1), all, 0, 0, 0, ^bool(long n, CFStringRef m) { return n < 7; }, ^(IcliSyslogStream *s, Counters *c) {
        waitEnd(c); usleep(20000); Result r = snap(c);
        CHECK(r.entries == 7 && r.reason == IcliSyslogEndStopped && s.delivered == 7, "handler false");
    });
    NSMutableArray *events = [NSMutableArray array];
    for (int i = 0; i < 100; i++) [events addObject:ev(@"p", 1, i % 2 ? @"com.example.a" : @"com.example.b", @"c", 0, @"m")];
    Result r = runStream(makeFake(events, NO, 1), M(NULL, 0, "com.example.a", NULL, NULL, NULL), 20, 0, 20000, nil, nil);
    CHECK(r.entries == 20 && r.reason == IcliSyslogEndEntryLimit, "entry limit");

    fake = makeFake(nil, YES, 1); NSDate *t0 = [NSDate date];
    r = runStream(fake, all, 0, 0.3, 0, nil, nil);
    NSTimeInterval took = -t0.timeIntervalSinceNow;
    CHECK(r.reason == IcliSyslogEndDuration && took >= 0.29 && took < 1.5 && fake.invalidated, "duration %.2fs", took);

    fake = makeFake(nil, YES, 1);
    r = runStream(fake, all, 0, 0, 0, nil, ^(IcliSyslogStream *s, Counters *c) { usleep(20000); [fake dropConnection]; waitEnd(c); });
    CHECK(r.reason == IcliSyslogEndInterrupted && r.ends == 1, "interrupted");
    {
        Counters *c = [Counters new]; fake = makeFake(nil, YES, 1);
        @autoreleasepool { PRECISE IcliSyslogStream *s = openListen(fake, all, 0, c, nil); [s startWithSeconds:0]; usleep(20000); }
        usleep(20000); long after = atomic_load(&c->entries); usleep(20000); r = snap(c);
        CHECK(fake.invalidated && r.ends == 1 && r.reason == IcliSyslogEndCancelled && r.entries == after, "released cancels");
    }
    int over[2] = {0, 0};
    for (int t = 0; t < 100; t++) for (int m = 0; m < 2; m++)
        if (runStream(makeFake(nil, YES, 4), all, m == 0 ? 1 : 0, 0, 2000, ^bool(long n, CFStringRef msg) { usleep(200); return m == 0; }, nil).entries > 1) over[m]++;
    CHECK(over[0] == 0 && over[1] == 0, "concurrency races: limit=%d false=%d", over[0], over[1]);
}

static void malformedStrings(void) {
    unichar broken[] = {'b', 'a', 'd', ' ', 0xD800, ' ', 'e', 'n', 'd'}, nul[] = {'a', 0, 'b'};
    NSString *lone = [NSString stringWithCharacters:broken length:9], *embedded = [NSString stringWithCharacters:nul length:3], *repaired = @"bad \uFFFD end";
    NSArray *events = @[ev(@"p", 1, lone, @"c", 0, lone), ev(@"p", 1, @"s", @"c", 0, embedded)];
    NSMutableArray *seen = [NSMutableArray array];
    runStream(makeFake(events, NO, 1), ALL, 2, 0, 0, ^bool(long n, CFStringRef msg) {
        [seen addObject:msg ? [(__bridge NSString *)msg copy] : @"(null)"]; return true;
    }, nil);
    CHECK(seen.count == 2 && [seen[0] isEqual:repaired] && [seen[1] length] == 3, "handler strings: %s", seen.description.UTF8String);
    NSDictionary *r = icli_syslog_capture(makeFake(events, NO, 1), ALL, 0.5, 10);
    NSArray *e = r[@"entries"];
    CHECK(e.count == 2 && [e[0][@"message"] isEqual:repaired] && [e[0][@"subsystem"] isEqual:repaired] && [e[1][@"message"] isEqual:embedded], "capture strings");
    char *json = icli_json(r);
    CHECK(json && strstr(json, "bad \xef\xbf\xbd end"), "capture serializes: %s", json ?: "(null)");
    free(json);
}

int main(void) {
    @autoreleasepool { filtersAndCap(); lifecycleAndConcurrency(); malformedStrings(); }
    if (failures) { fprintf(stderr, "%d syslog check(s) failed\n", failures); return 1; }
    puts("syslog filters and stream: all checks passed");
    return 0;
}
