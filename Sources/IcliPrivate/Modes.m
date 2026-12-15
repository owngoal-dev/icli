#import "IcliPrivate.h"
#import "IcliJSON.h"
#import <xpc/xpc.h>

enum { AMFIActionArm = 0, AMFIActionStatus = 2 };
// Both return +1; annotate so ARC owns them (iOS SDK marks xpc_connection_create_mach_service unavailable).
typedef xpc_connection_t (*CreateMachService)(const char *, dispatch_queue_t, uint64_t) __attribute__((ns_returns_retained));
typedef xpc_object_t (*CreateXPCMessage)(CFTypeRef) __attribute__((ns_returns_retained));

static BOOL waitSem(dispatch_semaphore_t sem, int64_t s) { return dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, s * NSEC_PER_SEC)) == 0; }
static BOOL runWithin(int64_t s, dispatch_block_t work) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ work(); dispatch_semaphore_signal(done); });
    return waitSem(done, s);
}

char *icli_amfi_developer_mode_json(bool arm) {
    CreateMachService createService = (CreateMachService)dlsym(RTLD_DEFAULT, "xpc_connection_create_mach_service");
    CreateXPCMessage toXPC = (CreateXPCMessage)dlsym(RTLD_DEFAULT, "_CFXPCCreateXPCMessageWithCFObject");
    CFTypeRef (*fromXPC)(xpc_object_t) = dlsym(RTLD_DEFAULT, "_CFXPCCreateCFObjectFromXPCMessage");
    if (!createService || !toXPC || !fromXPC) return icli_err_json(@"The XPC functions for amfid are unavailable.");
    xpc_connection_t conn = createService("com.apple.amfi.xpc", NULL, 0);
    if (!conn) return icli_err_json(@"Could not connect to amfid.");
    xpc_connection_set_event_handler(conn, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(conn);
    xpc_object_t msg = toXPC((__bridge CFDictionaryRef)@{@"action": @(arm ? AMFIActionArm : AMFIActionStatus)});
    // Avoid send_message_with_reply_sync: it has no timeout and can hang a long-running host forever.
    __block xpc_object_t reply = nil; BOOL answered = NO;
    if (msg) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_queue_t q = dispatch_queue_create("icli.amfi.reply", DISPATCH_QUEUE_SERIAL);
        xpc_connection_send_message_with_reply(conn, msg, q, ^(xpc_object_t r) { reply = r; dispatch_semaphore_signal(done); });
        answered = waitSem(done, 10);
    }
    xpc_connection_cancel(conn);
    if (!answered || !reply || xpc_get_type(reply) != XPC_TYPE_DICTIONARY)
        return icli_err_json(@"amfid did not answer the Developer Mode request.");
    xpc_object_t wrapped = xpc_dictionary_get_value(reply, "cfreply");
    id obj = wrapped ? CFBridgingRelease(fromXPC(wrapped)) : nil;
    return [obj isKindOfClass:NSDictionary.class] ? icli_json(obj) : icli_err_json(@"amfid sent a Developer Mode reply without a result.");
}

static id lowPowerModeService(void) {
    icli_priv_framework("LowPowerMode");
    Class cls = NSClassFromString(@"_PMLowPowerMode");
    return [cls respondsToSelector:@selector(sharedInstance)] ? ((id (*)(Class, SEL))objc_msgSend)(cls, @selector(sharedInstance)) : nil;
}
int icli_low_power_mode_get(void) {
    id svc = lowPowerModeService(); SEL get = NSSelectorFromString(@"getPowerMode");
    return [svc respondsToSelector:get] ? (((long (*)(id, SEL))objc_msgSend)(svc, get) == 1 ? 1 : 0) : -1;
}
int icli_low_power_mode_set(bool enabled) {
    id svc = lowPowerModeService();
    SEL asyncSet = NSSelectorFromString(@"setPowerMode:fromSource:withCompletion:");
    if ([svc respondsToSelector:asyncSet]) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block BOOL accepted = NO;
        void (^cb)(BOOL, NSError *) = ^(BOOL applied, NSError *err) { accepted = applied && !err; dispatch_semaphore_signal(done); };
        ((void (*)(id, SEL, long, NSString *, id))objc_msgSend)(svc, asyncSet, enabled ? 1 : 0, @"ControlCenter", cb);
        return !waitSem(done, 3) ? -2 : accepted ? 0 : -3;
    }
    // The synchronous selector can hang indefinitely on iOS 26.
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) return -1;
    SEL set = NSSelectorFromString(@"setPowerMode:fromSource:");
    if (![svc respondsToSelector:set]) return -1;
    return ((BOOL (*)(id, SEL, long, NSString *))objc_msgSend)(svc, set, enabled ? 1 : 0, @"ControlCenter") ? 0 : -3;
}

static void *coreTimeSym(const char *name) { void *h = icli_priv_framework("CoreTime"); return h ? dlsym(h, name) : NULL; }
int icli_automatic_time_zone_get(void) {
    bool (*fn)(void) = coreTimeSym("TMIsAutomaticTimeZoneEnabled");
    if (!fn) return -1;
    __block bool enabled = false;
    return runWithin(3, ^{ enabled = fn(); }) ? (enabled ? 1 : 0) : -2;
}
int icli_automatic_time_zone_set(bool enabled) {
    void (*fn)(bool) = coreTimeSym("TMSetAutomaticTimeZoneEnabled");
    if (!fn) return -1;
    fn(enabled); return 0;
}
int icli_time_zone_link(const char *name) {
    void *h = icli_framework("/usr/lib/libutil.dylib");
    int (*fn)(const char *) = h ? dlsym(h, "tzlink") : NULL;
    if (!fn) return -1;
    char *copy = strdup(name); __block int err = 0;
    // Only free after completion; a timed-out call may still read copy.
    if (!runWithin(5, ^{ err = fn(copy); })) return -2;
    free(copy); return err;
}
