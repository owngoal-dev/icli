#import "IcliProbe.h"
#import <Foundation/Foundation.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Defined in IcliProbeRepl.m outside the public header; compiled directly by test-probe.sh.
bool icli_probe_source_is_incomplete(const char *source);

static int checks, failures, liveCounted;
typedef struct { const char *s, *w; } Case;

static void expect(bool ok, const char *fmt, ...) {
    checks++;
    if (ok) return;
    failures++;
    va_list ap; va_start(ap, fmt);
    fputs("FAIL: ", stderr); vfprintf(stderr, fmt, ap); fputc('\n', stderr);
    va_end(ap);
}
static NSString *take(char *s, NSString *fb) { NSString *r = s ? @(s) : fb; free(s); return r; }
static NSString *evalRaw(const char *src, NSString **out, NSString **err) {
    char *f = NULL, *p = NULL, *d = icli_probe_evaluate(src, &f, out ? &p : NULL);
    if (out) *out = take(p, @"");
    if (err) *err = take(f, nil); else free(f);
    return take(d, nil);
}
static NSString *eval(const char *src, NSString **out) {
    NSString *err = nil, *val = evalRaw(src, out, &err);
    if (!val) expect(false, "%s threw %s", src, (err ?: @"Unknown error").UTF8String);
    return val;
}
static NSString *checkOut(const char *src, NSString *want, bool cap, NSString *wantOut) {
    NSString *out = nil, *got = eval(src, cap ? &out : NULL);
    if (got) expect([got isEqualToString:want], "%s: expected %s, got %s", src, want.UTF8String, got.UTF8String);
    if (wantOut) expect([out isEqualToString:wantOut], "%s: expected out %s, got %s", src, wantOut.UTF8String, out.UTF8String);
    return out ?: @"";
}
static void throws(const char *src, NSString *frag) {
    NSString *err = nil, *got = evalRaw(src, NULL, &err);
    checks++;
    if (got) { failures++; fprintf(stderr, "FAIL: %s should have thrown, returned %s\n", src, got.UTF8String); return; }
    if (frag) expect([(err ?: @"") containsString:frag], "%s: expected %s in %s", src, frag.UTF8String, (err ?: @"").UTF8String);
}

#define N(a) (sizeof(a) / sizeof(*(a)))
static void EQ(const char *s, NSString *w) { (void)checkOut(s, w, false, nil); }
#define EQO(s, w, o) (void)checkOut(s, w, true, o)
#define OU(c) "ObjC.use('" c "')"
#define RUN(fn, ...) do { const Case _c[] = {__VA_ARGS__}; for (size_t _i = 0; _i < N(_c); _i++) fn(_c[_i].s, _c[_i].w ? @(_c[_i].w) : nil); } while (0)

@interface IcliProbeTestObject : NSObject
@end
@implementation IcliProbeTestObject
+ (instancetype)allocWithZone:(struct _NSZone *)z { liveCounted++; return [super allocWithZone:z]; }
- (instancetype)_initReplacingSelf { return [[IcliProbeTestObject alloc] init]; } // Leading '_' stays in init family.
- (NSString *)_secret { return @"secret"; }
- (NSString *)_secretWith:(NSString *)s { return [@"secret " stringByAppendingString:s]; }
- (void)dealloc { liveCounted--; }
@end

static void runtimeBasics(void) {
    expect(icli_probe_available(), "JavaScriptCore is available on the Mac");
    RUN(EQ, {"1 + 2", "3"}, {"'a' + 'b'", "ab"}, {"null", "null"}, {"undefined", "undefined"},
        {"[1, 2, 3].map(function (n) { return n * 2; })", "[2,4,6]"}, {"JSON.stringify({a: 1})", "{\"a\":1}"},
        {"({a: 1, b: [2]})", "{\"a\":1,\"b\":[2]}"}, {"var x = 5; x * x", "25"}, {"x + 1", "6"});
    RUN(throws, {"throw new Error('boom')", "boom"}, {"function (", "SyntaxError"},
        {"nothingHere()", "nothingHere"}, {"function inner() { throw new Error('deep'); }\ninner()", "inner"});
}

