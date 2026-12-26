#import "IcliPrivate.h"
#import "IcliJSON.h"
#import "DisplaysInternal.h"
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <unistd.h>

// Ported from vphone.

static NSTimeInterval uptime(void) { return NSProcessInfo.processInfo.systemUptime; }

bool icli_wait_running_main(dispatch_semaphore_t done, NSTimeInterval seconds) {
    if (!NSThread.isMainThread) return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC))) == 0;
    NSTimeInterval deadline = uptime() + seconds;
    while (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0) {
        if (uptime() >= deadline) return false;
        if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true) == kCFRunLoopRunFinished) usleep(20000);
    }
    return true;
}

// The declarations of private getters are no promise. A method is called only
// when the runtime says it takes these arguments and returns this type; the
// ones that do not are named in the report. NULL accepts any type that
// jsonValue can turn into JSON.
static BOOL hasMethod(id object, NSString *name, const char *returns, unsigned arguments, NSMutableSet<NSString *> *missing) {
    if (!object) return NO;
    Class cls = object_getClass(object); // the metaclass when object is a class
    Method method = class_getInstanceMethod(cls, NSSelectorFromString(name));
    BOOL ok = method && method_getNumberOfArguments(method) == arguments + 2;
    char type[128] = {0};
    if (ok) {
        method_getReturnType(method, type, sizeof type);
        type[sizeof type - 1] = 0;
        ok = returns ? strcmp(type, returns) == 0
            : (type[0] && !type[1] && strchr("cCsSiIlLqQfdB@", type[0])) || strcmp(type, @encode(CGRect)) == 0 || strcmp(type, @encode(CGSize)) == 0;
    }
    for (unsigned i = 0; ok && i < arguments; i++) {
        method_getArgumentType(method, i + 2, type, sizeof type);
        type[sizeof type - 1] = 0;
        ok = strcmp(type, @encode(id)) == 0;
    }
    if (!ok && missing.count < 64)
        [missing addObject:[NSString stringWithFormat:@"%c[%s %@]", class_isMetaClass(cls) ? '+' : '-', class_getName(cls), name]];
    return ok;
}
static id objectFrom(id object, NSString *name, NSMutableSet *missing) {
    return hasMethod(object, name, @encode(id), 0, missing) ? ((id (*)(id, SEL))objc_msgSend)(object, NSSelectorFromString(name)) : nil;
}
static NSDictionary *rectValue(id value) {
    if (![value isKindOfClass:NSValue.class] || strcmp([value objCType], @encode(CGRect)) != 0) return nil;
    CGRect r; [value getValue:&r size:sizeof r];
    if (!isfinite(r.origin.x) || !isfinite(r.origin.y) || !isfinite(r.size.width) || !isfinite(r.size.height)) return nil;
    return @{@"x": @(r.origin.x), @"y": @(r.origin.y), @"width": @(r.size.width), @"height": @(r.size.height)};
}
static id jsonValue(id object, NSString *key, NSMutableSet *missing) {
    if (!hasMethod(object, key, NULL, 0, missing)) return nil;
    id value = [object valueForKey:key];
    if ([value isKindOfClass:NSString.class]) return [value length] <= 255 ? value : nil;
    if ([value isKindOfClass:NSUUID.class]) return [value UUIDString];
    if ([value isKindOfClass:NSNumber.class]) return isfinite([value doubleValue]) ? value : nil;
    if ([value isKindOfClass:NSValue.class] && strcmp([value objCType], @encode(CGSize)) == 0) {
        CGSize s; [value getValue:&s size:sizeof s];
        return isfinite(s.width) && isfinite(s.height) ? @{@"width": @(s.width), @"height": @(s.height)} : nil;
    }
    return rectValue(value);
}
static NSMutableDictionary *jsonValues(id object, NSArray<NSString *> *keys, NSMutableSet *missing) {
    NSMutableDictionary *row = [NSMutableDictionary dictionary];
    for (NSString *key in keys) row[key] = jsonValue(object, key, missing);
    return row;
}
static NSArray *coreAnimationDisplays(NSMutableSet *missing) {
    icli_pub_framework("QuartzCore");
    Class cls = NSClassFromString(@"CADisplay");
    if (hasMethod(cls, @"updateDisplays", @encode(void), 0, nil)) ((void (*)(Class, SEL))objc_msgSend)(cls, NSSelectorFromString(@"updateDisplays"));
    NSArray *displays = objectFrom(cls, @"displays", missing);
    if (![displays isKindOfClass:NSArray.class]) return nil;
    return [displays subarrayWithRange:NSMakeRange(0, MIN(displays.count, (NSUInteger)IcliDisplayLimit))];
}

