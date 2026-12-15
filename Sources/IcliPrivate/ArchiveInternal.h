#pragma once
#import "IcliPrivate.h"
#import "IcliJSON.h"
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

// Runs `body` under a thread-local UTF-8 LC_CTYPE (daemons start in C locale).
char *icli_archive_with_utf8_names(char *(^body)(void));
NSDictionary *icli_archive_entry_info(struct archive_entry *entry, NSString *path);
NSString *icli_archive_extract(struct archive *reader, NSString *destination, bool allow_absolute_symlinks,
    bool skip_mac_metadata, NSMutableArray *entries, NSUInteger *count, uint64_t *total);
NSString *icli_archive_copy_fd(struct archive *r, int fd, uint64_t *total, uint64_t declared,
    uint64_t limit, NSString *writePrefix, const char *readErr);

static inline NSString *icli_archive_err(struct archive *r, const char *fb) { return @(archive_error_string(r) ?: fb); }
static inline NSString *icli_archive_mkdir(NSString *path, mode_t mode) {
    NSError *err = nil;
    return [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES
        attributes:@{NSFilePosixPermissions: @(mode)} error:&err] ? nil : err.localizedDescription;
}
static inline struct archive *icli_archive_new(int (*fmt)(struct archive *), bool filters, NSString **err) {
    struct archive *r = archive_read_new();
    if (!r) { if (err) *err = @"archive allocation failed"; return NULL; }
    fmt(r); if (filters) archive_read_support_filter_all(r);
    return r;
}
static inline struct archive *icli_archive_open(const char *path, int (*fmt)(struct archive *), bool filters,
    const char *fb, NSString **err, BOOL *allocated) {
    struct archive *r = icli_archive_new(fmt, filters, err);
    if (!r) return NULL;
    if (allocated) *allocated = YES;
    if (archive_read_open_filename(r, path, 65536) == ARCHIVE_OK) return r;
    if (err) *err = icli_archive_err(r, fb);
    archive_read_free(r); return NULL;
}
