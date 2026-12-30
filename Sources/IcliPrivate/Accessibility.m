#import "IcliPrivate.h"
#import "IcliJSON.h"
#import <UIKit/UIKit.h>
#import <os/lock.h>
#import <unistd.h>

extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

typedef CFTypeRef AXElement;
static AXElement (*createApp)(pid_t);
static int (*copyAttributes)(AXElement, CFArrayRef, uint32_t, CFArrayRef *);
static int (*copyAttribute)(AXElement, CFStringRef, CFTypeRef *), (*setTimeout)(AXElement, float), (*hitTest)(AXElement, AXElement *, float, float);
static Boolean (*getAXValue)(CFTypeRef, int, void *);
// Only restore switches this process flipped on, leaving owner-enabled ones (e.g. VoiceOver) untouched.
static struct { Boolean (*get)(void); void (*set)(Boolean); BOOL owned; } sSw[2]; // 0 automation, 1 application
static os_unfair_lock switchLock = OS_UNFAIR_LOCK_INIT;

void icli_ax_restore_switches(void) {
    os_unfair_lock_lock(&switchLock);
    for (int i = 0; i < 2; i++) { if (sSw[i].owned && sSw[i].set) sSw[i].set(false); sSw[i].owned = NO; }
    os_unfair_lock_unlock(&switchLock);
}

static BOOL enableSwitches(void) {
    os_unfair_lock_lock(&switchLock);
    BOOL need[2];
    for (int i = 0; i < 2; i++) need[i] = sSw[i].get && sSw[i].set && !sSw[i].get();
    if (need[0] || need[1]) {
        static dispatch_once_t once;
        dispatch_once(&once, ^{ atexit(icli_ax_restore_switches); });
        for (int i = 1; i >= 0; i--) if (need[i]) { sSw[i].set(true); sSw[i].owned = YES; }
    }
    os_unfair_lock_unlock(&switchLock);
    return need[0] || need[1];
}

static BOOL prepareAX(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *ax = icli_priv_framework("AXRuntime"), *a11y = icli_framework("/usr/lib/libAccessibility.dylib");
        if (a11y) {
            sSw[1].get = dlsym(a11y, "_AXSApplicationAccessibilityEnabled"); sSw[1].set = dlsym(a11y, "_AXSApplicationAccessibilitySetEnabled");
            sSw[0].get = dlsym(a11y, "_AXSAutomationEnabled"); sSw[0].set = dlsym(a11y, "_AXSSetAutomationEnabled");
        }
        if (!ax) return;
        void (*client)(uint32_t) = dlsym(ax, "__AXSetRequestingClient"); if (client) client(2);
        uint64_t (*override)(uint64_t) = dlsym(ax, "_AXOverrideRequestingClientType"); if (override) override(2);
        createApp = dlsym(ax, "_AXUIElementCreateAppElementWithPid"); copyAttribute = dlsym(ax, "AXUIElementCopyAttributeValue");
        copyAttributes = dlsym(ax, "AXUIElementCopyMultipleAttributeValues");
        setTimeout = dlsym(ax, "AXUIElementSetMessagingTimeout"); getAXValue = dlsym(ax, "AXValueGetValue");
        hitTest = dlsym(ax, "AXUIElementCopyElementAtPosition");
    });
    return createApp && copyAttribute && getAXValue;
}

static id attribute(AXElement el, uint32_t key) {
    CFTypeRef val = NULL;
    if (copyAttribute(el, (CFStringRef)(uintptr_t)key, &val)) { if (val) CFRelease(val); return nil; }
    return CFBridgingRelease(val);
}
static NSString *axString(id v) { return [v isKindOfClass:NSString.class] ? v : @""; }
static AXElement openAppRoot(int pid) { AXElement r = createApp(pid); if (r && setTimeout) setTimeout(r, 0.5f); return r; }
// SpringBoard reports frames in fixed (portrait) space; apps report upright interface coordinates.
static BOOL framesInFixedSpace(pid_t pid) {
    char path[4096] = {0};
    return proc_pidpath(pid, path, sizeof(path)) > 0 && strcmp(path, "/System/Library/CoreServices/SpringBoard.app/SpringBoard") == 0;
}

// AXRuntime accepts NSNumber attribute IDs for batch reads and integer keys for
// single-attribute reads. Options = 0 preserves one slot per requested key;
// missing or unsupported attributes come back as AXError AXValues or NSNull.
static NSArray *elementAttributes(AXElement element) {
    if (!copyAttributes) return nil;
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ keys = @[@2003, @2001, @2006, @5019, @2004, @2007]; });
    CFArrayRef values = NULL;
    int status = copyAttributes(element, (__bridge CFArrayRef)keys, 0, &values);
    if (!values) return nil;
    NSArray *items = CFBridgingRelease(values);
    return !status && [items isKindOfClass:NSArray.class] && items.count == keys.count ? items : nil;
}

