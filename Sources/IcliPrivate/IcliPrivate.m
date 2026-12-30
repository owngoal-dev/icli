#import "IcliPrivate.h"
#import "Settle.h"
#import "IcliJSON.h"
#import "OpenURLInternal.h"
#import <UIKit/UIKit.h>
#import <notify.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <unistd.h>
#import <math.h>

// UIKit returns this +1 without autoreleasing; ARC must be told to avoid leaking display-sized surfaces.
OBJC_EXTERN UIImage *_UICreateScreenUIImage(void) NS_RETURNS_RETAINED;

typedef void *IOHIDEventRef;
#if __has_include(<IOKit/hidsystem/IOHIDEventSystemClient.h>)
#include <IOKit/hidsystem/IOHIDEventSystemClient.h>
#else
typedef void *IOHIDEventSystemClientRef;
#endif
typedef uint32_t IOOptionBits;
typedef double IOHIDFloat;

static IOHIDEventRef (*pIOHIDEventCreateDigitizerEvent)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat, Boolean, Boolean, IOOptionBits);
static IOHIDEventRef (*pIOHIDEventCreateDigitizerFingerEvent)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat, IOHIDFloat, Boolean, Boolean, IOOptionBits);
static IOHIDEventRef (*pIOHIDEventCreateKeyboardEvent)(CFAllocatorRef, uint64_t, uint16_t, uint16_t, Boolean, IOOptionBits);
static IOHIDEventRef (*pIOHIDEventCreateUnicodeEvent)(CFAllocatorRef, uint64_t, const uint8_t *, uint32_t, uint32_t, IOOptionBits);
static void (*pIOHIDEventAppendEvent)(IOHIDEventRef, IOHIDEventRef, IOOptionBits);
static void (*pIOHIDEventSetSenderID)(IOHIDEventRef, uint64_t), (*pIOHIDEventSetIntegerValue)(IOHIDEventRef, uint32_t, int);
static IOHIDEventSystemClientRef (*pIOHIDEventSystemClientCreate)(CFAllocatorRef), (*pIOHIDEventSystemClient)(void);
static void (*pIOHIDEventSystemClientDispatchEvent)(IOHIDEventSystemClientRef, IOHIDEventRef);
static bool (*pSBSOpenSensitiveURLAndUnlock)(CFURLRef, char);
static void (*pSBSUndimScreen)(void);
static IOHIDEventSystemClientRef sHIDClient;

static const uint64_t kBuiltInDigitizerSenderID = 0x8000000817319372ULL;
static const char *const kOrientLockNote = "com.apple.springboard.orientationlock";
enum { kHIDDigitizerRange = 1 << 0, kHIDDigitizerTouch = 1 << 1, kHIDDigitizerPosition = 1 << 2, kHIDDigitizerIdentity = 1 << 5, kHIDTransducerHand = 3 };
#if __has_include(<IOKit/hid/IOHIDUsageTables.h>)
#include <IOKit/hid/IOHIDUsageTables.h>
#else
enum { kHIDPage_Consumer = 0x0C, kHIDUsage_Csmr_Power = 0x30, kHIDUsage_Csmr_Menu = 0x40, kHIDUsage_Csmr_Mute = 0xE2, kHIDUsage_Csmr_VolumeIncrement = 0xE9, kHIDUsage_Csmr_VolumeDecrement = 0xEA };
#endif
#define kHIDFieldDigitizerIsDisplayIntegrated ((11 << 16) + 25)
#define MSG0(ret) ((ret (*)(id, SEL))objc_msgSend)
#define MSG(ret, ...) ((ret (*)(id, SEL, __VA_ARGS__))objc_msgSend)

typedef enum { IcliTouchBegan, IcliTouchMoved, IcliTouchEnded } IcliTouchPhase;
typedef struct { bool valid; double fixed_width, fixed_height, scale; int degrees; bool springboard; } IcliCaptureGeometry;

