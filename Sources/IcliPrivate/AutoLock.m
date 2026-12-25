#import "IcliPrivate.h"
#import "IcliJSON.h"

// Ported from vphone. Only profiled changes the effective Auto-Lock time, and
// only for a caller with com.apple.managedconfiguration.feature-setting.maxInactivity.
char *icli_auto_lock_request_json(int32_t seconds) {
    icli_priv_framework("ManagedConfiguration");
    Class cls = NSClassFromString(@"MCProfileConnection");
    SEL shared = NSSelectorFromString(@"sharedConnection"), set = NSSelectorFromString(@"setParametersForSettingsByType:toSystem:user:passcode:");
    id connection = [cls respondsToSelector:shared] ? ((id (*)(Class, SEL))objc_msgSend)(cls, shared) : nil;
    if (![connection respondsToSelector:set]) return icli_err_json(@"ManagedConfiguration cannot set Auto-Lock on this system");
    // rangeMinimum 0 lets a value below the stored minimum apply. The user's
    // settings, not the system's, win when profiled merges the two.
    NSDictionary *settings = @{@"restrictedValue": @{@"maxInactivity": @{@"value": @(seconds), @"rangeMinimum": @0}}};
    @try {
        ((void (*)(id, SEL, NSDictionary *, BOOL, BOOL, NSString *))objc_msgSend)(connection, set, settings, NO, YES, nil);
    } @catch (NSException *e) { return icli_err_json(e.reason ?: e.name); }
    return icli_json(@{});
}
