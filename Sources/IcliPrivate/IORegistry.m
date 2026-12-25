#import "IcliPrivate.h"
#import "IcliJSON.h"
#import <IOKit/IOKitLib.h>

// io_name_t can truncate mid-UTF-8 at 128 bytes; fall back to Latin-1 instead of nil.
static NSString *registryString(const char *bytes) {
    size_t len = strnlen(bytes, sizeof(io_name_t));
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithBytes:bytes length:len encoding:NSISOLatin1StringEncoding] ?: @"";
}
static void walkRegistry(io_registry_entry_t entry, const char *plane, int depth, NSMutableArray *entries) {
    if (depth > 5 || entries.count >= 300) return;
    io_name_t name = {0}, cls = {0};
    IORegistryEntryGetName(entry, name);
    IOObjectGetClass(entry, cls);
    [entries addObject:@{@"name": registryString(name), @"class": registryString(cls), @"depth": @(depth)}];
    io_iterator_t children = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildIterator(entry, plane, &children) != KERN_SUCCESS) return;
    for (io_registry_entry_t child; (child = IOIteratorNext(children)); IOObjectRelease(child))
        walkRegistry(child, plane, depth + 1, entries);
    IOObjectRelease(children);
}
char *icli_ioreg_json(const char *plane) {
    const char *planeName = plane && *plane ? plane : kIOServicePlane;
    io_registry_entry_t root = IORegistryGetRootEntry(kIOMainPortDefault);
    if (!root) return icli_json_or_empty(@{@"entries": @[], @"error": @"no io registry"});
    NSMutableArray *entries = NSMutableArray.new;
    walkRegistry(root, planeName, 0, entries);
    IOObjectRelease(root);
    return icli_json_or_empty(@{@"plane": @(planeName), @"entries": entries, @"count": @(entries.count)});
}

static BOOL namesDisplay(NSString *name) {
    for (NSString *part in @[@"display", @"framebuffer", @"appleclcd", @"gpu"])
        if ([name.lowercaseString containsString:part]) return YES;
    return NO;
}
// Numbers, short strings and small blobs; geometry and identity all fit, firmware tables do not.
static NSMutableDictionary *smallProperties(io_registry_entry_t entry) {
    NSMutableDictionary *kept = [NSMutableDictionary dictionary];
    CFMutableDictionaryRef copied = NULL;
    if (IORegistryEntryCreateCFProperties(entry, &copied, kCFAllocatorDefault, kNilOptions) != KERN_SUCCESS || !copied) return kept;
    NSDictionary *all = CFBridgingRelease(copied);
    for (id key in all) {
        id value = all[key];
        if (![key isKindOfClass:NSString.class]) continue;
        if ([value isKindOfClass:NSNumber.class] ? isfinite([value doubleValue]) : [value isKindOfClass:NSString.class] && [value length] <= 96) kept[key] = value;
        else if ([value isKindOfClass:NSData.class] && [value length] <= 16) kept[key] = [value description];
    }
    return kept;
}
// Ported from vphone. The registry walk above stops at a depth that hides the
// display controllers, so this matches every IOService and keeps the display ones.
char *icli_display_hardware_json(void) {
    NSMutableArray *rows = [NSMutableArray array];
    // iBoot leaves the boot display's scale and rotation in /chosen, among identifiers that do not belong in this report.
    io_registry_entry_t chosen = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/chosen");
    if (chosen) {
        NSMutableDictionary *properties = smallProperties(chosen);
        for (NSString *key in properties.allKeys) if (!namesDisplay(key)) [properties removeObjectForKey:key];
        if (properties.count) [rows addObject:@{@"class": @"IODeviceTree:/chosen", @"name": @"chosen", @"properties": properties}];
        IOObjectRelease(chosen);
    }
    io_iterator_t services = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOService"), &services) != KERN_SUCCESS)
        return icli_err_json(@"the I/O Registry cannot be enumerated");
    for (io_object_t entry; rows.count < 64 && (entry = IOIteratorNext(services)); IOObjectRelease(entry)) {
        io_name_t cls = {0}, name = {0};
        if (IOObjectGetClass(entry, cls) != KERN_SUCCESS || !namesDisplay(registryString(cls))) continue;
        IORegistryEntryGetName(entry, name);
        [rows addObject:@{@"class": registryString(cls), @"name": registryString(name), @"properties": smallProperties(entry)}];
    }
    IOObjectRelease(services);
    return icli_json(@{@"displays": rows, @"count": @(rows.count)});
}