static BOOL extractRect(id value, CGRect *out) {
    return value && value != NSNull.null && getAXValue((__bridge CFTypeRef)value, 3, out)
        && isfinite(out->origin.x) && isfinite(out->origin.y) && isfinite(out->size.width) && isfinite(out->size.height);
}

static NSDictionary *serializeElement(AXElement el, BOOL fixedSpace) {
    if (setTimeout) setTimeout(el, 0.25f);
    NSArray *items = elementAttributes(el);
    CGRect f = CGRectZero;
    if (items && !extractRect(items[0], &f)) items = nil;
    if (!items && !extractRect(attribute(el, 2003), &f)) return nil;
    id label = items ? items[1] : attribute(el, 2001), text = items ? items[2] : attribute(el, 2006),
       ident = items ? items[3] : attribute(el, 5019), tv = items ? items[4] : attribute(el, 2004);
    uint64_t traits = [tv respondsToSelector:@selector(unsignedLongLongValue)] ? [tv unsignedLongLongValue] : 0;
    BOOL enabled = (traits & UIAccessibilityTraitNotEnabled) == 0;
    BOOL clickable = enabled && f.size.width > 0 && f.size.height > 0
        && ((traits & (UIAccessibilityTraitButton | UIAccessibilityTraitLink | UIAccessibilityTraitAdjustable)) || !(traits & UIAccessibilityTraitStaticText));
    NSString *role = (traits & UIAccessibilityTraitButton) ? @"button" : (traits & UIAccessibilityTraitStaticText) ? @"text" : @"element";
    IcliScreenMetrics m = icli_screen_metrics();
    CGPoint pt = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f)), act;
    // Guard against NaN activation points/values because NSJSONSerialization throws on them.
    id pv = items ? items[5] : attribute(el, 2007);
    if (pv && pv != NSNull.null && getAXValue((__bridge CFTypeRef)pv, 1, &act) && isfinite(act.x) && isfinite(act.y)) pt = act;
    if (fixedSpace) {
        double x1, y1, x2, y2, px, py;
        icli_screen_fixed_to_point(CGRectGetMinX(f), CGRectGetMinY(f), &x1, &y1);
        icli_screen_fixed_to_point(CGRectGetMaxX(f), CGRectGetMaxY(f), &x2, &y2);
        f = CGRectStandardize(CGRectMake(x1, y1, x2 - x1, y2 - y1));
        icli_screen_fixed_to_point(pt.x, pt.y, &px, &py); pt = CGPointMake(px, py);
    }
    return @{
        @"label": axString(label), @"identifier": axString(ident),
        @"value": [text isKindOfClass:NSString.class] || ([text isKindOfClass:NSNumber.class] && isfinite([text doubleValue])) ? text : @"",
        @"role": role, @"traits": @(traits), @"enabled": @(enabled), @"clickable": @(clickable),
        @"visible": @(!CGRectIsEmpty(CGRectIntersection(f, CGRectMake(0, 0, m.width, m.height)))),
        @"frame": @{@"x": @(f.origin.x), @"y": @(f.origin.y), @"width": @(f.size.width), @"height": @(f.size.height)},
        @"x": @(pt.x), @"y": @(pt.y),
    };
}

// SpringBoard draws alerts, the paste question and notifications over the app in
// front. Its status bar is always there, carries a trait of its own, and is no overlay.
static NSDictionary *overlayNode(NSDictionary *node) {
    if (!node || ([node[@"traits"] unsignedLongLongValue] & (1ull << 58))) return nil;
    NSMutableDictionary *marked = [node mutableCopy];
    marked[@"system"] = @YES;
    return marked;
}