void icli_private_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *iokit = icli_pub_framework("IOKit"), *sbs = icli_priv_framework("SpringBoardServices");
#define SYM(h, n) p##n = (__typeof__(p##n))dlsym(h, #n)
        if (iokit) {
            SYM(iokit, IOHIDEventCreateDigitizerEvent); SYM(iokit, IOHIDEventCreateDigitizerFingerEvent);
            SYM(iokit, IOHIDEventCreateKeyboardEvent); SYM(iokit, IOHIDEventCreateUnicodeEvent);
            SYM(iokit, IOHIDEventAppendEvent); SYM(iokit, IOHIDEventSetSenderID); SYM(iokit, IOHIDEventSetIntegerValue);
            SYM(iokit, IOHIDEventSystemClientCreate); SYM(iokit, IOHIDEventSystemClient); SYM(iokit, IOHIDEventSystemClientDispatchEvent);
        }
        if (sbs) { SYM(sbs, SBSOpenSensitiveURLAndUnlock); SYM(sbs, SBSUndimScreen); }
#undef SYM
        sHIDClient = pIOHIDEventSystemClientCreate ? pIOHIDEventSystemClientCreate(kCFAllocatorDefault)
                   : pIOHIDEventSystemClient ? pIOHIDEventSystemClient() : NULL;
    });
}

static id loadSingleton(const char *fw, bool priv, NSString *clsName, NSString *selName) {
    Class cls = NSClassFromString(clsName) ?: ((priv ? icli_priv_framework : icli_pub_framework)(fw), NSClassFromString(clsName));
    SEL sel = NSSelectorFromString(selName);
    return [cls respondsToSelector:sel] ? MSG0(id)(cls, sel) : nil;
}
static void *axSym(const char *name, const char *alt) {
    static void *ax; static dispatch_once_t once;
    dispatch_once(&once, ^{ ax = icli_framework("/usr/lib/libAccessibility.dylib"); });
    return ax ? (dlsym(ax, name) ?: dlsym(ax, alt)) : NULL;
}
static id safeValue(id o, NSString *k) { @try { return [o valueForKey:k]; } @catch (NSException *e) { (void)e; return nil; } }
static bool safeBounds(id d, CGRect *out) { @try { *out = [[d valueForKey:@"bounds"] CGRectValue]; return true; } @catch (NSException *e) { (void)e; return false; } }
static id mainDisplay(void) { return loadSingleton("QuartzCore", false, @"CADisplay", @"mainDisplay"); }

static id axSpringBoardServer(void) {
    id server = loadSingleton("AccessibilityUtilities", true, @"AXSpringBoardServer", @"server");
    // Drop a dead SpringBoard port after respring when the caller never pumps the main run loop.
    id client = [server respondsToSelector:@selector(client)] ? MSG0(id)(server, @selector(client)) : nil;
    if ([client respondsToSelector:@selector(isConnected)] && [client respondsToSelector:@selector(serviceMachPort)]
        && [client respondsToSelector:@selector(disconnectWithError:)] && MSG0(BOOL)(client, @selector(isConnected))) {
        mach_port_type_t type = 0;
        if (mach_port_type(mach_task_self(), MSG0(mach_port_t)(client, @selector(serviceMachPort)), &type) != KERN_SUCCESS
            || (type & MACH_PORT_TYPE_DEAD_NAME))
            MSG(BOOL, NSError **)(client, @selector(disconnectWithError:), NULL);
    }
    return server;
}

bool icli_passcode_set(void) {
    // SpringBoard's flag is false while unlocked even when a passcode is configured.
    id conn = loadSingleton("ManagedConfiguration", true, @"MCProfileConnection", @"sharedConnection");
    return [conn respondsToSelector:@selector(isPasscodeSet)] ? MSG0(BOOL)(conn, @selector(isPasscodeSet)) : icli_lock_status().passcode_enabled;
}

static int displayRotation(id display, NSString *key) {
    NSString *text = [safeValue(display, key) description];
    return [text containsString:@"270"] ? 270 : [text containsString:@"180"] ? 180 : [text containsString:@"90"] ? 90 : 0;
}