static void outputCapture(void) {
    EQO("console.log('one', 2, {a: 3}); 'done'", @"done", @"one 2 {\"a\":3}\n");
    EQO("console.error('to stderr'); 1", @"1", @"to stderr\n");
    EQO("2", @"2", @"");
    EQO("({toJSON: function () { print('describing'); return 'x'; }})", @"\"x\"", @"describing\n");
    NSString *err = nil, *out = nil, *val = evalRaw("print('before'); throw new Error('after')", &out, &err);
    expect(!val && [err containsString:@"after"], "error reported: %s", (err ?: @"").UTF8String);
    expect([out isEqualToString:@"before\n"], "output before error kept: %s", (out ?: @"(null)").UTF8String);
    const char *caps[] = {"for (var i = 0; i < 4000; i++) console.log('x'.repeat(1000)); 'capped'",
                          "console.log('x'.repeat(10 * 1024 * 1024)); 'capped'"};
    for (int i = 0; i < 2; i++) {
        out = checkOut(caps[i], @"capped", true, nil);
        expect(out.length == 1u << 20, "cap %d at 1 MiB, got %lu", i, (unsigned long)out.length);
    }
    // Cut lands before a surrogate pair so UTF-8 stays intact.
    out = checkOut("console.log('x'.repeat((1 << 20) - 1) + '\\u{1F600}'); 'capped'", @"capped", true, nil);
    expect(strlen(out.UTF8String) == (1u << 20) - 1, "cap keeps whole chars, got %zu", strlen(out.UTF8String));
    EQO("console.log('kept'); console.log('\\ud83d'); console.log('a\\0b'); 'x\\0y'", @"x\uFFFDy", @"kept\n\uFFFD\na\uFFFDb\n");
    EQ("'\\ud83d\\ude00'.slice(0, 1)", @"\uFFFD");
    EQ("'\\ud83d\\ude00'", @"\U0001F600");
    throws("throw new Error('half \\ud83d')", @"half \uFFFD");
}

static void bridgeBasics(void) {
    RUN(EQ, {"typeof " OU("NSProcessInfo"), "object"}, {OU("NSProcessInfo") ".$isClass", "true"});
    throws(OU("NoSuchClassHere"), @"No ObjC class");
    NSString *name = eval(OU("NSProcessInfo") ".processInfo().processName()", NULL);
    expect(name.length > 0, "processName returned a string: %s", name.UTF8String);
    RUN(EQ, {"typeof ObjC.classes.NSProcessInfo.processInfo().processName()", "string"},
        {OU("NSString") ".stringWithUTF8String_('hi')", "hi"},
        {"typeof " OU("NSString") ".stringWithUTF8String_('hi')", "string"},
        {OU("NSNumber") ".numberWithInt_(7) + 1", "8"}, {"typeof " OU("NSNumber") ".numberWithBool_(true)", "boolean"},
        {OU("NSDate") ".dateWithTimeIntervalSince1970_(0) instanceof Date", "true"}, {OU("NSNull") ".null()", "null"},
        {"var list = " OU("NSMutableArray") ".array(); list.count()", "0"},
        {"list.addObject_('first'); list.addObject_('second'); list.count()", "2"},
        {"list.objectAtIndex_(1)", "second"}, {"list.componentsJoinedByString_('-')", "first-second"},
        {"list.$value.join(',')", "first,second"}, {"Array.isArray(list.$value)", "true"},
        {"typeof list.$handle", "object"}, {"list.$class", "__NSArrayM"},
        {OU("IcliProbeTestObject") ".new()._secret()", "secret"},
        {OU("IcliProbeTestObject") ".new()._secretWith_('kept')", "secret kept"},
        {OU("IcliProbeTestObject") ".new()._secretWith('bare')", "secret bare"},
        {"var other = " OU("NSMutableArray") ".array();other['addObjectsFromArray:'](list); other.count()", "2"},
        {"var map = " OU("NSMutableDictionary") ".dictionary();map.setValue_forKey_('v', 'k'); map.objectForKey_('k')", "v"},
        {"JSON.stringify(map.$value)", "{\"k\":\"v\"}"},
        {OU("NSFileManager") ".defaultManager().fileExistsAtPath_('/')", "true"},
        {OU("NSFileManager") ".defaultManager().fileExistsAtPath_('/no/such/path')", "false"},
        {OU("NSString") ".stringWithUTF8String_('abc').length", "3"},
        {"String(" OU("NSMutableArray") ".array())", "(\n)"},
        {OU("NSMutableArray") ".alloc().init().count()", "0"},
        {OU("NSString") ".alloc()['initWithUTF8String:']('owned')", "owned"},
        {"var copied = list.mutableCopy(); copied.addObject_('third'); copied.count()", "3"},
        {"list.count()", "2"}, {OU("NSMutableArray") ".array().copy().$class", "__NSArray0"});
}