char *icli_display_modes_json(void) {
    @try {
        NSArray *displays = coreAnimationDisplays(nil);
        if (!displays) return icli_err_json(@"CoreAnimation does not list its displays on this system");
        NSArray *modeKeys = @[@"width", @"height", @"refreshRate", @"isVirtual", @"preferredUIScale", @"pointScale"];
        NSMutableArray *rows = [NSMutableArray array];
        for (id display in displays) {
            NSMutableDictionary *row = jsonValues(display, @[
                @"name", @"deviceName", @"displayId", @"displayType", @"uniqueId", @"bounds", @"nativeSize",
                @"currentOrientation", @"nativeOrientation", @"pointScale", @"logicalScale", @"minimumLogicalScale",
                @"maximumLogicalScale", @"allowsVirtualModes", @"isSupported", @"isExternal", @"isReference",
                @"isCloningSupported", @"isCloning", @"isCloned", @"tag", @"seed", @"connectionSeed",
            ], nil);
            id current = objectFrom(display, @"currentMode", nil), available = objectFrom(display, @"availableModes", nil);
            if (current) row[@"current_mode"] = jsonValues(current, modeKeys, nil);
            if ([available isKindOfClass:NSArray.class]) {
                NSMutableArray *modes = [NSMutableArray array];
                for (id mode in available) { [modes addObject:jsonValues(mode, modeKeys, nil)]; if (modes.count == 64) break; }
                row[@"available_modes"] = modes;
            }
            id state = objectFrom(display, @"stateControl", nil);
            if (state) row[@"state"] = jsonValues(state, @[@"displayState", @"powerState", @"cloningState", @"targetDisplayState", @"targetPowerState"], nil);
            [rows addObject:row];
        }
        return icli_json(@{@"displays": rows, @"count": @(rows.count)});
    } @catch (NSException *e) { return icli_err_json(e.reason ?: e.name); }
}

/// One observation of FrontBoard's main display. Everything but `cancelled`
/// belongs to the main thread until `done` is signalled.
@interface IcliLayoutObservation : NSObject
@property (atomic) BOOL cancelled;
@property (nonatomic) NSTimeInterval started, limit;
@property (nonatomic) NSMutableSet<NSString *> *missing;
@property (nonatomic) NSArray *displays;
@property (nonatomic) id monitor;
@property (nonatomic) NSDictionary *report;
@property (nonatomic) NSString *reason;
@property (nonatomic) dispatch_semaphore_t done, slot;
@end

