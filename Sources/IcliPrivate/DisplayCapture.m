#import "IcliPrivate.h"
#import "IcliJSON.h"
#import "DisplaysInternal.h"
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurfaceRef.h>
#import <ImageIO/ImageIO.h>
#import <mach/mach.h>

// Ported from vphone.

static const size_t kMaxBytes = 64 * 1024 * 1024;

/// CoreAnimation's name and pixels for the display FrontBoard shows as the main
/// one. The render server takes only a name, so it has to be a unique one.
static NSDictionary *captureSource(NSString **reason) {
    NSDictionary *layout = icli_display_layout(20, reason), *monitor = [layout[@"monitors"] firstObject], *display = nil;
    if (!layout) return nil;
    if (![layout[@"geometry_available"] boolValue]) { *reason = @"FrontBoard's display geometry is incomplete on this system"; return nil; }
    NSArray<NSDictionary *> *displays = layout[@"cadisplays"];
    NSUInteger sameID = 0, sameName = 0;
    for (NSDictionary *row in displays) if ([row[@"displayId"] isEqual:monitor[@"display_id"]]) { display = row; sameID++; }
    NSString *name = display[@"name"];
    for (NSDictionary *row in displays) sameName += name && [row[@"name"] isEqual:name];
    // A list cut at its limit can hide a second display with that name.
    if (sameID != 1 || sameName != 1 || displays.count >= IcliDisplayLimit || ![name isKindOfClass:NSString.class] || ![display[@"bounds"] isKindOfClass:NSDictionary.class]) {
        *reason = @"FrontBoard's main display does not match exactly one CoreAnimation display"; return nil;
    }
    double width = [display[@"bounds"][@"width"] doubleValue], height = [display[@"bounds"][@"height"] doubleValue], scale = [monitor[@"point_scale"] doubleValue];
    if (width < 1 || height < 1 || width > 16384 || height > 16384 || floor(width) != width || floor(height) != height) {
        *reason = [NSString stringWithFormat:@"the display's %g x %g pixels cannot be captured", width, height]; return nil;
    }
    NSString *left = monitor[@"hardware_identifier"], *right = display[@"uniqueId"];
    NSUUID *leftID = [left isKindOfClass:NSString.class] ? [[NSUUID alloc] initWithUUIDString:left] : nil;
    NSUUID *rightID = [right isKindOfClass:NSString.class] ? [[NSUUID alloc] initWithUUIDString:right] : nil;
    // Without two identifiers to compare, the name and the size have to agree.
    BOOL same = leftID && rightID ? [leftID isEqual:rightID]
        : [monitor[@"display_name"] isEqual:name] && width == [monitor[@"reference_bounds"][@"width"] doubleValue] * scale
            && height == [monitor[@"reference_bounds"][@"height"] doubleValue] * scale;
    if (!same) { *reason = @"FrontBoard and CoreAnimation disagree about the main display"; return nil; }
    NSMutableDictionary *source = [@{@"name": name, @"display_id": monitor[@"display_id"], @"point_scale": monitor[@"point_scale"],
        @"bounds_pixels": display[@"bounds"], @"bounds": monitor[@"bounds"], @"reference_bounds": monitor[@"reference_bounds"],
        @"interface_orientation": monitor[@"interface_orientation"]} mutableCopy];
    source[@"hardware_identifier"] = leftID.UUIDString;
    return source;
}

static NSData *encodePNG(IOSurfaceRef surface, size_t width, size_t height) {
    size_t stride = IOSurfaceGetBytesPerRow(surface);
    NSMutableData *png = [NSMutableData data];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, IOSurfaceGetBaseAddress(surface), stride * height, NULL);
    CGImageRef image = space && provider ? CGImageCreate(width, height, 8, 32, stride, space, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, provider, NULL, false, kCGRenderingIntentDefault) : NULL;
    CGImageDestinationRef destination = image ? CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png, CFSTR("public.png"), 1, NULL) : NULL;
    if (destination) CGImageDestinationAddImage(destination, image, NULL);
    BOOL ok = destination && CGImageDestinationFinalize(destination);
    if (destination) CFRelease(destination);
    CGImageRelease(image); CGDataProviderRelease(provider); CGColorSpaceRelease(space);
    return ok && png.length ? png : nil;
}