// Serializes what `pid` shows, up to the limits; answers the AX error, 0 without one.
static int appendElements(int pid, BOOL overlay, NSMutableArray *rows, NSUInteger max, NSTimeInterval deadline, BOOL *truncated) {
    AXElement root = openAppRoot(pid);
    if (!root) return -1;
    // Allow a busy foreground process one bounded tree fetch within the shared
    // 5-second query deadline, keeping hit-testing and per-element timeouts unchanged.
    if (setTimeout) {
        double budget = deadline - NSProcessInfo.processInfo.systemUptime - 0.25;
        setTimeout(root, (float)fmax(0.5, fmin(overlay ? 1.75 : 4.5, budget)));
    }
    CFTypeRef value = NULL;
    int error = copyAttribute(root, (CFStringRef)(uintptr_t)3015, &value);
    CFRelease(root);
    if (error || !value || CFGetTypeID(value) != CFArrayGetTypeID()) { if (value) CFRelease(value); return error ?: -1; }
    BOOL fixedSpace = framesInFixedSpace(pid);
    for (id el in (NSArray *)CFBridgingRelease(value)) {
        if (rows.count >= max || NSProcessInfo.processInfo.systemUptime >= deadline) { *truncated = YES; break; }
        @autoreleasepool {
            NSDictionary *node = serializeElement((__bridge AXElement)el, fixedSpace);
            if (overlay) node = overlayNode(node);
            if (node) [rows addObject:node];
        }
    }
    return 0;
}

static NSDictionary *elementsResult(int pid, int shell, int max_elements, NSTimeInterval deadline) {
    NSMutableArray *rows = [NSMutableArray array];
    BOOL truncated = NO;
    if (shell > 0 && shell != pid) appendElements(shell, YES, rows, (NSUInteger)max_elements, deadline, &truncated);
    NSUInteger system = rows.count;
    int error = appendElements(pid, NO, rows, (NSUInteger)max_elements, deadline, &truncated);
    NSString *problem = error ? [NSString stringWithFormat:@"AX element query failed (%d)", error] : nil;
    if (problem && !system) return @{@"error": problem, @"pid": @(pid)};
    NSMutableDictionary *result = [@{@"source": @"ax", @"pid": @(pid), @"elements": rows, @"count": @(rows.count), @"truncated": @(truncated),
                                     @"app_elements": @(rows.count - system)} mutableCopy];
    result[@"app_error"] = problem;
    return result;
}

static NSDictionary *hitElement(int pid, double x, double y, int *error) {
    AXElement root = openAppRoot(pid), hit = NULL;
    if (!root) { *error = -1; return nil; }
    double fx = x, fy = y;
    icli_screen_point_to_fixed(x, y, &fx, &fy);
    *error = hitTest(root, &hit, (float)fx, (float)fy);
    CFRelease(root);
    NSDictionary *node = hit && !*error ? serializeElement(hit, framesInFixedSpace(pid)) : nil;
    if (hit) CFRelease(hit);
    return node;
}

static NSDictionary *elementAtResult(int pid, int shell, double x, double y) {
    int error = 0;
    NSDictionary *node = shell > 0 && shell != pid ? overlayNode(hitElement(shell, x, y, &error)) : nil;
    if (!node) {
        node = hitElement(pid, x, y, &error);
        if (error) return @{@"error": [NSString stringWithFormat:@"AX hit testing failed (%d)", error]};
    }
    return @{@"source": @"ax", @"element": node ?: @{}, @"x": @(x), @"y": @(y)};
}

static char *runAXQuery(NSTimeInterval deadline, NSDictionary *(^query)(void), BOOL (^isEmpty)(NSDictionary *)) {
    BOOL enabled = enableSwitches();
    NSDictionary *r = query();
    // The app loads its bundles once this query has enabled AX. Until then it has nothing, or answers an error: give that 2 s,
    // bounded by any shared query deadline so a hung app never multiplies long root timeouts across retries.
    for (int i = 0; enabled && isEmpty(r) && i < (r[@"error"] || r[@"app_error"] ? 5 : 1); i++) {
        if (deadline > 0 && NSProcessInfo.processInfo.systemUptime + 0.9 >= deadline) break;
        usleep(400000);
        r = query();
    }
    return icli_json(r);
}
char *icli_ax_elements_json(int pid, int shell, int max_elements) {
    if (pid <= 0 || max_elements < 1 || max_elements > 2000) return icli_err_json(@"invalid AX query");
    if (!prepareAX()) return icli_err_json(@"AX runtime unavailable");
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 5;
    return runAXQuery(deadline, ^{ return elementsResult(pid, shell, max_elements, deadline); }, ^BOOL(NSDictionary *r) { return [r[@"app_elements"] unsignedIntegerValue] == 0; });
}
char *icli_ax_element_at_json(int pid, int shell, double x, double y) {
    if (pid <= 0 || !prepareAX() || !hitTest) return icli_err_json(@"AX hit testing unavailable");
    return runAXQuery(0, ^{ return elementAtResult(pid, shell, x, y); }, ^BOOL(NSDictionary *r) { return ((NSDictionary *)r[@"element"]).count == 0; });
}
