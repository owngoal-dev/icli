#import <Foundation/Foundation.h>
#include <sys/attr.h>
#import "SnapshotInternal.h"

// Hand-built fs_snapshot_list batches for the parser. No snapshot of this Mac
// is listed or deleted.
static size_t append(char *buffer, size_t offset, const char *name, bool named, int32_t dataOffset) {
    size_t bytes = strlen(name) + 1, length = (sizeof(uint32_t) + sizeof(attribute_set_t) + sizeof(attrreference_t) + bytes + 7) & ~(size_t)7;
    uint32_t stored = (uint32_t)length;
    attribute_set_t returned = {.commonattr = named ? ATTR_CMN_NAME : 0};
    attrreference_t ref = {.attr_dataoffset = dataOffset, .attr_length = (u_int32_t)bytes};
    char *entry = buffer + offset, *field = entry + sizeof(stored) + sizeof(returned);
    memset(entry, 0, length);
    memcpy(entry, &stored, sizeof(stored)); memcpy(entry + sizeof(stored), &returned, sizeof(returned));
    memcpy(field, &ref, sizeof(ref)); memcpy(field + sizeof(ref), name, bytes);
    return offset + length;
}

static int failures;
static void expect(const char *what, NSArray *wanted, const char *buffer, size_t size, int entries) {
    // A heap copy of the exact size, so that the address sanitizer sees a read past it.
    char *copy = malloc(size ?: 1); memcpy(copy, buffer, size);
    NSMutableOrderedSet *names = NSMutableOrderedSet.new;
    icli_apfs_snapshot_parse(copy, size, entries, names);
    free(copy);
    if ([names.array isEqual:wanted]) return;
    failures++; fprintf(stderr, "FAIL %s: %s\n", what, names.array.description.UTF8String);
}

int main(void) {
    @autoreleasepool {
        char buffer[4096];
        const int32_t direct = sizeof(attrreference_t);
        const size_t header = sizeof(uint32_t) + sizeof(attribute_set_t);
        size_t size = append(buffer, append(buffer, 0, "com.apple.os.update-4EC2", true, direct), "orig-fs.disabled.rn-4EC2", true, direct);
        NSArray *both = @[@"com.apple.os.update-4EC2", @"orig-fs.disabled.rn-4EC2"];
        expect("two names", both, buffer, size, 2);
        expect("more entries claimed than there are", both, buffer, size, 50);
        expect("a cut-off header", @[], buffer, 10, 1);
        expect("nothing", @[], buffer, 0, 1);

        size = append(buffer, 0, "without-the-attribute", false, direct);
        size = append(buffer, size, "offset-past-the-entry", true, 4096);
        size = append(buffer, size, "offset-before-it", true, -64);
        size = append(buffer, size, "good", true, direct);
        expect("entries without a usable name", @[@"good"], buffer, size, 4);

        for (uint32_t length = 0; length < 2; length++) {
            uint32_t bad = length ? 1u << 30 : 0;
            size = append(buffer, 0, "bad-length", true, direct); memcpy(buffer, &bad, sizeof(bad));
            expect("a wrong entry length", @[], buffer, size, 1);
        }
        size = append(buffer, 0, "unterminated", true, direct);
        buffer[header + sizeof(attrreference_t) + strlen("unterminated")] = 'x';
        expect("a name without its end", @[], buffer, size, 1);
        uint32_t tight = (uint32_t)header + 4;
        size = append(buffer, 0, "short", true, direct); memcpy(buffer, &tight, sizeof(tight));
        expect("an entry too short for a reference", @[], buffer, tight, 1);
    }
    if (!failures) puts("snapshot batches: all checks passed");
    return failures ? 1 : 0;
}
