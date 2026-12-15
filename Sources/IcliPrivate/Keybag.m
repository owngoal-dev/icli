#import "IcliPrivate.h"
#import "IcliJSON.h"

static void *mkb;
static int (*pMKBGetDeviceLockState)(CFDictionaryRef), (*pMKBUnlockDevice)(CFDataRef, CFDictionaryRef);
static CFDictionaryRef (*pMKBGetDeviceLockStateInfo)(CFDictionaryRef);

static void keybagInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!(mkb = icli_priv_framework("MobileKeyBag"))) return;
        pMKBGetDeviceLockState = (typeof(pMKBGetDeviceLockState))dlsym(mkb, "MKBGetDeviceLockState");
        pMKBGetDeviceLockStateInfo = (typeof(pMKBGetDeviceLockStateInfo))dlsym(mkb, "MKBGetDeviceLockStateInfo");
        pMKBUnlockDevice = (typeof(pMKBUnlockDevice))dlsym(mkb, "MKBUnlockDevice");
    });
}
char *icli_keybag_info_json(void) {
    keybagInit();
    if (!pMKBGetDeviceLockState) return icli_err_json(@"MobileKeyBag is unavailable.");
    NSMutableDictionary *out = [@{@"lock_state": @(pMKBGetDeviceLockState(NULL))} mutableCopy];
    // Named Get; ownership is undocumented, so intentionally avoid releasing to prevent double-free.
    CFDictionaryRef raw = pMKBGetDeviceLockStateInfo ? pMKBGetDeviceLockStateInfo(NULL) : NULL;
    if (raw && CFGetTypeID(raw) == CFDictionaryGetTypeID()) {
        NSDictionary *info = (__bridge NSDictionary *)raw;
        static const struct { const char *sym; __unsafe_unretained NSString *key; } kFields[] = {
            {"kMKBInfoLockState", @"info_lock_state"}, {"kMKBInfoFailedAttempts", @"failed_attempts"},
            {"kMKBInfoBackOff", @"backoff_seconds"}, {"kMKBInfoPermanentlyBlocked", @"permanently_blocked"},
            {"kMKBInfoShouldWipe", @"should_wipe"}, {"kMKBInfoRecoveryCountdown", @"recovery_countdown"},
        };
        for (size_t i = 0; i < 6; i++) {
            CFStringRef *k = (CFStringRef *)dlsym(mkb, kFields[i].sym);
            id v = k && *k ? info[(__bridge NSString *)*k] : nil;
            if ([v isKindOfClass:NSNumber.class]) out[kFields[i].key] = v;
        }
    }
    return icli_json(out);
}
int icli_keybag_unlock(const uint8_t *passcode, size_t length, bool *available) {
    keybagInit();
    if (!(*available = pMKBUnlockDevice != NULL)) return -1;
    // No copy: caller wipes passcode bytes in place.
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, passcode, (CFIndex)length, kCFAllocatorNull);
    if (!data) return -1;
    int res = pMKBUnlockDevice(data, NULL); CFRelease(data); return res;
}