static void bridgeOwnershipAndRefusals(void) {
    // Non-placeholder allocations verify alloc/init/new ownership (zombies catch over-release).
    for (int r = 0; r < 20; r++) @autoreleasepool {
        (void)eval("for (var i = 0; i < 100; i++) { " OU("IcliProbeTestObject") ".alloc().init();"
                   " " OU("IcliProbeTestObject") ".alloc()._initReplacingSelf(); " OU("IcliProbeTestObject") ".new(); }", NULL);
    }
    for (int r = 0; r < 40 && liveCounted > 0; r++) @autoreleasepool {
        (void)eval("var junk = []; for (var i = 0; i < 200000; i++) junk.push({i: i}); junk = null", NULL);
    }
    expect(liveCounted == 0, "every initialized object released once, %d left", liveCounted);
    RUN(throws, {OU("NSProcessInfo") ".processInfo().noSuchMethodAtAll()", "does not respond to"},
        {OU("NSProxy") ".alloc().noSuchMethodAtAll()", "does not respond to"});
    RUN(EQ, {OU("NSProxy") ".alloc().self().$class", "NSProxy"}, {OU("NSProxy") ".alloc().$value.indexOf('<NSProxy')", "0"});
    RUN(throws, {OU("NSString") ".stringWithUTF8String_('\\ud83d')", "UTF-8 form"},
        {OU("NSMutableArray") ".array().addObject_('a', 'b')", "takes 1 argument"},
        {OU("NSMutableArray") ".array().addObject_()", "takes 1 argument"},
        {OU("NSProcessInfo") ".processInfo().operatingSystemVersion()", "not supported"},
        {OU("NSMutableArray") ".array().objectAtIndex_(4)", "raised"},
        {OU("NSMutableArray") ".array().addObject_(null)", "raised"},
        {"var a = " OU("NSMutableArray") ".array(); a.addObject_('x');a.enumerateObjectsUsingBlock_(function () {})", "block argument"});
}

static char *answerAPI(const char *req) {
    if (strstr(req, "\"method\":\"boom\"")) return strdup("{\"error\":{\"code\":\"invalid_operation\",\"message\":\"no\"}}");
    if (strstr(req, "\"method\":\"echo\"")) return strdup([NSString stringWithFormat:@"{\"result\":%s}", req].UTF8String);
    return strdup("{\"result\":null}");
}

static void filesAPIAndCompleteness(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"icli-probe-tests"];
    NSString *file = [dir stringByAppendingPathComponent:@"probe.txt"];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    const Case ops[] = {{"fs.write('%@', 'written by the probe')", "20"}, {"fs.read('%@')", "written by the probe"},
                        {"fs.stat('%@').type", "file"}, {"fs.stat('%@').size", "20"}};
    for (size_t i = 0; i < N(ops); i++) EQ([NSString stringWithFormat:@(ops[i].s), file].UTF8String, @(ops[i].w));
    EQ([NSString stringWithFormat:@"fs.ls('%@').join(',')", dir].UTF8String, @"probe.txt");
    RUN(throws, {"fs.read('/no/such/file/at/all')", NULL}, {"fs.ls('/no/such/directory')", NULL},
        {"fs.stat('/no/such/entry')", "lstat(/no/such/entry)"}, {"fs.stat('')", "Invalid argument"}, {"fs.stat('a\\0b')", "Invalid argument"});
    [fm removeItemAtPath:dir error:nil];

    throws("api('env.info')", @"no api handler");
    icli_probe_set_api_handler(answerAPI);
    RUN(EQ, {"JSON.stringify(api('echo'))", "{\"method\":\"echo\",\"params\":{}}"},
        {"JSON.stringify(api('echo', {with: 1}).params)", "{\"with\":1}"},
        {"JSON.stringify(api('echo', {n: NaN, i: Infinity, d: new Date(0)}).params)", "{\"n\":null,\"i\":null,\"d\":\"1970-01-01T00:00:00.000Z\"}"});
    RUN(throws, {"var cycle = {}; cycle.self = cycle; api('echo', cycle)", "cyclic"},
        {"api('echo', [1, 2])", "must be an object"}, {"api('boom')", "invalid_operation"});
    EQ("api('other')", @"null");
    icli_probe_set_api_handler(NULL);
    throws("api('again')", @"no api handler");

    RUN(EQ, {"typeof proc", "undefined"}, {"typeof exit", "undefined"},
        {"typeof api", "function"}, {"typeof fs.read", "function"}, {"typeof ObjC.use", "function"});
    const char *complete[] = {"1 + 1", "", "function f() {}", "'a {'", "\"}\"", "`line`", "1 // {",
        "1 /* { */", "'it\\'s'", "}", "/\\{/.test('{')", "var r = /['\"]/;", "return /\\{/.test(s)", "a / b / c"};
    const char *incomplete[] = {"function f() {", "[1, 2,", "f(", "`line", "1 /* {", "var x = (a / b", "var r = /[{/"};
    for (size_t i = 0; i < N(complete); i++) expect(!icli_probe_source_is_incomplete(complete[i]), "complete: %s", complete[i]);
    for (size_t i = 0; i < N(incomplete); i++) expect(icli_probe_source_is_incomplete(incomplete[i]), "incomplete: %s", incomplete[i]);
}

int main(void) {
    @autoreleasepool { runtimeBasics(); outputCapture(); bridgeBasics(); bridgeOwnershipAndRefusals(); filesAPIAndCompleteness(); }
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
