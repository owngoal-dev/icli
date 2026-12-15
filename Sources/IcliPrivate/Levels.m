#import "IcliPrivate.h"
#import "Settle.h"
#import "IcliJSON.h"
#import <UIKit/UIKit.h>

static double clamp01(double v) { return v < 0 ? 0 : v > 1 ? 1 : v; }
static void *bksSym(const char *name) { void *h = icli_priv_framework("BackBoardServices"); return h ? dlsym(h, name) : NULL; }

#if TARGET_OS_TV
double icli_battery_fraction(void) { return -1; }
int icli_battery_state(void) { return 0; }
#else
static UIDevice *batteryDevice(void) { UIDevice *d = UIDevice.currentDevice; d.batteryMonitoringEnabled = YES; return d; }
double icli_battery_fraction(void) { return batteryDevice().batteryLevel; }
int icli_battery_state(void) { return (int)batteryDevice().batteryState; }
#endif

double icli_brightness_get(void) {
    float (*get)(void) = bksSym("BKSDisplayBrightnessGetCurrent");
    if (get) return get();
#if TARGET_OS_TV
    return -1;
#else
    return UIScreen.mainScreen.brightness;
#endif
}

static id brightnessClient(void) {
    icli_priv_framework("CoreBrightness");
    Class cls = NSClassFromString(@"BrightnessSystemClient");
    return [cls instancesRespondToSelector:@selector(setProperty:forKey:)]
        && [cls instancesRespondToSelector:@selector(copyPropertyForKey:)] ? [cls new] : nil;
}

// copy-family selector returns +1; annotate so ARC does not leak through objc_msgSend.
typedef id (*CopyProperty)(id, SEL, id) NS_RETURNS_RETAINED;

int icli_auto_brightness(void) {
    id client = brightnessClient();
    id value = client ? ((CopyProperty)objc_msgSend)(client, @selector(copyPropertyForKey:), @"DisplayBrightnessAuto") : nil;
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : -1;
}

bool icli_brightness_set(double value) {
    double v = clamp01(value);
    id client = brightnessClient();
    // Commit via CoreBrightness like Control Center; raw backboardd values snap back to the ambient curve.
    BOOL ok = client && ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
        client, @selector(setProperty:forKey:), @{@"Brightness": @(v), @"Commit": @YES}, @"DisplayBrightness");
    if (!ok) {
        void (*set)(float, int) = bksSym("BKSDisplayBrightnessSet");
        if (!set) return false;
        set((float)v, 1);
    }
    icli_settle(0.3);
    return true;
}

static id avSystemController(void) {
    static const char *const fws[] = {"Celestial", "MediaExperience"};
    Class c = NSClassFromString(@"AVSystemController");
    for (int i = 0; !c && i < 2; i++) { icli_priv_framework(fws[i]); c = NSClassFromString(@"AVSystemController"); }
    SEL sel = @selector(sharedAVSystemController);
    return [c respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(c, sel) : nil;
}
static NSString *volumeCategory(const char *category) { return (category && *category) ? icli_str(category) : @"Audio/Video"; }

double icli_volume_get(const char *category) {
    id ctl = avSystemController();
    if (![ctl respondsToSelector:@selector(getVolume:forCategory:)]) return -1;
    float vol = 0;
    ((BOOL (*)(id, SEL, float *, NSString *))objc_msgSend)(ctl, @selector(getVolume:forCategory:), &vol, volumeCategory(category));
    return vol;
}

bool icli_volume_set(double value, const char *category) {
    id ctl = avSystemController();
    if (!ctl) return false;
    float v = (float)clamp01((float)value);
    NSString *cat = volumeCategory(category);
    SEL sel = [ctl respondsToSelector:@selector(setVolume:forCategory:)] ? @selector(setVolume:forCategory:) : @selector(setVolumeTo:forCategory:);
    NSMethodSignature *sig = [ctl methodSignatureForSelector:sel];
    if (!sig) return false;
    if (sig.methodReturnLength >= sizeof(BOOL)) return ((BOOL (*)(id, SEL, float, NSString *))objc_msgSend)(ctl, sel, v, cat);
    ((void (*)(id, SEL, float, NSString *))objc_msgSend)(ctl, sel, v, cat);
    return true;
}
