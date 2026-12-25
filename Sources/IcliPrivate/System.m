#import "IcliPrivate.h"
#import "Settle.h"
#import "IcliJSON.h"
#import <CoreFoundation/CoreFoundation.h>
#import <errno.h>
#import <unistd.h>

extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
// Weak: reboot3 arrived with userspace reboot and iOS 15.0 export is unverified.
extern int reboot3(uint64_t flags, ...) __attribute__((weak_import));

bool icli_platform_binary(void) {
    uint32_t flags = 0;
    return csops(getpid(), 0 /* CS_OPS_STATUS */, &flags, sizeof(flags)) == 0 && (flags & 0x04000000) != 0;
}
int icli_reboot(bool userspace) {
    if (!reboot3) return ENOSYS;
    errno = 0; return reboot3(userspace ? 0x2000000000000000ULL : 0x8000000000000000ULL, 0) == 0 ? 0 : (errno ?: EIO);
}
int icli_shutdown(void) {
    if (!reboot3) return ENOSYS;
    // What `launchctl reboot halt` asks for: a full reboot with RB_HALT (0x08).
    errno = 0; return reboot3(0x8000000000000000ULL | 0x08, 0) == 0 ? 0 : (errno ?: EIO);
}
bool icli_springboard_relaunch(void) {
    icli_priv_framework("SpringBoardServices");
    Class actCls = NSClassFromString(@"SBSRelaunchAction");
    SEL actSel = NSSelectorFromString(@"actionWithReason:options:targetURL:"), sendSel = NSSelectorFromString(@"sendActions:withResult:");
    if (![actCls respondsToSelector:actSel]) return false;
    id service = icli_fbs_service();
    if (![service respondsToSelector:sendSel]) return false;
    // RestartRenderServer (1<<0) | FadeToBlack (1<<2)
    id action = ((id (*)(Class, SEL, NSString *, NSUInteger, NSURL *))objc_msgSend)(actCls, actSel, @"respring", 5, nil);
    if (!action) return false;
    ((void (*)(id, SEL, NSSet *, id))objc_msgSend)(service, sendSel, [NSSet setWithObject:action], nil);
    icli_settle(0.5); return true;
}

static NSString *const kCell = @"kCTCellularDataUsagePolicy", *const kWiFi = @"kCTWiFiDataUsagePolicy";
static NSString *const kAlways = @"kCTCellularDataUsagePolicyAlwaysAllow";
static BOOL allowsAllData(NSDictionary *p) { return [p[kCell] isEqual:kAlways] && [p[kWiFi] isEqual:kAlways]; }
static NSDictionary *takeDict(CFDictionaryRef d) { return d ? CFBridgingRelease(d) : nil; }

char *icli_app_network_policy_json(const char *bundle_id, bool repair) {
    if (!bundle_id || !*bundle_id) return icli_err_json(@"bundle identifier required");
    void *h = icli_pub_framework("CoreTelephony");
    if (!h) return icli_err_json(@"CoreTelephony usage policy SPI unavailable");
    CFTypeRef (*create)(CFAllocatorRef, void *, void *) = dlsym(h, "_CTServerConnectionCreate");
    int64_t (*copyPolicy)(CFTypeRef, CFStringRef, CFDictionaryRef *) = dlsym(h, "_CTServerConnectionCopyCellularUsagePolicy");
    int64_t (*setPolicy)(CFTypeRef, CFStringRef, CFDictionaryRef) = dlsym(h, "_CTServerConnectionSetCellularUsagePolicy");
    if (!create || !copyPolicy || !setPolicy) return icli_err_json(@"CoreTelephony usage policy SPI unavailable");
    CFTypeRef conn = create(kCFAllocatorDefault, NULL, NULL);
    if (!conn) return icli_err_json(@"CoreTelephony server connection failed");
    NSString *bundle = @(bundle_id); CFDictionaryRef raw = NULL;
    int64_t status = copyPolicy(conn, (__bridge CFStringRef)bundle, &raw);
    NSDictionary *policy = takeDict(raw); char *out = NULL;
    if (status != 0) {
        out = icli_err_json([NSString stringWithFormat:@"CoreTelephony policy query failed (status %lld)", status]);
    } else {
        BOOL allowed = allowsAllData(policy);
        NSMutableDictionary *res = [@{@"bundle_id": bundle, @"policy": policy ?: @{}, @"allowed": @(allowed)} mutableCopy];
        if (repair) {
            NSDictionary *wanted = @{kCell: kAlways, kWiFi: kAlways};
            status = allowed ? 0 : setPolicy(conn, (__bridge CFStringRef)bundle, (__bridge CFDictionaryRef)wanted);
            if (status != 0)
                out = icli_json(@{@"error": [NSString stringWithFormat:@"CoreTelephony policy update failed (status %lld)", status],
                    @"policy": policy ?: @{}});
            else {
                CFDictionaryRef after = NULL; copyPolicy(conn, (__bridge CFStringRef)bundle, &after);
                NSDictionary *verified = takeDict(after);
                res[@"policy"] = verified ?: @{}; res[@"changed"] = allowed ? @NO : @YES; res[@"allowed"] = @(allowsAllData(verified));
            }
        }
        if (!out) out = icli_json(res);
    }
    CFRelease(conn); return out;
}

static CFStringRef const kSBDomain = CFSTR("com.apple.springboard"), kVisKey = CFSTR("SBShowNonDefaultSystemApps");
static CFStringRef prefUser(void) { return geteuid() == 0 ? CFSTR("mobile") : kCFPreferencesCurrentUser; }
static NSNumber *visibilityValue(void) {
    CFPropertyListRef v = CFPreferencesCopyValue(kVisKey, kSBDomain, prefUser(), kCFPreferencesAnyHost);
    if (v && CFGetTypeID(v) == CFBooleanGetTypeID()) return CFBridgingRelease(v);
    if (v) CFRelease(v);
    return nil;
}
char *icli_system_apps_visible_json(int desired) {
    NSNumber *before = visibilityValue();
    NSMutableDictionary *res = [@{@"visible": @(before.boolValue), @"configured": before ? @YES : @NO} mutableCopy];
    if (desired < 0) return icli_json(res);
    BOOL wanted = desired > 0;
    if (before && before.boolValue == wanted) { res[@"changed"] = @NO; return icli_json(res); }
    CFPreferencesSetValue(kVisKey, wanted ? kCFBooleanTrue : kCFBooleanFalse, kSBDomain, prefUser(), kCFPreferencesAnyHost);
    Boolean synced = CFPreferencesSynchronize(kSBDomain, prefUser(), kCFPreferencesAnyHost);
    NSNumber *after = visibilityValue();
    if (!synced || !after || after.boolValue != wanted)
        return icli_json(@{@"error": @"SpringBoard preference did not persist", @"visible": @(after.boolValue)});
    [res addEntriesFromDictionary:@{@"visible": after, @"configured": @YES, @"changed": @YES, @"requires_respring": @YES}];
    return icli_json(res);
}
