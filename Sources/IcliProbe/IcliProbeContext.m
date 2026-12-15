#import "IcliProbe.h"
#import "IcliProbeBridge.h"
#include <dlfcn.h>
#include <sys/stat.h>
#include <unistd.h>

static JSContext *g_ctx;
static NSMutableString *g_output; // nil writes directly to stdout/stderr
static char *(*g_api_handler)(const char *);
static const NSUInteger kOutputLimit = 1 << 20; // UTF-16 units (~1 MiB ASCII)

bool icli_probe_available(void) {
    if (IcliProbeContextClass && IcliProbeValueClass) return true;
    if (!dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_LAZY | RTLD_GLOBAL))
        dlopen("JavaScriptCore.framework/JavaScriptCore", RTLD_LAZY | RTLD_GLOBAL);
    IcliProbeContextClass = NSClassFromString(@"JSContext");
    IcliProbeValueClass = NSClassFromString(@"JSValue");
    return IcliProbeContextClass && IcliProbeValueClass;
}

void icli_probe_set_api_handler(char *(*handler)(const char *)) { g_api_handler = handler; }

// Replace NUL and unpaired surrogates with U+FFFD so UTF-8/C strings don't truncate or fail.
static NSString *c_safe(NSString *text) {
    const char *bytes = text.UTF8String;
    if (bytes && strlen(bytes) == [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return text;
    return [text stringByReplacingOccurrencesOfString:@"[\\x{0}\\p{Cs}]" withString:@"\uFFFD"
                                              options:NSRegularExpressionSearch range:NSMakeRange(0, text.length)];
}

static void write_output(int fd, NSString *text) {
    text = c_safe(text);
    if (!text.length) return;
    if (g_output) {
        if (g_output.length >= kOutputLimit) return;
        NSUInteger room = kOutputLimit - g_output.length;
        // Cut on a composed-character boundary so we never split a surrogate pair.
        if (text.length > room) text = [text substringToIndex:[text rangeOfComposedCharacterSequenceAtIndex:room].location];
        [g_output appendString:text];
        return;
    }
    FILE *stream = fd == 2 ? stderr : stdout;
    fputs(text.UTF8String ?: "", stream);
    fflush(stream);
}

// proc.run and exit() are intentionally omitted because the probe runs inline in the caller.
static NSString *const kPrelude =
    @"(function (g) {\n"
    @"  'use strict';\n"
    @"  var isObj = v => v !== null && typeof v === 'object';\n"
    @"  function describe(v) {\n"
    @"    if (typeof v === 'string') return v;\n"
    @"    if (isObj(v) && v.objcHandle !== true && v.$handle === undefined) try { return JSON.stringify(v); } catch (e) {}\n"
    @"    return String(v);\n"
    @"  }\n"
    @"  function selectorFor(n, c) {\n"
    @"    if (n.indexOf(':') >= 0) return n;\n"
    @"    var lead = /^_*/.exec(n)[0], rest = n.slice(lead.length);\n"
    @"    return lead + (rest.indexOf('_') >= 0 ? rest.replace(/_/g, ':') : rest + ':'.repeat(c));\n"
    @"  }\n"
    @"  var unwrap = v => isObj(v) && v.$handle !== undefined ? v.$handle : v;\n"
    @"  var box = v => isObj(v) && v.objcHandle === true ? wrap(v) : v;\n"
    @"  function wrap(h) {\n"
    @"    var str = () => h.toString();\n"
    @"    return new Proxy({}, { get(_, p) {\n"
    @"      if (p === Symbol.toPrimitive || p === 'toString' || p === 'inspect') return str;\n"
    @"      if (p === Symbol.toStringTag || p === '$class') return h.className;\n"
    @"      if (typeof p === 'symbol') return undefined;\n"
    @"      if (p === '$handle') return h;\n"
    @"      if (p === '$isClass') return h.isClassHandle;\n"
    @"      if (p === '$value') return h.plainValue();\n"
    @"      return (...a) => box(h.send(selectorFor(p, a.length), a.map(unwrap)));\n"
    @"    } });\n"
    @"  }\n"
    @"  var ObjC = {\n"
    @"    use(n) { var h = g.__objc_class(n); if (!h) throw new Error('No ObjC class named ' + n); return wrap(h); },\n"
    @"    wrap: box,\n"
    @"    classes: new Proxy({}, { get(_, n) { return typeof n === 'string' ? ObjC.use(n) : undefined; } }),\n"
    @"  };\n"
    @"  var out = fd => (...a) => g.__write(fd, a.map(describe).join(' ') + '\\n'), log = out(1), err = out(2);\n"
    @"  g.print = log; g.console = { log, info: log, warn: err, error: err };\n"
    @"  g.fs = { ls: g.__fs_list, read: g.__fs_read, write: g.__fs_write, stat: g.__fs_stat };\n"
    @"  g.api = (m, p) => {\n"
    @"    if (p == null) p = {};\n"
    @"    else if (Object.prototype.toString.call(p) !== '[object Object]') throw new TypeError('api() params must be an object');\n"
    @"    m = String(m);\n"
    @"    return g.__api(m, JSON.stringify({ method: m, params: p }));\n"
    @"  };\n"
    @"  g.sleep = g.__sleep; g.ObjC = ObjC; g.__describe = describe;\n"
    @"})(this);\n";

#define THROW(...) return icli_probe_throw([IcliProbeContextClass currentContext], __VA_ARGS__)

static id fs_ok(id val, NSError *err, NSString *fallback) {
    return val ?: icli_probe_throw([IcliProbeContextClass currentContext], @"%@", err.localizedDescription ?: fallback);
}

static bool probe_start(void) {
    if (g_ctx) return true;
    if (!icli_probe_available()) return false;
    // Leave exceptionHandler unset so uncaught errors stay in ctx.exception.
    JSContext *ctx = [[IcliProbeContextClass alloc] init];
    if (!ctx) return false;
    ctx.name = @"icli-probe";
    ctx[@"__write"] = ^(double fd, NSString *text) { write_output((int)fd, text ?: @""); };
    ctx[@"__objc_class"] = ^id(NSString *n) { return n.length ? [IcliProbeObjCHandle handleFor:NSClassFromString(n)] : nil; };
    ctx[@"__sleep"] = ^(double ms) { if (ms > 0 && ms < 600000) usleep((useconds_t)(ms * 1000)); };
    ctx[@"__fs_list"] = ^id(NSString *path) {
        NSError *e = nil;
        NSArray *a = [NSFileManager.defaultManager contentsOfDirectoryAtPath:path ?: @"" error:&e];
        return fs_ok([a sortedArrayUsingSelector:@selector(compare:)], e, @"Could not list the directory");
    };
    ctx[@"__fs_read"] = ^id(NSString *path) {
        NSError *e = nil;
        NSData *raw = [NSData dataWithContentsOfFile:path ?: @"" options:0 error:&e];
        NSData *d = fs_ok(raw, e, @"Could not read the file");
        if (!d) return nil;
        NSString *text = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        if (!text) THROW(@"%@ is not UTF-8 text; read it with the files API instead", path);
        return text;
    };
    ctx[@"__fs_write"] = ^id(NSString *path, NSString *text) {
        NSError *e = nil;
        NSData *d = [text ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
        bool ok = [d writeToFile:path ?: @"" options:NSDataWritingAtomic error:&e];
        return fs_ok(ok ? @(d.length) : nil, e, @"Could not write the file");
    };
    ctx[@"__fs_stat"] = ^id(NSString *path) {
        char name[PATH_MAX];
        struct stat st;
        // Avoid -fileSystemRepresentation, which throws on empty paths or embedded NULs.
        bool ok = [path getFileSystemRepresentation:name maxLength:sizeof name];
        if (!ok || lstat(name, &st) != 0) { int err = ok ? errno : EINVAL; THROW(@"lstat(%@): %s", path, strerror(err)); }
        NSString *kind = S_ISREG(st.st_mode) ? @"file" : S_ISDIR(st.st_mode) ? @"directory"
                       : S_ISLNK(st.st_mode) ? @"symlink" : @"other";
        return @{@"type": kind, @"size": @(st.st_size), @"mode": [NSString stringWithFormat:@"%o", st.st_mode & 07777],
                 @"uid": @(st.st_uid), @"gid": @(st.st_gid), @"mtime": @(st.st_mtimespec.tv_sec)};
    };
    // Request is JSON.stringify'd in JS so NaN, Date, cycles, and lone surrogates follow JS rules instead of throwing.
    ctx[@"__api"] = ^id(NSString *method, NSString *request) {
        if (!g_api_handler) THROW(@"This probe has no api handler");
        char *reply = g_api_handler(request.UTF8String);
        if (!reply) THROW(@"%@ returned nothing", method);
        NSData *data = [NSData dataWithBytesNoCopy:reply length:strlen(reply) freeWhenDone:YES];
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:NSDictionary.class]) THROW(@"%@ returned a malformed reply", method);
        NSDictionary *err = obj[@"error"];
        if ([err isKindOfClass:NSDictionary.class]) THROW(@"%@: %@", err[@"code"] ?: @"error", err[@"message"] ?: @"failed");
        return obj[@"result"] ?: NSNull.null;
    };
    [ctx evaluateScript:kPrelude withSourceURL:[NSURL URLWithString:@"icli-probe://prelude.js"]];
    if (ctx.exception) { NSLog(@"icli probe: the prelude failed: %@", [ctx.exception toString]); return false; }
    g_ctx = ctx;
    return true;
}

#undef THROW

static NSString *describe_value(JSValue *v) {
    if (!v) return @"undefined";
    JSValue *fn = g_ctx[@"__describe"], *text = fn.isObject ? [fn callWithArguments:@[v]] : nil;
    return text.isString ? [text toString] : ([v toString] ?: @"undefined");
}

static NSString *describe_exception(JSValue *ex) {
    NSString *msg = [ex toString] ?: @"Unknown error";
    JSValue *stack = ex.isObject ? ex[@"stack"] : nil;
    if (!stack.isString) return msg;
    NSString *trace = [[stack toString] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return trace.length ? [NSString stringWithFormat:@"%@\n%@", msg, trace] : msg;
}

char *icli_probe_evaluate(const char *source, char **error, char **output) {
    if (error) *error = NULL;
    if (output) *output = NULL;
    if (!probe_start()) {
        if (error) *error = strdup(icli_probe_available() ? "The probe could not start" : "This platform has no JavaScriptCore");
        return NULL;
    }
    g_output = output ? [NSMutableString string] : nil;
    g_ctx.exception = nil;
    JSValue *v = [g_ctx evaluateScript:@(source ?: "") withSourceURL:[NSURL URLWithString:@"icli-probe://probe.js"]];
    JSValue *ex = g_ctx.exception;
    g_ctx.exception = nil;
    // Describe while still capturing output because toString/toJSON may print.
    NSString *described = ex ? nil : describe_value(v);
    if (output) *output = strdup(g_output.UTF8String ?: "");
    g_output = nil;
    if (ex) {
        if (error) *error = strdup(c_safe(describe_exception(ex)).UTF8String ?: "Unknown error");
        return NULL;
    }
    return strdup(c_safe(described).UTF8String ?: "undefined");
}