static IcliScreenMetrics panelMetrics(void) {
    IcliScreenMetrics m = {0, 0, 1, 0};
    UIScreen *screen = UIScreen.mainScreen;
    if (screen) m = (IcliScreenMetrics){screen.bounds.size.width, screen.bounds.size.height, screen.scale > 0 ? screen.scale : 1, 0};
    id d = mainDisplay();
    if (!d) return m;
    id s = safeValue(d, @"pointScale");
    if ([s respondsToSelector:@selector(doubleValue)] && [s doubleValue] >= 1) m.scale = [s doubleValue];
    CGRect px;
    if (safeBounds(d, &px) && px.size.width > 1 && px.size.height > 1 && m.scale >= 1) { m.width = px.size.width / m.scale; m.height = px.size.height / m.scale; }
    m.orientation = displayRotation(d, @"currentOrientation");
    return m;
}

int icli_interface_degrees(void) {
    id server = axSpringBoardServer();
    if (![server respondsToSelector:@selector(activeInterfaceOrientation)]) return -1;
    long o = MSG0(long)(server, @selector(activeInterfaceOrientation));
    static const int map[] = {0, 180, 270, 90};
    return (o >= 1 && o <= 4) ? map[o - 1] : -1;
}

// A capture takes ~35 ms; cache briefly for multi-event gestures.
static IcliCaptureGeometry cachedGeometry = {false, 0, 0, 1, 0, false};
static bool geometryStale = true;
static NSTimeInterval geometryCapturedAt = 0;
static NSLock *geometryLock(void) {
    static NSLock *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

// _UICreateScreenUIImage crashes on a NULL surface while the display has no size (e.g. boot).
static bool screenCaptureReady(void) {
    CGSize sz = UIScreen.mainScreen.bounds.size;
    if (sz.width < 1 || sz.height < 1) return false;
    id d = mainDisplay();
    CGRect px;
    return !d || !safeBounds(d, &px) || (px.size.width >= 1 && px.size.height >= 1);
}

static IcliCaptureGeometry captureGeometry(void) {
    [geometryLock() lock];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (geometryStale || !cachedGeometry.valid || now - geometryCapturedAt > 1) {
        IcliCaptureGeometry g = {false, 0, 0, 1, 0, false};
        @autoreleasepool {
            UIImage *image = screenCaptureReady() ? _UICreateScreenUIImage() : nil;
            CGImageRef cg = image.CGImage;
            double scale = image.scale > 0 ? image.scale : 1;
            if (cg && CGImageGetWidth(cg) > 1 && CGImageGetHeight(cg) > 1) {
                int degrees = icli_interface_degrees();
                UIImageOrientation o = image.imageOrientation;
                int imgDeg = o == UIImageOrientationLeft ? 90 : o == UIImageOrientationDown ? 180 : o == UIImageOrientationRight ? 270 : 0;
                g = (IcliCaptureGeometry){true, CGImageGetWidth(cg) / scale, CGImageGetHeight(cg) / scale, scale, degrees >= 0 ? degrees : imgDeg, degrees >= 0};
            }
        }
        cachedGeometry = g; geometryCapturedAt = now; geometryStale = false;
    }
    IcliCaptureGeometry result = cachedGeometry;
    [geometryLock() unlock];
    return result;
}

static IcliInterfaceGeometry pointGeometry(IcliCaptureGeometry c) {
    bool side = c.degrees == 90 || c.degrees == 270;
    return (IcliInterfaceGeometry){side ? c.fixed_height : c.fixed_width, side ? c.fixed_width : c.fixed_height, c.fixed_width, c.fixed_height, c.scale, c.degrees};
}
static IcliScreenMetrics captureMetrics(IcliCaptureGeometry g) { return g.valid ? icli_interface_geometry_metrics(pointGeometry(g)) : panelMetrics(); }
static IcliInterfaceGeometry currentGeometry(void) { IcliInterfaceGeometry g; return icli_interface_geometry_current(&g) ? g : pointGeometry(captureGeometry()); }
IcliScreenMetrics icli_screen_metrics(void) { IcliInterfaceGeometry g; return icli_interface_geometry_current(&g) ? icli_interface_geometry_metrics(g) : captureMetrics(captureGeometry()); }
void icli_screen_point_to_fixed(double x, double y, double *fx, double *fy) { icli_interface_geometry_point_to_fixed(currentGeometry(), x, y, fx, fy); }
void icli_screen_fixed_to_point(double fx, double fy, double *x, double *y) { icli_interface_geometry_fixed_to_point(currentGeometry(), fx, fy, x, y); }

IcliRotation icli_rotation_get(void) {
    IcliRotation r = {icli_screen_metrics().orientation, 0, false};
#if !TARGET_OS_TV
    r.device_orientation = (int)UIDevice.currentDevice.orientation;
#endif
    uint64_t state = 0;
    icli_notify_get_state(kOrientLockNote, &state);
    r.locked = state != 0;
    Boolean (*axGet)(void) = axSym("AXSOrientationLockEnabled", "_AXSOrientationLockEnabled");
    if (axGet) r.locked = r.locked || axGet();
    id server = axSpringBoardServer();
    if ([server respondsToSelector:@selector(isOrientationLocked)]) r.locked = r.locked || MSG0(BOOL)(server, @selector(isOrientationLocked));
    return r;
}

bool icli_rotation_set(int degrees) {
    int d = (degrees % 360 + 360) % 360;
    id server = (d == 0 || d == 90 || d == 180 || d == 270) ? axSpringBoardServer() : nil;
    if (![server respondsToSelector:@selector(setOrientation:)]) return false;
    MSG(void, long)(server, @selector(setOrientation:), d == 90 ? 4 : d == 180 ? 2 : d == 270 ? 3 : 1);
    icli_settle(0.3);
    [geometryLock() lock]; geometryStale = true; [geometryLock() unlock];
    return true;
}

bool icli_rotation_lock_set(bool locked) {
    bool ok = false;
    id server = axSpringBoardServer();
    if ([server respondsToSelector:@selector(setOrientationLocked:)]) { MSG(void, BOOL)(server, @selector(setOrientationLocked:), locked); ok = true; }
    void *bks = icli_priv_framework("BackBoardServices");
    void (*bksFn)(void) = bks ? dlsym(bks, locked ? "BKSHIDServicesLockOrientation" : "BKSHIDServicesUnlockOrientation") : NULL;
    if (bksFn) { bksFn(); ok = true; }
    void (*axSet)(Boolean) = axSym("AXSOrientationLockSetEnabled", "_AXSOrientationLockSetEnabled");
    if (axSet) { axSet(locked); ok = true; }
    int token = 0;
    if (notify_register_check(kOrientLockNote, &token) == NOTIFY_STATUS_OK) {
        notify_set_state(token, locked ? 1 : 0); notify_post(kOrientLockNote); notify_cancel(token); ok = true;
    }
    return ok;
}

static UIImage *screenshotViaRenderServer(void) {
    void *ios = icli_pub_framework("IOSurface"), *ca = icli_pub_framework("QuartzCore");
    if (!ios || !ca) return nil;
    typedef void *SurfRef;
    SurfRef (*pCreate)(CFDictionaryRef); void *(*pBase)(SurfRef); size_t (*pBPRFn)(SurfRef);
    kern_return_t (*pLock)(SurfRef, uint32_t, uint32_t *), (*pUnlock)(SurfRef, uint32_t, uint32_t *);
    void (*pRender)(mach_port_t, CFStringRef, SurfRef, int, int);
#define REQ(h, p, n) if (!((p) = dlsym(h, n))) return nil
    REQ(ios, pCreate, "IOSurfaceCreate"); REQ(ios, pBase, "IOSurfaceGetBaseAddress"); REQ(ios, pBPRFn, "IOSurfaceGetBytesPerRow");
    REQ(ios, pLock, "IOSurfaceLock"); REQ(ios, pUnlock, "IOSurfaceUnlock"); REQ(ca, pRender, "CARenderServerRenderDisplay");
#undef REQ
    static const char *const kNames[] = {"kIOSurfaceWidth", "kIOSurfaceHeight", "kIOSurfaceBytesPerElement", "kIOSurfaceBytesPerRow", "kIOSurfacePixelFormat"};
    CFStringRef *k[5];
    for (int i = 0; i < 5; i++) if (!(k[i] = dlsym(ios, kNames[i]))) return nil;
    IcliScreenMetrics m = panelMetrics();
    int w = (int)(m.width * m.scale), h = (int)(m.height * m.scale);
    if (w <= 0 || h <= 0) return nil;
    NSDictionary *props = @{(__bridge id)*k[0]: @(w), (__bridge id)*k[1]: @(h), (__bridge id)*k[2]: @4, (__bridge id)*k[3]: @(w * 4), (__bridge id)*k[4]: @0x42475241};
    SurfRef surface = pCreate((__bridge CFDictionaryRef)props);
    if (!surface) return nil;
    // Render before locking; the render server cannot draw into a surface we hold locked.
    pRender(0, CFSTR("LCD"), surface, 0, 0);
    pLock(surface, 1, NULL);
    void *base = pBase(surface); size_t bpr = pBPRFn(surface);
    NSData *pixels = base ? [NSData dataWithBytes:base length:bpr * (size_t)h] : nil;
    pUnlock(surface, 1, NULL);
    CFRelease(surface);
    if (!pixels) return nil;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    CGImageRef cg = CGImageCreate(w, h, 8, 32, bpr, space, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, provider, NULL, true, kCGRenderingIntentDefault);
    UIImage *image = cg ? [UIImage imageWithCGImage:cg scale:m.scale orientation:UIImageOrientationUp] : nil;
    if (cg) CGImageRelease(cg);
    CGDataProviderRelease(provider); CGColorSpaceRelease(space);
    return image;
}

static UIImage *rasterizeImage(UIImage *image, CGSize size, CGFloat scale) {
    if (!image || !isfinite(size.width) || !isfinite(size.height) || size.width < 1 || size.height < 1) return nil;
    UIGraphicsBeginImageContextWithOptions(size, YES, scale);
    [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
    UIImage *baked = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return baked;
}

static UIImage *rotateCGImage(CGImageRef src, CGFloat scale, int degrees) {
    if (!src) return nil;
    UIImageOrientation o = degrees == 90 ? UIImageOrientationRight : degrees == 180 ? UIImageOrientationDown
        : degrees == 270 ? UIImageOrientationLeft : UIImageOrientationUp;
    UIImage *turned = [UIImage imageWithCGImage:src scale:scale orientation:o];
    return o == UIImageOrientationUp ? turned : rasterizeImage(turned, turned.size, scale);
}

bool icli_screenshot_jpeg(const char *path, float quality, int max_bytes, bool native_resolution) {
    if (!path || icli_interface_geometry_current(NULL)) return false;
    @autoreleasepool {
        // Without SpringBoard (boot/respring), UIKit's capture is magnified by scale; use render server instead.
        IcliCaptureGeometry g = captureGeometry();
        UIImage *raw = g.springboard && screenCaptureReady() ? _UICreateScreenUIImage() : nil, *image = nil;
        if (!raw && (raw = screenshotViaRenderServer())) {
            id d = mainDisplay();
            int deg = d ? ((displayRotation(d, @"nativeOrientation") - displayRotation(d, @"currentOrientation")) % 360 + 360) % 360 : 0;
            if (deg) image = rotateCGImage(raw.CGImage, 1, deg);
        }
        if (!image) image = raw ? (rotateCGImage(raw.CGImage, raw.scale, g.degrees) ?: raw) : nil;
        if (!image) return false;
        if (!native_resolution) {
            IcliScreenMetrics m = captureMetrics(captureGeometry());
            if (!(image = rasterizeImage(image, CGSizeMake(m.width, m.height), 1))) return false;
        }
        float q = quality > 0 ? quality : 0.7f;
        NSData *data = UIImageJPEGRepresentation(image, q);
        if (native_resolution && data.length == 0) {
            // Issue #15: display-backed images (e.g. NoneSkipLast on iOS 17) can return nil JPEG; redraw opaque first.
            CGFloat s = image.scale > 0 ? image.scale : 1;
            if (!(image = rasterizeImage(image, CGSizeMake(round(image.size.width * s), round(image.size.height * s)), 1))) return false;
            data = UIImageJPEGRepresentation(image, q);
        }
        if (max_bytes > 0) while (data.length > (NSUInteger)max_bytes && q > 0.15f) data = UIImageJPEGRepresentation(image, q -= 0.1f);
        NSString *dest = data.length ? icli_str(path) : nil;
        return dest && [data writeToFile:dest atomically:YES];
    }
}

static bool dispatchHID(IOHIDEventRef event) {
    if (!event || !sHIDClient || !pIOHIDEventSystemClientDispatchEvent) { if (event) CFRelease(event); return false; }
    if (pIOHIDEventSetSenderID) pIOHIDEventSetSenderID(event, kBuiltInDigitizerSenderID);
    pIOHIDEventSystemClientDispatchEvent(sHIDClient, event);
    CFRelease(event);
    return true;
}
static bool dispatchKey(IOHIDEventRef e) { if (e && pIOHIDEventSetIntegerValue) pIOHIDEventSetIntegerValue(e, 4, 1); return dispatchHID(e); }

void icli_screen_point_to_digitizer(double x, double y, double *nx, double *ny) {
    IcliInterfaceGeometry g;
    if (icli_interface_geometry_current(&g)) { icli_interface_geometry_point_to_digitizer(g, x, y, nx, ny); return; }
    IcliCaptureGeometry c = captureGeometry();
    double fx = x, fy = y, rw, rh;
    if (c.valid) { icli_interface_geometry_point_to_fixed(pointGeometry(c), x, y, &fx, &fy); rw = c.fixed_width; rh = c.fixed_height; }
    else { IcliScreenMetrics m = panelMetrics(); rw = m.width; rh = m.height; }
    *nx = fx / (rw > 1 ? rw : 1); *ny = fy / (rh > 1 ? rh : 1);
}

static IOHIDEventRef createDigitizerEvent(double nx, double ny, IcliTouchPhase phase) {
    if (!pIOHIDEventCreateDigitizerEvent) return NULL;
    static const uint32_t masks[] = {kHIDDigitizerRange | kHIDDigitizerTouch, kHIDDigitizerPosition, kHIDDigitizerTouch};
    uint64_t ts = mach_absolute_time(); uint32_t mask = masks[phase]; Boolean active = phase != IcliTouchEnded;
    IOHIDEventRef parent = pIOHIDEventCreateDigitizerEvent(kCFAllocatorDefault, ts, kHIDTransducerHand, 0, 0, mask, 0, 0, 0, 0, 0, 0, active, active, 0);
    if (!parent) return NULL;
    if (pIOHIDEventSetIntegerValue) pIOHIDEventSetIntegerValue(parent, kHIDFieldDigitizerIsDisplayIntegrated, 1);
    if (pIOHIDEventCreateDigitizerFingerEvent && pIOHIDEventAppendEvent) {
        IOHIDEventRef finger = pIOHIDEventCreateDigitizerFingerEvent(kCFAllocatorDefault, ts, 0, 2, mask, nx, ny, 0, 0, 0, active, active, 0);
        if (finger) { pIOHIDEventAppendEvent(parent, finger, 0); CFRelease(finger); }
    }
    return parent;
}

static bool hidTouch(double x, double y, IcliTouchPhase phase) {
    icli_private_init(); double nx, ny;
    icli_screen_point_to_digitizer(x, y, &nx, &ny);
    return dispatchHID(createDigitizerEvent(nx, ny, phase));
}
bool icli_hid_touch(int phase, double nx, double ny) {
    icli_private_init();
    if (phase != 0 && phase != 1 && phase != 3) return false;
    return dispatchHID(createDigitizerEvent(nx, ny, phase == 0 ? IcliTouchBegan : phase == 1 ? IcliTouchMoved : IcliTouchEnded));
}
// Ported from vphone. Each finger has its own index and identity, or UIKit collapses them into one touch.
bool icli_hid_touch2(int phase, double nx1, double ny1, double nx2, double ny2) {
    icli_private_init();
    if ((phase != 0 && phase != 1 && phase != 3) || !pIOHIDEventCreateDigitizerEvent || !pIOHIDEventCreateDigitizerFingerEvent
        || !pIOHIDEventAppendEvent || !pIOHIDEventSetIntegerValue) return false;
    const double xs[] = {nx1, nx2}, ys[] = {ny1, ny2};
    uint64_t ts = mach_absolute_time(); Boolean active = phase != 3;
    uint32_t mask = phase == 1 ? kHIDDigitizerPosition : kHIDDigitizerTouch | kHIDDigitizerIdentity;
    IOHIDEventRef hand = pIOHIDEventCreateDigitizerEvent(kCFAllocatorDefault, ts, 1, 0, 0, mask, 0, nx1, ny1, 0, 0, 0, active, active, 0);
    if (!hand) return false;
    pIOHIDEventSetIntegerValue(hand, kHIDFieldDigitizerIsDisplayIntegrated, 1);
    for (uint32_t i = 0; i < 2; i++) {
        IOHIDEventRef finger = pIOHIDEventCreateDigitizerFingerEvent(kCFAllocatorDefault, ts, i + 1, i + 2, mask, xs[i], ys[i], 0, 0, 0, active, active, 0);
        if (!finger) { CFRelease(hand); return false; }
        pIOHIDEventSetIntegerValue(finger, kHIDFieldDigitizerIsDisplayIntegrated, 1);
        pIOHIDEventAppendEvent(hand, finger, 0);
        CFRelease(finger);
    }
    return dispatchHID(hand);
}
bool icli_hid_long_press(double x, double y, double s) { return hidTouch(x, y, IcliTouchBegan) && (usleep((useconds_t)(s * 1e6)), hidTouch(x, y, IcliTouchEnded)); }
bool icli_hid_tap(double x, double y) { return icli_hid_long_press(x, y, 0.05); }
bool icli_hid_double_tap(double x, double y, double i) { return icli_hid_tap(x, y) && (usleep((useconds_t)(i * 1e6)), icli_hid_tap(x, y)); }
bool icli_hid_swipe(double x1, double y1, double x2, double y2, double s, int steps) { double xs[] = {x1, x2}, ys[] = {y1, y2}; return icli_hid_drag(xs, ys, 2, 0, s, steps); }

static bool waitUntilMach(uint64_t deadline) {
    kern_return_t kr;
    do { kr = mach_wait_until(deadline); } while (kr == KERN_ABORTED);
    return kr == KERN_SUCCESS;
}

bool icli_hid_drag(const double *xs, const double *ys, int count, double hold, double seconds, int steps) {
    if (!xs || !ys || count < 2 || steps < count - 1 || !isfinite(hold) || hold < 0 || hold > 60 ||
        !isfinite(seconds) || seconds <= 0 || seconds > 60) return false;
    mach_timebase_info_data_t tb;
    if (mach_timebase_info(&tb) != KERN_SUCCESS || !tb.numer || !tb.denom) return false;
    const uint64_t period = (uint64_t)(seconds * 1e9 / steps * tb.denom / tb.numer);
    if (!hidTouch(xs[0], ys[0], IcliTouchBegan)) return false;
    uint64_t deadline = mach_absolute_time();
    if (hold > 0) {
        deadline += (uint64_t)(hold * 1e9 * tb.denom / tb.numer);
        if (!waitUntilMach(deadline)) { hidTouch(xs[0], ys[0], IcliTouchEnded); return false; }
    }
    for (int seg = 0; seg < count - 1; seg++) {
        int samples = steps / (count - 1) + (seg < steps % (count - 1) ? 1 : 0);
        for (int s = 1; s <= samples; s++) {
            double t = (double)s / samples, x = xs[seg] + (xs[seg + 1] - xs[seg]) * t, y = ys[seg] + (ys[seg + 1] - ys[seg]) * t;
            if (!hidTouch(x, y, IcliTouchMoved)) { hidTouch(x, y, IcliTouchEnded); return false; }
            // Charge HID dispatch and scheduling latency to the requested duration,
            // and rebase after a stall so remaining samples do not arrive in a burst.
            deadline += period;
            uint64_t earliest = mach_absolute_time() + period / 2;
            if (deadline < earliest) deadline = earliest;
            if (!waitUntilMach(deadline)) { hidTouch(x, y, IcliTouchEnded); return false; }
        }
    }
    return hidTouch(xs[count - 1], ys[count - 1], IcliTouchEnded);
}

bool icli_hid_key(uint16_t page, uint16_t usage, bool down) {
    icli_private_init();
    return pIOHIDEventCreateKeyboardEvent && dispatchKey(pIOHIDEventCreateKeyboardEvent(kCFAllocatorDefault, mach_absolute_time(), page, usage, down, 0));
}

bool icli_hid_text(const char *text) {
    icli_private_init();
    if (!text || !pIOHIDEventCreateUnicodeEvent) return false;
    NSData *payload = [icli_str(text) dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
    if (!payload.length || payload.length > UINT32_MAX) return false;
    return dispatchKey(pIOHIDEventCreateUnicodeEvent(kCFAllocatorDefault, mach_absolute_time(), payload.bytes, (uint32_t)payload.length, 1, 0));
}

bool icli_hid_button(const char *name) {
    if (!name) return false;
    static const struct { const char *name; uint16_t usage; } kButtons[] = {
        {"home", kHIDUsage_Csmr_Menu}, {"power", kHIDUsage_Csmr_Power},
        {"volume-up", kHIDUsage_Csmr_VolumeIncrement}, {"volume-down", kHIDUsage_Csmr_VolumeDecrement}, {"mute", kHIDUsage_Csmr_Mute},
    };
    for (size_t i = 0; i < sizeof(kButtons) / sizeof(kButtons[0]); i++) {
        if (strcmp(name, kButtons[i].name) == 0)
            return icli_hid_key(kHIDPage_Consumer, kButtons[i].usage, true) && (usleep(100000), icli_hid_key(kHIDPage_Consumer, kButtons[i].usage, false));
    }
    return false;
}

bool icli_open_url(const char *url) {
    icli_private_init();
    NSString *text = icli_str(url);
    NSURL *u = text ? [NSURL URLWithString:text] : nil;
    if (!u) return false;
#if TARGET_OS_TV
    return icli_frontboard_open_url(u);
#else
    if (pSBSOpenSensitiveURLAndUnlock) return pSBSOpenSensitiveURLAndUnlock((__bridge CFURLRef)u, 1);
    id ws = icli_ls_workspace(); SEL sel = @selector(openSensitiveURL:withOptions:);
    return [ws respondsToSelector:sel] && MSG(BOOL, NSURL *, id)(ws, sel, u, nil);
#endif
}

static bool waitAwake(bool passcode, CFTimeInterval seconds) {
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + seconds;
    for (;;) {
        IcliLockStatus st = icli_lock_status();
        if (!st.screen_off && (passcode || !st.locked)) return true;
        if (CFAbsoluteTimeGetCurrent() >= deadline) return false;
        icli_settle(0.05);
    }
}

bool icli_wake(void) {
    icli_private_init();
    IcliLockStatus st = icli_lock_status();
    if (!st.locked && !st.screen_off) return true;
    bool passcode = icli_passcode_set();
    if (pSBSUndimScreen) pSBSUndimScreen();
    if (waitAwake(passcode, st.screen_off ? 0.6 : 0)) return true;
    // Waking consumes the first home press and ignores presses for ~0.3 s, so retry to dismiss lock screen.
    for (int i = 0; i < 3; i++) { if (!icli_hid_button("home")) return false; if (waitAwake(passcode, 0.6)) return true; }
    return true;
}

bool icli_undim_screen(void) {
    icli_private_init();
    if (!pSBSUndimScreen) return false;
    pSBSUndimScreen(); return true;
}
bool icli_springboard_started(void) {
    int token = 0; uint64_t state = 0;
    if (notify_register_check("com.apple.springboard.finishedstartup", &token) != NOTIFY_STATUS_OK) return false;
    bool started = notify_get_state(token, &state) == NOTIFY_STATUS_OK && state != 0;
    notify_cancel(token);
    return started;
}

#if TARGET_OS_TV
bool icli_deactivate_screen_saver(void) {
    id svc = loadSingleton("PineBoardServices", true, @"PBSSystemService", @"sharedInstance");
    SEL sel = NSSelectorFromString(@"deactivateScreenSaver");
    if (![svc respondsToSelector:sel]) return false;
    MSG0(void)(svc, sel);
    return true;
}
#endif
