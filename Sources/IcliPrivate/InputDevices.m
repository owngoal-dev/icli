#import "IcliPrivate.h"
#import "IcliJSON.h"

// Ported from vphone.
char *icli_input_devices_json(void) {
    void *iokit = icli_pub_framework("IOKit");
    CFTypeRef (*create)(CFAllocatorRef) = iokit ? dlsym(iokit, "IOHIDEventSystemClientCreate") : NULL;
    CFArrayRef (*copyServices)(CFTypeRef) = iokit ? dlsym(iokit, "IOHIDEventSystemClientCopyServices") : NULL;
    CFTypeRef (*copyProperty)(CFTypeRef, CFStringRef) = iokit ? dlsym(iokit, "IOHIDServiceClientCopyProperty") : NULL;
    CFTypeRef (*registryID)(CFTypeRef) = iokit ? dlsym(iokit, "IOHIDServiceClientGetRegistryID") : NULL;
    if (!create || !copyServices || !copyProperty) return icli_err_json(@"the HID service list is unavailable on this system");
    CFTypeRef client = create(kCFAllocatorDefault);
    if (!client) return icli_err_json(@"the HID event system did not accept a client");
    NSArray *services = CFBridgingRelease(copyServices(client)) ?: @[];
    NSArray *keys = @[@"Product", @"Transport", @"VendorID", @"ProductID", @"PrimaryUsagePage", @"PrimaryUsage",
        @"DeviceUsagePairs", @"DisplayIntegrated", @"DisplayID", @"DisplayIdentifier", @"DisplayUUID",
        @"PixelWidth", @"PixelHeight", @"DigitizerSurfaceDimensions", @"DisplaySurfaceDimensions",
        @"DigitizerSurfaceWidth", @"DigitizerSurfaceHeight", @"PhysicalMaxX", @"PhysicalMaxY",
        @"LogicalMaxX", @"LogicalMaxY", @"MinX", @"MinY", @"MaxX", @"MaxY", @"ReportDescriptor"];
    NSMutableArray *rows = [NSMutableArray array];
    for (id service in services) {
        NSMutableDictionary *properties = [NSMutableDictionary dictionary];
        for (NSString *key in keys) {
            id value = CFBridgingRelease(copyProperty((__bridge CFTypeRef)service, (__bridge CFStringRef)key));
            if ([value isKindOfClass:NSData.class])
                value = [[value subdataWithRange:NSMakeRange(0, MIN([value length], (NSUInteger)4096))] base64EncodedStringWithOptions:0];
            if (value && [NSJSONSerialization isValidJSONObject:@[value]]) properties[key] = value;
        }
        NSMutableDictionary *row = [@{@"properties": properties} mutableCopy];
        CFTypeRef identifier = registryID ? registryID((__bridge CFTypeRef)service) : NULL;
        if (identifier && CFGetTypeID(identifier) == CFNumberGetTypeID()) row[@"registry_id"] = (__bridge NSNumber *)identifier;
        [rows addObject:row];
        if (rows.count == 64) break;
    }
    CFRelease(client);
    return icli_json(@{@"devices": rows, @"count": @(services.count)});
}
