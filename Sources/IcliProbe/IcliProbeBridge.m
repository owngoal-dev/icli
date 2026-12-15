#import "IcliProbeBridge.h"
#import <objc/runtime.h>
#include <string.h>

// Resolved via dlopen/NSClassFromString so ld never links JavaScriptCore.
Class IcliProbeContextClass, IcliProbeValueClass;

static bool in_family(const char *name, const char *family) {
    while (*name == '_') name++;
    size_t n = strlen(family);
    return strncmp(name, family, n) == 0 && !(name[n] >= 'a' && name[n] <= 'z');
}

static bool returns_retained(const char *name) {
    static const char *const families[] = {"alloc", "new", "copy", "mutableCopy", "init"};
    for (size_t i = 0; i < sizeof(families) / sizeof(*families); i++) if (in_family(name, families[i])) return true;
    return false;
}

// Walk runtime classes rather than calling -isKindOfClass:, which raises on bare NSProxy.
static bool is_kind(id obj, Class kind) {
    for (Class c = object_getClass(obj); c; c = class_getSuperclass(c)) if (c == kind) return true;
    return false;
}

static bool is_value(id obj, bool collections) {
    Class list[] = {NSString.class, NSNumber.class, NSDate.class, NSNull.class, NSArray.class, NSDictionary.class};
    for (size_t i = 0; i < (collections ? 6u : 4u); i++) if (is_kind(obj, list[i])) return true;
    return false;
}

static bool is_nil_js(JSValue *v) { return v.isNull || v.isUndefined; }
static JSValue *js_undef(JSContext *ctx) { return [IcliProbeValueClass valueWithUndefinedInContext:ctx]; }
static JSValue *js_num(double d, JSContext *ctx) { return [IcliProbeValueClass valueWithDouble:d inContext:ctx]; }
static JSValue *js_obj(id obj, JSContext *ctx) {
    return obj ? [IcliProbeValueClass valueWithObject:obj inContext:ctx] : [IcliProbeValueClass valueWithNullInContext:ctx];
}
// Keep collections as handles so mutating methods see the original object; $value converts on demand.
static JSValue *js_result(id obj, JSContext *ctx) {
    return js_obj(obj && !is_value(obj, false) ? [IcliProbeObjCHandle handleFor:obj] : obj, ctx);
}

id icli_probe_throw(JSContext *ctx, NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    ctx.exception = [IcliProbeValueClass valueWithNewErrorFromMessage:msg inContext:ctx];
    return nil;
}

static id arg_object(JSValue *v) {
    if (is_nil_js(v)) return nil;
    id obj = [v toObject];
    return [obj isKindOfClass:IcliProbeObjCHandle.class] ? ((IcliProbeObjCHandle *)obj).target : obj;
}

static NSMethodSignature *method_sig(id target, SEL sel) {
    NSMethodSignature *sig = nil;
    // Bare NSProxy raises instead of returning nil; fall back to runtime metadata for lazy metaclasses.
    @try { sig = [target methodSignatureForSelector:sel]; } @catch (NSException *) {}
    if (sig) return sig;
    Method m = class_getInstanceMethod(object_getClass(target), sel);
    const char *types = m ? method_getTypeEncoding(m) : NULL;
    return types ? [NSMethodSignature signatureWithObjCTypes:types] : nil;
}

union ArgSlot {
    bool b; char c; unsigned char uc; short s; unsigned short us; int i; unsigned int ui;
    long l; unsigned long ul; long long ll; unsigned long long ull; float f; double d;
    void *p; const char *cs; Class cls; SEL sel; __unsafe_unretained id obj;
};

#define FAIL(...) return ((void)icli_probe_throw(ctx, __VA_ARGS__), false)

static bool fill_arg(union ArgSlot *slot, const char *t, JSValue *v, NSMutableArray *holds, JSContext *ctx) {
    t += strspn(t, "rnNoORV");
    switch (t[0]) {
    case '@': {
        // A JS function converts to a dictionary, not a block, and invoking it would jump into garbage.
        if (t[1] == '?' && !is_nil_js(v)) FAIL(@"Only null may be passed for the block argument");
        id obj = arg_object(v);
        if (obj) [holds addObject:obj];
        slot->obj = obj;
        return true;
    }
    case '#': {
        id obj = arg_object(v);
        if (obj && !object_isClass(obj)) FAIL(@"Expected a class argument, got %@", [obj class]);
        slot->cls = obj;
        return true;
    }
    case ':': { NSString *s = [v toString]; slot->sel = s.length ? NSSelectorFromString(s) : NULL; return true; }
    case '*': {
        if (is_nil_js(v)) { slot->cs = NULL; return true; }
        NSString *s = [v toString];
        const char *cs = s.UTF8String;
        if (!cs) FAIL(@"Expected a string argument with a UTF-8 form");
        [holds addObject:s];
        slot->cs = cs;
        return true;
    }
    case '^':
        if (is_nil_js(v)) { slot->p = NULL; return true; }
        FAIL(@"Only null may be passed for the pointer argument '%s'", t);
#define SET(code, field, cast, expr) case code: slot->field = (cast)(expr); return true;
        SET('B', b, bool, [v toBool])
        SET('c', c, char, [v toInt32])         SET('C', uc, unsigned char, [v toUInt32])
        SET('s', s, short, [v toInt32])        SET('S', us, unsigned short, [v toUInt32])
        SET('i', i, int, [v toInt32])          SET('I', ui, unsigned int, [v toUInt32])
        SET('l', l, long, [v toDouble])        SET('L', ul, unsigned long, [v toDouble])
        SET('q', ll, long long, [v toDouble])  SET('Q', ull, unsigned long long, [v toDouble])
        SET('f', f, float, [v toDouble])       SET('d', d, double, [v toDouble])
#undef SET
    default: FAIL(@"Arguments of type '%s' are not supported", t);
    }
}

