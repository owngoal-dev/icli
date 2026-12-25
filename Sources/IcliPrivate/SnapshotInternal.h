#pragma once
#import <Foundation/Foundation.h>

/// Adds the snapshot names of one fs_snapshot_list batch to `names`. Entries
/// without a usable name are skipped, and a malformed one ends the batch.
void icli_apfs_snapshot_parse(const char *buffer, size_t size, int entries, NSMutableOrderedSet<NSString *> *names);