@implementation IcliLayoutObservation
/// For a caller that stopped waiting. YES when the work had not begun, and then never does.
- (BOOL)cancel {
    @synchronized (self) { self.cancelled = YES; return self.started == 0; }
}
- (BOOL)begin {
    @synchronized (self) { if (!self.cancelled) self.started = uptime(); return !self.cancelled; }
}
- (void)start {
    if (![self begin]) return;
    self.missing = [NSMutableSet set];
    @try {
        NSMutableArray *rows = [NSMutableArray array];
        for (id display in coreAnimationDisplays(self.missing))
            [rows addObject:jsonValues(display, @[@"name", @"deviceName", @"displayId", @"displayType", @"uniqueId", @"pointScale",
                                                  @"bounds", @"currentOrientation", @"nativeOrientation"], self.missing)];
        self.displays = rows;
        icli_priv_framework("FrontBoardServices");
        Class monitorClass = NSClassFromString(@"FBSDisplayLayoutMonitor");
        id configuration = objectFrom(NSClassFromString(@"FBSDisplayLayoutMonitorConfiguration"), @"configurationForDefaultMainDisplayMonitor", self.missing);
        // A monitor that cannot be invalidated must not be made.
        if (configuration && hasMethod(monitorClass, @"monitorWithConfiguration:", @encode(id), 1, self.missing) && [monitorClass instancesRespondToSelector:@selector(invalidate)])
            self.monitor = ((id (*)(Class, SEL, id))objc_msgSend)(monitorClass, NSSelectorFromString(@"monitorWithConfiguration:"), configuration);
    } @catch (NSException *e) { [self finish:nil reason:e.reason ?: e.name]; return; }
    if (!self.monitor) { [self finish:nil reason:@"FrontBoard's display layout monitor is unavailable on this system"]; return; }
    [self sample];
}
- (void)sample {
    NSDictionary *row = nil;
    @try { row = [self mainDisplay]; }
    @catch (NSException *e) { [self finish:nil reason:e.reason ?: e.name]; return; }
    if (row) {
        [self finish:@{@"geometry_available": row[@"geometry_available"], @"monitors": @[row], @"cadisplays": self.displays,
                       @"missing_methods": [self.missing.allObjects sortedArrayUsingSelector:@selector(compare:)]} reason:nil];
        return;
    }
    if (self.cancelled || uptime() - self.started >= self.limit) { [self finish:nil reason:@"FrontBoard reported no display layout"]; return; }
    // FrontBoard delivers the first layout through this run loop, so yield to it. A timer also
    // fires where the caller is a block of the main queue, which runs no other block meanwhile.
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.05 repeats:NO block:^(NSTimer *fired) { [self sample]; }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}
/// The display's pixels over its points, for systems whose FrontBoard does not say the scale (iOS 15).
- (NSNumber *)pointScaleOf:(NSDictionary *)row {
    NSDictionary *points = row[@"reference_bounds"];
    if (![points isKindOfClass:NSDictionary.class]) return nil;
    double width = [points[@"width"] doubleValue], height = [points[@"height"] doubleValue];
    for (NSDictionary *display in self.displays) {
        NSDictionary *pixels = display[@"bounds"];
        if (![display[@"displayId"] isEqual:row[@"display_id"]] || ![pixels isKindOfClass:NSDictionary.class] || width <= 0 || height <= 0) continue;
        double scale = [pixels[@"width"] doubleValue] / width;
        if (scale > 0 && fabs(scale - [pixels[@"height"] doubleValue] / height) < 0.001) return @(scale);
    }
    return nil;
}
- (NSDictionary *)mainDisplay {
    NSMutableSet *missing = self.missing;
    id layout = objectFrom(self.monitor, @"currentLayout", missing);
    if (!layout) return nil;
    id configuration = objectFrom(layout, @"displayConfiguration", missing), identity = objectFrom(configuration, @"identity", missing);
    NSMutableDictionary *row = [@{@"monitor_source": @"default_main"} mutableCopy];
    row[@"bounds"] = jsonValue(layout, @"bounds", missing);
    row[@"reference_bounds"] = jsonValue(layout, @"referenceBounds", missing);
    row[@"interface_orientation"] = jsonValue(layout, @"interfaceOrientation", missing);
    if ([row[@"interface_orientation"] isKindOfClass:NSNumber.class] && [row[@"interface_orientation"] longValue] == 0) {
        // iOS 27 leaves it unknown here, but still turns the display.
        int degrees = icli_screen_metrics().orientation;
        row[@"interface_orientation"] = @(degrees == 90 ? 4 : degrees == 180 ? 2 : degrees == 270 ? 3 : 1);
    }
    row[@"display_type"] = jsonValue(layout, @"displayType", missing);
    row[@"display_name"] = jsonValue(configuration, @"name", missing);
    row[@"device_name"] = jsonValue(configuration, @"deviceName", missing);
    row[@"hardware_identifier"] = jsonValue(configuration, @"hardwareIdentifier", missing);
    row[@"point_scale"] = jsonValue(configuration, @"pointScale", missing);
    row[@"display_id"] = jsonValue(identity, @"displayID", missing) ?: jsonValue(configuration, @"displayID", missing);
    if (![row[@"point_scale"] isKindOfClass:NSNumber.class]) row[@"point_scale"] = [self pointScaleOf:row];
    NSArray *elements = objectFrom(layout, @"elements", missing);
    if ([elements isKindOfClass:NSArray.class]) {
        NSMutableArray *names = [NSMutableArray array];
        for (id element in elements) {
            id name = jsonValue(element, @"identifier", missing);
            if (name) [names addObject:name];
            if (names.count == 64) break;
        }
        row[@"elements"] = names;
    }
    BOOL complete = YES;
    for (NSString *key in @[@"bounds", @"reference_bounds"])
        complete = complete && [row[key] isKindOfClass:NSDictionary.class] && [row[key][@"width"] doubleValue] > 0 && [row[key][@"height"] doubleValue] > 0;
    for (NSString *key in @[@"point_scale", @"display_id", @"interface_orientation"])
        complete = complete && [row[key] isKindOfClass:NSNumber.class] && [row[key] doubleValue] > 0;
    row[@"geometry_available"] = @(complete);
    return row;
}
- (void)finish:(NSDictionary *)report reason:(NSString *)reason {
    id monitor = self.monitor;
    self.monitor = nil;
    @try { if (monitor) ((void (*)(id, SEL))objc_msgSend)(monitor, @selector(invalidate)); }
    @catch (NSException *e) { report = nil; reason = e.reason ?: e.name; }
    self.report = report; self.reason = reason;
    // The slot was held until the monitor was gone, also when the caller had stopped waiting.
    dispatch_semaphore_signal(self.done);
    dispatch_semaphore_signal(self.slot);
}
@end

NSDictionary *icli_display_layout(NSTimeInterval seconds, NSString **reason) {
    static dispatch_semaphore_t slot; static dispatch_once_t once;
    dispatch_once(&once, ^{ slot = dispatch_semaphore_create(1); });
    if (!icli_wait_running_main(slot, seconds + 5)) { *reason = @"another display layout request is still running"; return nil; }
    IcliLayoutObservation *observation = [IcliLayoutObservation new];
    observation.done = dispatch_semaphore_create(0);
    observation.slot = slot;
    observation.limit = seconds;
    if (NSThread.isMainThread) @autoreleasepool { [observation start]; } // the wait below runs the loop
    else dispatch_async(dispatch_get_main_queue(), ^{ @autoreleasepool {
        CFRunLoopMode mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain());
        if (mode) { CFRelease(mode); [observation start]; }
        else if ([observation begin]) [observation finish:nil reason:@"reading the display layout needs a process that runs its main run loop"];
    } });
    if (!icli_wait_running_main(observation.done, seconds + 2)) {
        if ([observation cancel]) dispatch_semaphore_signal(slot);
        *reason = @"the main run loop did not answer the display layout request in time";
        return nil;
    }
    *reason = observation.reason;
    return observation.report;
}
char *icli_display_layout_json(double seconds) {
    NSString *reason = nil;
    NSDictionary *layout = icli_display_layout(seconds, &reason);
    return layout ? icli_json(layout) : icli_err_json(reason);
}