static NSData *renderDisplay(NSString *name, size_t width, size_t height, NSString **reason) {
    void *quartz = icli_pub_framework("QuartzCore");
    void (*render)(mach_port_t, CFStringRef, IOSurfaceRef, int32_t, int32_t) = quartz ? dlsym(quartz, "CARenderServerRenderDisplay") : NULL;
    if (!render) { *reason = @"the render server's capture call is unavailable"; return nil; }
    size_t stride = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4);
    if (stride < width * 4 || stride > kMaxBytes / height) { *reason = @"the display is too large to capture"; return nil; }
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (__bridge id)kIOSurfaceWidth: @(width), (__bridge id)kIOSurfaceHeight: @(height), (__bridge id)kIOSurfaceBytesPerElement: @4,
        (__bridge id)kIOSurfaceBytesPerRow: @(stride), (__bridge id)kIOSurfacePixelFormat: @0x42475241 /* BGRA */});
    if (!surface) { *reason = @"the capture surface could not be allocated"; return nil; }
    NSData *png = nil;
    size_t bytes = IOSurfaceGetAllocSize(surface);
    // The storage neither moves nor goes away while the surface is held.
    uint8_t *base = IOSurfaceGetBaseAddress(surface);
    if (!base || IOSurfaceGetBytesPerRow(surface) < width * 4 || IOSurfaceGetBytesPerRow(surface) > bytes / height || IOSurfaceLock(surface, 0, NULL) != KERN_SUCCESS) {
        *reason = @"the capture surface is unusable"; CFRelease(surface); return nil;
    }
    // The call reports no error, so a surface that is still zero afterwards is how a failure shows.
    memset(base, 0, bytes);
    IOSurfaceUnlock(surface, 0, NULL);
    render(MACH_PORT_NULL, (__bridge CFStringRef)name, surface, 0, 0);
    if (IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL) == KERN_SUCCESS) {
        // Equal to itself shifted by one byte, from a first byte of zero: all of it is zero.
        BOOL drawn = base[0] != 0 || memcmp(base, base + 1, bytes - 1) != 0;
        if (drawn) png = encodePNG(surface, width, height);
        if (!png) *reason = drawn ? @"the capture could not be encoded" : @"the render server drew nothing; the display may be off";
        IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
    } else *reason = @"the captured surface could not be read";
    CFRelease(surface);
    return png;
}

char *icli_display_capture_json(const char *path) {
    NSString *file = icli_str(path);
    if (!file.length) return icli_err_json(@"a path for the capture is required");
    static dispatch_semaphore_t slot; static dispatch_once_t once;
    dispatch_once(&once, ^{ slot = dispatch_semaphore_create(1); });
    if (dispatch_semaphore_wait(slot, DISPATCH_TIME_NOW) != 0) return icli_err_json(@"another display capture is still running");
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSDictionary *source = nil; __block NSData *png = nil; __block NSString *reason = nil;
    // Off the caller's thread, so that a render call that never returns costs the caller only the deadline.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSString *why = nil;
            @try {
                source = captureSource(&why);
                NSDictionary *pixels = source[@"bounds_pixels"];
                if (source) png = renderDisplay(source[@"name"], [pixels[@"width"] unsignedLongValue], [pixels[@"height"] unsignedLongValue], &why);
                // The display can turn or change while it is drawn.
                if (png && ![captureSource(&why) isEqual:source]) { png = nil; why = why ?: @"the display changed during the capture"; }
            } @catch (NSException *e) { png = nil; why = e.reason ?: e.name; }
            reason = why;
        }
        dispatch_semaphore_signal(slot); dispatch_semaphore_signal(done);
    });
    if (!icli_wait_running_main(done, 45)) return icli_err_json(@"the render server did not answer within 45 seconds");
    if (!png) return icli_err_json(reason);
    NSError *error = nil;
    if (![png writeToFile:file options:NSDataWritingAtomic error:&error]) return icli_err_json(error.localizedDescription);
    return icli_json(@{@"width": source[@"bounds_pixels"][@"width"], @"height": source[@"bounds_pixels"][@"height"], @"source": source});
}
