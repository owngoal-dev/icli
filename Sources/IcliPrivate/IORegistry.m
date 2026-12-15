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
