#import "ArchiveInternal.h"
#include <xlocale.h>

static const uint64_t kArchiveByteLimit = 8ULL * 1024 * 1024 * 1024;
static const NSUInteger kArchiveEntryLimit = 400000;

static NSString *overLimit(uint64_t b) {
    return [NSString stringWithFormat:@"%.2f GiB, over the %llu GiB limit", (double)b / (1024.0 * 1024 * 1024), kArchiveByteLimit >> 30];
}
static uint64_t expandedSize(struct archive *r, uint64_t size) {
    for (struct archive_entry *e; archive_read_next_header(r, &e) == ARCHIVE_OK; )
        if (archive_entry_filetype(e) == AE_IFREG && archive_entry_size(e) > 0) size += (uint64_t)archive_entry_size(e);
    return size;
}
char *icli_archive_with_utf8_names(char *(^body)(void)) {
    // uselocale, not setlocale: callers read archives concurrently; fall back if UTF-8 locale is absent.
    locale_t prev = uselocale(NULL), base = duplocale(prev);
    locale_t utf8 = base ? newlocale(LC_CTYPE_MASK, "UTF-8", base) : NULL;
    if (!utf8) { if (base) freelocale(base); return body(); }
    uselocale(utf8); char *res = body(); uselocale(prev); freelocale(utf8);
    return res;
}
static BOOL resolvesInsideRoot(NSString *dir, NSString *realRootPrefix) {
    char buf[PATH_MAX];
    NSString *real = realpath(dir.fileSystemRepresentation, buf) ? icli_str(buf) : nil;
    return real && [[real stringByAppendingString:@"/"] hasPrefix:realRootPrefix];
}
// Check deepest existing ancestor before mkdir so an earlier symlink cannot steer creation outside root.
static BOOL existingAncestorInsideRoot(NSString *dir, NSString *realRootPrefix) {
    struct stat st;
    while (dir.length > 1 && lstat(dir.fileSystemRepresentation, &st) != 0) dir = dir.stringByDeletingLastPathComponent;
    return resolvesInsideRoot(dir, realRootPrefix);
}
NSDictionary *icli_archive_entry_info(struct archive_entry *e, NSString *path) {
    mode_t t = archive_entry_filetype(e);
    return @{@"path": path, @"size": @(archive_entry_size(e)), @"mode": @(archive_entry_perm(e) & 07777),
        @"type": @(t == AE_IFDIR ? "directory" : t == AE_IFLNK ? "symlink" : t == AE_IFREG ? "file" : "other")};
}
NSString *icli_archive_copy_fd(struct archive *r, int fd, uint64_t *total, uint64_t declared,
    uint64_t limit, NSString *writePrefix, const char *readErr) {
    char buf[65536];
    la_ssize_t n;
    while ((n = archive_read_data(r, buf, sizeof(buf))) > 0) {
        if (total && (*total += (uint64_t)n) > limit)
            return [@"archive expands to " stringByAppendingString:overLimit(expandedSize(r, MAX(declared, *total)))];
        for (size_t off = 0; off < (size_t)n; ) {
            ssize_t w = write(fd, buf + off, (size_t)n - off);
            if (w < 0 && errno == EINTR) continue;
            if (w <= 0) return writePrefix ? [NSString stringWithFormat:@"%@: %s", writePrefix, strerror(errno)] : @(strerror(errno));
            off += (size_t)w;
        }
    }
    return n < 0 ? icli_archive_err(r, readErr) : nil;
}

