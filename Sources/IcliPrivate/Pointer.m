#import "IcliPrivate.h"
#import "IcliJSON.h"
#include <mach/mach_time.h>
#include <math.h>
#include <unistd.h>

// Virtual HID pointer; reports carry position only while buttons/scroll are dispatched as events with the
// device's event-service sender ID (report button bits press in backboardd but never release on iPadOS 26).
typedef void *IcliHIDRef;
typedef unsigned int IcliIOObject;

static IcliHIDRef (*pClientCreate)(CFAllocatorRef), (*pDeviceCreate)(CFAllocatorRef, CFDictionaryRef);
static void (*pDispatch)(IcliHIDRef, IcliHIDRef), (*pSetSender)(IcliHIDRef, uint64_t), (*pSetPhase)(IcliHIDRef, uint32_t);
static void (*pAppend)(IcliHIDRef, IcliHIDRef, uint32_t), (*pSetInteger)(IcliHIDRef, uint32_t, long);
static IcliHIDRef (*pScroll)(CFAllocatorRef, uint64_t, double, double, double, uint32_t);
static IcliHIDRef (*pRelativePointer)(CFAllocatorRef, uint64_t, double, double, double, uint32_t, uint32_t);
static IcliHIDRef (*pButton)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t);
static int (*pHandleReport)(IcliHIDRef, const uint8_t *, CFIndex), (*pEntryID)(IcliIOObject, uint64_t *), (*pRelease)(IcliIOObject);
static int (*pMatchingServices)(unsigned int, CFDictionaryRef, IcliIOObject *);
static CFMutableDictionaryRef (*pMatching)(const char *);
static IcliIOObject (*pNext)(IcliIOObject);
static CFTypeRef (*pSearchProperty)(IcliIOObject, const char *, CFStringRef, CFAllocatorRef, uint32_t);

static IcliHIDRef sPointerClient, sPointerDevice;
static uint64_t sPointerSender, sPointerReportTime;
static uint8_t sPointerButtons;
static uint16_t sPointerX, sPointerY;

// Wheel and pan are required in the descriptor or iPadOS drops dispatched scroll events.
static const uint8_t kPointerDescriptor[] = {
    0x05,0x01,0x09,0x02,0xA1,0x01,0x09,0x01,0xA1,0x00,0x05,0x09,0x19,0x01,0x29,0x03,0x15,0x00,0x25,0x01,
    0x95,0x03,0x75,0x01,0x81,0x02,0x95,0x01,0x75,0x05,0x81,0x03,0x05,0x01,0x09,0x30,0x09,0x31,0x15,0x00,
    0x26,0xFF,0x7F,0x75,0x10,0x95,0x02,0x81,0x02,0x09,0x38,0x15,0x81,0x25,0x7F,0x75,0x08,0x95,0x01,0x81,
    0x06,0x05,0x0C,0x0A,0x38,0x02,0x15,0x81,0x25,0x7F,0x75,0x08,0x95,0x01,0x81,0x06,0xC0,0xC0,
};

static NSString *pointerProduct(void) {
    static NSString *product; static dispatch_once_t once;
    dispatch_once(&once, ^{ product = [NSString stringWithFormat:@"icli pointer %d", getpid()]; });
    return product;
}
static dispatch_queue_t pointerQueue(void) {
    static dispatch_queue_t queue; static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("icli.pointer", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)); });
    return queue;
}
static void dispatchPointerEvent(IcliHIDRef e) { pSetSender(e, sPointerSender); pDispatch(sPointerClient, e); }

static bool loadPointerSymbols(void) {
    static bool loaded;
    if (loaded) return true;
    void *h = icli_pub_framework("IOKit");
    if (!h) return false;
#define S(p, n) (((p) = (__typeof__(p))dlsym(h, n)) != NULL)
    loaded = S(pClientCreate, "IOHIDEventSystemClientCreate") && S(pDispatch, "IOHIDEventSystemClientDispatchEvent")
        && S(pSetSender, "IOHIDEventSetSenderID") && S(pScroll, "IOHIDEventCreateScrollEvent") && S(pSetPhase, "IOHIDEventSetPhase")
        && S(pRelativePointer, "IOHIDEventCreateRelativePointerEvent") && S(pButton, "IOHIDEventCreateButtonEvent")
        && S(pAppend, "IOHIDEventAppendEvent") && S(pSetInteger, "IOHIDEventSetIntegerValue") && S(pDeviceCreate, "IOHIDUserDeviceCreate")
        && S(pHandleReport, "IOHIDUserDeviceHandleReport") && S(pMatching, "IOServiceMatching")
        && S(pMatchingServices, "IOServiceGetMatchingServices") && S(pNext, "IOIteratorNext")
        && S(pSearchProperty, "IORegistryEntrySearchCFProperty") && S(pEntryID, "IORegistryEntryGetRegistryEntryID") && S(pRelease, "IOObjectRelease");
#undef S
    return loaded;
}

