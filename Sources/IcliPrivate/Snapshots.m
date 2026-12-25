#import "IcliPrivate.h"
#import "IcliJSON.h"
#import "SnapshotInternal.h"
#include <errno.h>
#include <fcntl.h>
#include <sys/attr.h>
#include <sys/snapshot.h>
#include <unistd.h>

// Ported from vphone's vphoned_apfs.m (MIT).
enum { SnapshotBufferBytes = 64 * 1024, SnapshotBatches = 64 };

void icli_apfs_snapshot_parse(const char *buffer, size_t size, int entries, NSMutableOrderedSet<NSString *> *names) {
    const size_t header = sizeof(uint32_t) + sizeof(attribute_set_t);
    const char *entry = buffer, *end = buffer + size;
    for (int i = 0; i < entries && (size_t)(end - entry) >= header; i++) {
        // Each entry: its length, the attributes returned, then an attrreference
        // whose offset is relative to the reference itself.
        uint32_t length; attribute_set_t returned; attrreference_t ref;
        memcpy(&length, entry, sizeof(length)); memcpy(&returned, entry + sizeof(length), sizeof(returned));
        if (length < header || length > (size_t)(end - entry)) break;
        const char *field = entry + header;
        entry += length;
        if (!(returned.commonattr & ATTR_CMN_NAME) || length - header < sizeof(ref)) continue;
        memcpy(&ref, field, sizeof(ref));
        size_t room = length - header;
        if (ref.attr_dataoffset < (int32_t)sizeof(ref) || (size_t)ref.attr_dataoffset >= room || ref.attr_length < 2
            || ref.attr_length > room - (size_t)ref.attr_dataoffset) continue;
        const char *name = field + ref.attr_dataoffset;
        NSString *text = name[ref.attr_length - 1] == '\0' ? icli_str(name) : nil;
        if (text.length) [names addObject:text];
    }
}

char *icli_apfs_snapshots_json(const char *mount, int *status) {
    int directory = open(mount, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (directory < 0) { *status = errno ?: EIO; return NULL; }
    struct attrlist attributes = {.bitmapcount = ATTR_BIT_MAP_COUNT, .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME};
    NSMutableOrderedSet<NSString *> *names = NSMutableOrderedSet.new;
    char *buffer = malloc(SnapshotBufferBytes);
    *status = buffer ? 0 : ENOMEM;
    // Each call goes on where the last one stopped and answers 0 at the end. A
    // batch without a new name ends the walk as well, so a kernel that starts
    // over on every call cannot keep it going.
    for (int batch = 0; *status == 0 && batch < SnapshotBatches; batch++) {
        int entries = fs_snapshot_list(directory, &attributes, buffer, SnapshotBufferBytes, 0);
        if (entries < 0) *status = errno ?: EIO;
        if (entries <= 0) break;
        NSUInteger known = names.count;
        icli_apfs_snapshot_parse(buffer, SnapshotBufferBytes, entries, names);
        if (names.count == known) break;
    }
    free(buffer); close(directory);
    return *status == 0 ? icli_json(@{@"snapshots": names.array}) : NULL;
}

int icli_apfs_snapshot_delete(const char *mount, const char *name) {
    if (!name[0]) return EINVAL;
    int directory = open(mount, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (directory < 0) return errno ?: EIO;
    int status = fs_snapshot_delete(directory, name, 0) == 0 ? 0 : (errno ?: EIO);
    close(directory);
    return status;
}
