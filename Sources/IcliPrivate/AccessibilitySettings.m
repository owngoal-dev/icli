#import "IcliPrivate.h"
#import "IcliJSON.h"
#import "Settle.h"

// Ported from vphone: libAccessibility's getter and setter for each setting.
typedef struct { const char *feature, *getter, *setter; } SettingRow;
static const SettingRow kSwitches[] = {
    {"voiceover", "_AXSVoiceOverTouchEnabled", "_AXSVoiceOverTouchSetEnabled"},
    {"assistive_touch", "_AXSAssistiveTouchEnabled", "_AXSAssistiveTouchSetEnabled"},
    {"switch_control", "_AXSAssistiveTouchScannerEnabled", "_AXSAssistiveTouchScannerSetEnabled"},
    {"reduce_motion", "_AXSReduceMotionEnabled", "_AXSSetReduceMotionEnabled"},
    {"full_keyboard_access", "_AXSFullKeyboardAccessEnabled", "_AXSFullKeyboardAccessSetEnabled"},
};
static const SettingRow kTextSize = {"text_size", "_AXSCopyPreferredContentSizeCategoryName", "_AXSSetPreferredContentSizeCategoryName"};
static const struct { const char *name; CFStringRef stored; } kTextSizes[] = {
    {"xs", CFSTR("UICTContentSizeCategoryXS")}, {"s", CFSTR("UICTContentSizeCategoryS")},
    {"m", CFSTR("UICTContentSizeCategoryM")}, {"l", CFSTR("UICTContentSizeCategoryL")},
    {"xl", CFSTR("UICTContentSizeCategoryXL")}, {"xxl", CFSTR("UICTContentSizeCategoryXXL")},
    {"xxxl", CFSTR("UICTContentSizeCategoryXXXL")}, {"ax1", CFSTR("UICTContentSizeCategoryAccessibilityM")},
    {"ax2", CFSTR("UICTContentSizeCategoryAccessibilityL")}, {"ax3", CFSTR("UICTContentSizeCategoryAccessibilityXL")},
    {"ax4", CFSTR("UICTContentSizeCategoryAccessibilityXXL")}, {"ax5", CFSTR("UICTContentSizeCategoryAccessibilityXXXL")},
};
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))

// Resolves both halves, so a setting that can be read can also be put back.
static bool resolve(const SettingRow *row, void **getter, void **setter) {
    static void *library; static dispatch_once_t once;
    dispatch_once(&once, ^{ library = icli_framework("/usr/lib/libAccessibility.dylib"); });
    if (!library) return false;
    *getter = dlsym(library, row->getter); *setter = dlsym(library, row->setter);
    return *getter && *setter;
}

char *icli_ax_settings_json(void) {
    NSMutableDictionary *features = [NSMutableDictionary dictionary];
    NSMutableArray *unavailable = [NSMutableArray array];
    void *getter = NULL, *setter = NULL;
    for (size_t i = 0; i < COUNT(kSwitches); i++) {
        if (resolve(&kSwitches[i], &getter, &setter)) features[@(kSwitches[i].feature)] = @((BOOL)(((Boolean (*)(void))getter)() != 0));
        else [unavailable addObject:@(kSwitches[i].feature)];
    }
    NSString *size = nil;
    if (resolve(&kTextSize, &getter, &setter)) {
        // NULL until the user has picked a size: the system's default, Large.
        id stored = CFBridgingRelease(((CFStringRef (*)(void))getter)()) ?: @"UICTContentSizeCategoryL";
        for (size_t i = 0; i < COUNT(kTextSizes); i++)
            if ([stored isEqual:(__bridge NSString *)kTextSizes[i].stored]) size = @(kTextSizes[i].name);
    }
    if (size) features[@(kTextSize.feature)] = size; else [unavailable addObject:@(kTextSize.feature)];
    return icli_json(@{@"features": features, @"unavailable": unavailable});
}
// The system can take a setting back a moment after it was stored, so only a later reading counts. iOS 15 keeps
// values it has read and hears of changes through the main run loop, which a command does not run by itself.
static const CFTimeInterval kSettling = 2;

bool icli_ax_setting_set(const char *feature, bool enabled) {
    void *getter = NULL, *setter = NULL;
    for (size_t i = 0; feature && i < COUNT(kSwitches); i++) {
        if (strcmp(kSwitches[i].feature, feature) != 0) continue;
        if (!resolve(&kSwitches[i], &getter, &setter)) return false;
        ((void (*)(Boolean))setter)(enabled);
        icli_settle(kSettling);
        return true;
    }
    return false;
}
bool icli_ax_text_size_set(const char *name) {
    void *getter = NULL, *setter = NULL;
    for (size_t i = 0; name && i < COUNT(kTextSizes); i++) {
        if (strcmp(kTextSizes[i].name, name) != 0) continue;
        if (!resolve(&kTextSize, &getter, &setter)) return false;
        ((void (*)(CFStringRef))setter)(kTextSizes[i].stored);
        icli_settle(kSettling);
        return true;
    }
    return false;
}