static uint64_t findPointerSender(void) {
    IcliIOObject it = 0, svc; uint64_t found = 0;
    if (pMatchingServices(0, pMatching("IOHIDEventService"), &it) != 0) return 0;
    while ((svc = pNext(it))) {
        CFTypeRef prod = pSearchProperty(svc, "IOService", CFSTR("Product"), kCFAllocatorDefault, 3u);
        if (!found && prod && CFGetTypeID(prod) == CFStringGetTypeID() && CFStringCompare(prod, (__bridge CFStringRef)pointerProduct(), 0) == kCFCompareEqualTo)
            pEntryID(svc, &found);
        if (prod) CFRelease(prod);
        pRelease(svc);
    }
    pRelease(it);
    return found;
}

static int ensurePointer(void) {
    if (sPointerSender) return ICLI_POINTER_OK;
    if (!loadPointerSymbols()) return ICLI_POINTER_UNAVAILABLE;
    if (!sPointerClient && !(sPointerClient = pClientCreate(kCFAllocatorDefault))) return ICLI_POINTER_UNAVAILABLE;
    if (!sPointerDevice) {
        NSDictionary *props = @{
            @"ReportDescriptor": [NSData dataWithBytes:kPointerDescriptor length:sizeof(kPointerDescriptor)],
            @"VendorID": @0x05AC, @"ProductID": @0x7650, @"Product": pointerProduct(),
            @"SerialNumber": [NSString stringWithFormat:@"%d", getpid()], @"Transport": @"USB", @"PrimaryUsagePage": @1, @"PrimaryUsage": @2,
        };
        if (!(sPointerDevice = pDeviceCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)props))) return ICLI_POINTER_REFUSED;
    }
    for (int i = 0; i < 50 && !sPointerSender; i++) if (!(sPointerSender = findPointerSender())) usleep(20000);
    return sPointerSender ? ICLI_POINTER_OK : ICLI_POINTER_NOT_READY;
}

static int setPointerButtons(uint8_t buttons) {
    if (buttons == sPointerButtons) return ICLI_POINTER_OK;
    // Wait 20 ms after the last position report so a click cannot outrun it to backboardd.
    uint64_t settle = 20 * NSEC_PER_MSEC, since = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - sPointerReportTime;
    if (since < settle) usleep((useconds_t)((settle - since) / NSEC_PER_USEC));
    uint64_t now = mach_absolute_time();
    IcliHIDRef ptr = pRelativePointer(kCFAllocatorDefault, now, 0, 0, 0, buttons, 0);
    IcliHIDRef btn = pButton(kCFAllocatorDefault, now, buttons, buttons ? 1 : 0, 0);
    int result = ICLI_POINTER_FAILED;
    if (ptr && btn) {
        pSetInteger(btn, 2u << 16, buttons); // kIOHIDEventFieldButtonMask
        pAppend(ptr, btn, 0);
        dispatchPointerEvent(ptr);
        sPointerButtons = buttons; result = ICLI_POINTER_OK;
    }
    if (btn) CFRelease(btn); if (ptr) CFRelease(ptr);
    return result;
}

static int withPointer(int (^body)(void)) {
    __block int result;
    dispatch_sync(pointerQueue(), ^{ if ((result = ensurePointer()) == ICLI_POINTER_OK) result = body(); });
    return result;
}
int icli_pointer_move(double x, double y, int buttons) {
    return withPointer(^{
        sPointerX = (uint16_t)lround(fmin(fmax(x, 0), 1) * 32767);
        sPointerY = (uint16_t)lround(fmin(fmax(y, 0), 1) * 32767);
        const uint8_t report[7] = {0, sPointerX & 0xFF, sPointerX >> 8, sPointerY & 0xFF, sPointerY >> 8, 0, 0};
        int r = pHandleReport(sPointerDevice, report, sizeof(report)) == 0 ? ICLI_POINTER_OK : ICLI_POINTER_FAILED;
        sPointerReportTime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        return r == ICLI_POINTER_OK && buttons >= 0 ? setPointerButtons((uint8_t)(buttons & 0x7)) : r;
    });
}
int icli_pointer_buttons(int buttons) { return withPointer(^{ return setPointerButtons((uint8_t)(buttons & 0x7)); }); }
int icli_pointer_scroll(int phase, double dx, double dy) {
    return withPointer(^{
        IcliHIDRef e = pScroll(kCFAllocatorDefault, mach_absolute_time(), dx, dy, 0, 0);
        if (!e) return ICLI_POINTER_FAILED;
        pSetPhase(e, (uint32_t)phase); dispatchPointerEvent(e); CFRelease(e);
        return ICLI_POINTER_OK;
    });
}