NSString *icli_archive_extract(struct archive *reader, NSString *destination, bool allow_absolute_symlinks,
    bool skip_mac_metadata, NSMutableArray *entries, NSUInteger *count, uint64_t *total) {
    char resolvedRoot[PATH_MAX];
    if (!realpath(destination.fileSystemRepresentation, resolvedRoot)) return @(strerror(errno));
    NSString *realRoot = icli_str(resolvedRoot);
    if (!realRoot) return @"staging directory path is not UTF-8";
    NSString *realRootPrefix = [realRoot stringByAppendingString:@"/"];
    NSString *root = destination.stringByStandardizingPath, *rootPrefix = [root stringByAppendingString:@"/"];
    NSString *const kEscape = @"archive entry escapes its staging directory";
    NSString *failure = nil; struct archive_entry *entry; int status = ARCHIVE_OK;
    while (!failure && (status = archive_read_next_header(reader, &entry)) == ARCHIVE_OK) {
        if (++*count > kArchiveEntryLimit)
            return [NSString stringWithFormat:@"archive contains more than %lu entries", (unsigned long)kArchiveEntryLimit];
        NSString *rel = icli_str(archive_entry_pathname(entry));
        if (!rel.length || rel.isAbsolutePath || [rel.pathComponents containsObject:@".."])
            return @"archive contains an unsafe entry path";
        NSString *path = [[root stringByAppendingPathComponent:rel] stringByStandardizingPath];
        mode_t type = archive_entry_filetype(entry);
        if (skip_mac_metadata && ([rel.pathComponents.firstObject isEqualToString:@"__MACOSX"]
            || (type == AE_IFREG && [rel.lastPathComponent hasPrefix:@"._"]))) continue;
        if ([path isEqualToString:root]) { if (type == AE_IFDIR) continue; return @"archive entry overwrites the staging root"; }
        NSString *parent = path.stringByDeletingLastPathComponent;
        if (![path hasPrefix:rootPrefix] || !existingAncestorInsideRoot(parent, realRootPrefix)) return kEscape;
        if ((failure = icli_archive_mkdir(parent, 0755))) break;
        if (!resolvesInsideRoot(parent, realRootPrefix)) return kEscape;
        if (entries) [entries addObject:icli_archive_entry_info(entry, rel)];
        const char *fs = path.fileSystemRepresentation;
        if (type == AE_IFDIR) failure = icli_archive_mkdir(path, archive_entry_perm(entry) & 0777 ?: 0755);
        else if (type == AE_IFLNK) {
            NSString *target = icli_str(archive_entry_symlink(entry));
            NSString *res = [[parent stringByAppendingPathComponent:target ?: @""] stringByStandardizingPath];
            if (!target.length || (target.isAbsolutePath ? !allow_absolute_symlinks : ![res hasPrefix:rootPrefix]))
                return @"archive symlink escapes its staging directory";
            unlink(fs); NSError *err = nil;
            if (![NSFileManager.defaultManager createSymbolicLinkAtPath:path withDestinationPath:target error:&err]) failure = err.localizedDescription;
        } else if (type == AE_IFREG || archive_entry_hardlink(entry)) {
            if (archive_entry_hardlink(entry)) return @"archive contains a hard link";
            int64_t sz = archive_entry_size(entry);
            if (sz < 0) return @"archive entry has an invalid size";
            if ((uint64_t)sz > kArchiveByteLimit) return [NSString stringWithFormat:@"archive entry %@ is %@", rel, overLimit((uint64_t)sz)];
            int fd = open(fs, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, archive_entry_perm(entry) & 0777 ?: 0644);
            if (fd < 0) return @(strerror(errno));
            failure = icli_archive_copy_fd(reader, fd, total, *total + (uint64_t)sz, kArchiveByteLimit, nil, "archive data could not be read");
            if (close(fd) && !failure) failure = @(strerror(errno));
            if (!failure) chmod(fs, archive_entry_perm(entry) & 07777 ?: 0644);
        } else failure = @"archive contains an unsupported special file";
        // lchown avoids following an existing symlink when a directory entry matches it.
        if (!failure && geteuid() == 0 && type != AE_IFLNK) (void)lchown(fs, (uid_t)archive_entry_uid(entry), (gid_t)archive_entry_gid(entry));
    }
    return !failure && status != ARCHIVE_EOF ? icli_archive_err(reader, "invalid archive") : failure;
}

char *icli_extract_ipa_json(const char *source, const char *destination) {
    return icli_archive_with_utf8_names(^{
        NSString *err = nil; NSUInteger count = 0; uint64_t total = 0; BOOL alloc = NO;
        struct archive *r = icli_archive_open(source, archive_read_support_format_zip, false, "could not open IPA", &err, &alloc);
        if (!alloc) return icli_err_json(err);
        if (r) { err = icli_archive_extract(r, @(destination), false, true, nil, &count, &total); archive_read_free(r); }
        return err ? icli_err_json([@"IPA: " stringByAppendingString:err]) : icli_json(@{@"entries": @(count), @"bytes": @(total)});
    });
}