#undef FAIL

static JSValue *read_return(NSInvocation *inv, const char *t, SEL sel, JSContext *ctx) {
    t += strspn(t, "rnNoORV");
    switch (t[0]) {
    case 'v': return js_undef(ctx);
    case '@': {
        void *raw = NULL; [inv getReturnValue:&raw];
        const char *name = sel_getName(sel);
        id obj = returns_retained(name) ? (__bridge_transfer id)raw : (__bridge id)raw;
        // alloc returns an uninitialized placeholder (e.g. NSString); keep it as a handle without converting.
        return obj && in_family(name, "alloc") ? js_obj([IcliProbeObjCHandle handleFor:obj], ctx) : js_result(obj, ctx);
    }
#define RET(code, T, expr) case code: { T r = 0; [inv getReturnValue:&r]; return (expr); }
#define NUM(code, T) RET(code, T, js_num((double)r, ctx))
        RET('#', Class, js_result(r, ctx))
        RET(':', SEL, js_obj(r ? NSStringFromSelector(r) : nil, ctx))
        RET('*', const char *, js_obj(r ? @(r) : nil, ctx))
        RET('B', bool, [IcliProbeValueClass valueWithBool:r inContext:ctx])
        RET('^', void *, r ? js_num((double)(uintptr_t)r, ctx) : js_obj(nil, ctx))
        NUM('c', char)      NUM('C', unsigned char)
        NUM('s', short)     NUM('S', unsigned short)
        NUM('i', int)       NUM('I', unsigned int)
        NUM('l', long)      NUM('L', unsigned long)
        NUM('q', long long) NUM('Q', unsigned long long)
        NUM('f', float)     NUM('d', double)
#undef NUM
#undef RET
    default: return ((void)icli_probe_throw(ctx, @"Return values of type '%s' are not supported", t), js_undef(ctx));
    }
}

@implementation IcliProbeObjCHandle
+ (instancetype)handleFor:(id)target {
    if (!target) return nil;
    IcliProbeObjCHandle *h = [self new];
    h->_target = target;
    return h;
}
- (BOOL)objcHandle { return YES; }
- (BOOL)isClassHandle { return object_isClass(_target); }
- (NSString *)className { return NSStringFromClass(object_isClass(_target) ? _target : [_target class]); }
- (JSValue *)plainValue {
    return js_obj(is_value(_target, true) ? _target : [self toString], [IcliProbeContextClass currentContext]);
}
- (NSString *)toString {
    NSString *desc = nil;
    @try { desc = [_target description]; }
    @catch (NSException *e) { desc = [NSString stringWithFormat:@"<%@: description threw %@>", self.className, e.name]; }
    return desc ?: [NSString stringWithFormat:@"<%@>", self.className];
}
- (JSValue *)sendSelectorNamed:(NSString *)name arguments:(JSValue *)arguments {
    JSContext *ctx = [IcliProbeContextClass currentContext];
    JSValue *undef = js_undef(ctx);
    SEL sel = name.length ? NSSelectorFromString(name) : NULL;
    if (!sel) return ((void)icli_probe_throw(ctx, @"A selector is required"), undef);
    NSMethodSignature *sig = method_sig(_target, sel);
    if (!sig) return ((void)icli_probe_throw(ctx, @"%@ does not respond to %@", self.className, name), undef);
    NSUInteger expected = sig.numberOfArguments - 2, given = [arguments[@"length"] toUInt32];
    if (given != expected) {
        icli_probe_throw(ctx, @"%@ takes %lu argument%s, got %lu", name,
                         (unsigned long)expected, expected == 1 ? "" : "s", (unsigned long)given);
        return undef;
    }
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.selector = sel; inv.target = _target;
    NSMutableArray *holds = [NSMutableArray array];
    union ArgSlot slots[expected > 0 ? expected : 1];
    for (NSUInteger i = 0; i < expected; i++) {
        if (!fill_arg(&slots[i], [sig getArgumentTypeAtIndex:i + 2], [arguments valueAtIndex:i], holds, ctx)) return undef;
        [inv setArgument:&slots[i] atIndex:(NSInteger)(i + 2)];
    }
    // init consumes its receiver while the alloc handle keeps its own ref; leaks on throw rather than over-releasing.
    if (!object_isClass(_target) && in_family(sel_getName(sel), "init")) (void)CFBridgingRetain(_target);
    @try { [inv invoke]; }
    @catch (NSException *e) { return ((void)icli_probe_throw(ctx, @"%@ raised %@: %@", name, e.name, e.reason ?: @""), undef); }
    return sig.methodReturnLength ? read_return(inv, sig.methodReturnType, sel, ctx) : undef;
}
@end
