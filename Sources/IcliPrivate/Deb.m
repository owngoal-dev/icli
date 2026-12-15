#import "ArchiveInternal.h"

static const int64_t kDebMemberLimit = 512LL * 1024 * 1024;
typedef struct { struct archive *outer; char buf[65536]; } NestedMember;

static NSString *entryName(const char *raw) { return raw ? icli_str(raw) : @""; }
static NSString *pathErr(const char *pfx, NSString *dst) { return [NSString stringWithFormat:@"%s%@: %s", pfx, dst, strerror(errno)]; }
static la_ssize_t readNested(struct archive *r, void *ctx, const void **out) {
    NestedMember *m = ctx; *out = m->buf;
    la_ssize_t n = archive_read_data(m->outer, m->buf, sizeof(m->buf));
    if (n < 0) archive_set_error(r, EIO, "%s", archive_error_string(m->outer) ?: "deb member could not be read");
    return n;
}
// Stream data.tar from the outer ar reader; free reader before `member`.
static struct archive *nestedTarReader(struct archive *outer, NestedMember **member, NSString **err) {
    *member = calloc(1, sizeof(NestedMember));
    struct archive *r = *member ? icli_archive_new(archive_read_support_format_tar, true, err) : NULL;
    if (r) {
        (*member)->outer = outer;
        if (archive_read_open(r, *member, NULL, readNested, NULL) == ARCHIVE_OK) return r;
        *err = icli_archive_err(r, "invalid tar member"); archive_read_free(r);
    } else if (!*err) *err = @"archive allocation failed";
    free(*member); *member = NULL; return NULL;
}
static NSData *readMember(struct archive *r, struct archive_entry *e, NSString **err) {
    int64_t sz = archive_entry_size(e);
    if (sz < 0 || sz > kDebMemberLimit) { *err = @"deb member exceeds 512 MiB"; return nil; }
    NSMutableData *data = [NSMutableData dataWithCapacity:(NSUInteger)sz];
    char buf[65536]; la_ssize_t n;
    while ((n = archive_read_data(r, buf, sizeof(buf))) > 0) [data appendBytes:buf length:(NSUInteger)n];
    if (n < 0) { *err = icli_archive_err(r, "deb member could not be read"); return nil; }
    return data;
}
static NSDictionary *parseControl(NSString *text, NSMutableArray *order) {
    NSMutableDictionary *fields = NSMutableDictionary.new;
    NSString *cur = nil;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (!line.length) { if (fields.count) break; continue; }
        if ([line hasPrefix:@" "] || [line hasPrefix:@"\t"]) {
            if (cur) fields[cur] = [fields[cur] stringByAppendingFormat:@"\n%@", [line substringFromIndex:1]];
            continue;
        }
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        cur = [line substringToIndex:colon.location];
        fields[cur] = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        [order addObject:cur];
    }
    return fields;
}
static NSString *walkTarReader(struct archive *r, NSString *dst, NSMutableArray *entries, NSMutableDictionary *texts, bool absLinks) {
    if (dst) { NSUInteger c = 0; uint64_t t = 0; return icli_archive_extract(r, dst, absLinks, false, entries, &c, &t); }
    NSString *err = nil; struct archive_entry *e; int status;
    while ((status = archive_read_next_header(r, &e)) == ARCHIVE_OK) {
        NSString *path = entryName(archive_entry_pathname(e));
        if (!path) return @"deb contains an entry name that is not UTF-8";
        [entries addObject:icli_archive_entry_info(e, path)];
        // Only top-level control files count; skip "list" (icli's own installed-file list).
        NSString *name = path.lastPathComponent, *top = [path hasPrefix:@"./"] ? [path substringFromIndex:2] : path;
        if (texts && [top isEqualToString:name] && ![name isEqualToString:@"list"]
            && archive_entry_filetype(e) == AE_IFREG && archive_entry_size(e) <= 1024 * 1024) {
            NSData *body = readMember(r, e, &err);
            if (err) return err;
            texts[name] = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] ?: [body base64EncodedStringWithOptions:0];
        }
    }
    return status != ARCHIVE_EOF ? icli_archive_err(r, "invalid tar member") : nil;
}
static NSString *walkTar(NSData *data, NSString *dst, NSMutableArray *entries, NSMutableDictionary *texts, bool absLinks) {
    NSString *err = nil;
    struct archive *r = icli_archive_new(archive_read_support_format_tar, true, &err);
    if (!r) return err;
    err = archive_read_open_memory(r, data.bytes, data.length) != ARCHIVE_OK
        ? icli_archive_err(r, "invalid tar member") : walkTarReader(r, dst, entries, texts, absLinks);
    archive_read_free(r); return err;
}

static char *readDeb(const char *path, const char *destination) {
    NSString *err = nil, *root = destination ? @(destination) : nil;
    struct archive *r = icli_archive_open(path, archive_read_support_format_ar, false, "could not open deb", &err, NULL);
    if (!r) return icli_err_json(err);
    NSMutableDictionary *res = NSMutableDictionary.new, *controlTexts = NSMutableDictionary.new;
    NSMutableArray *dataEntries = NSMutableArray.new, *controlEntries = NSMutableArray.new;
    struct archive_entry *e; int status = ARCHIVE_OK;
    while (!err && (status = archive_read_next_header(r, &e)) == ARCHIVE_OK) {
        NSString *name = entryName(archive_entry_pathname(e));
        if (!name) err = @"deb contains a member name that is not UTF-8";
        else if ([name hasPrefix:@"debian-binary"]) {
            NSData *body = readMember(r, e, &err);
            NSString *ver = [[[NSString alloc] initWithData:body ?: NSData.data encoding:NSUTF8StringEncoding]
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!err && ![ver isEqualToString:@"2.0"]) err = [@"unsupported deb format version: " stringByAppendingString:ver ?: @""];
            res[@"format"] = ver ?: @"";
        } else if ([name hasPrefix:@"control.tar"]) {
            res[@"control_member"] = name;
            NSData *body = readMember(r, e, &err);
            if (!err) err = walkTar(body, nil, controlEntries, controlTexts, false);
            if (!err && root) {
                NSString *debian = [root stringByAppendingPathComponent:@"DEBIAN"];
                err = icli_archive_mkdir(debian, 0755) ?: walkTar(body, debian, nil, nil, false);
            }
        } else if ([name hasPrefix:@"data.tar"]) {
            res[@"data_member"] = name;
            NestedMember *member = NULL; struct archive *tar = nestedTarReader(r, &member, &err);
            if (tar) { err = walkTarReader(tar, root, dataEntries, nil, true); archive_read_free(tar); free(member); }
        } else err = [@"unexpected deb member: " stringByAppendingString:name];
    }
    if (!err && status != ARCHIVE_EOF) err = icli_archive_err(r, "invalid deb archive");
    archive_read_free(r);
    if (!err && !controlTexts[@"control"]) err = @"deb has no control file";
    if (!err && !res[@"data_member"]) err = @"deb has no data member";
    if (err) return icli_err_json(err);
    NSMutableArray *order = NSMutableArray.new;
    NSDictionary *fields = parseControl(controlTexts[@"control"], order);
    if (!fields[@"Package"] || !fields[@"Version"]) return icli_err_json(@"deb control lacks Package or Version");
    [res addEntriesFromDictionary:@{@"control": fields, @"control_order": order, @"control_files": controlEntries,
        @"control_texts": controlTexts, @"files": dataEntries, @"extracted": root ? @YES : @NO,
        @"scripts": [controlTexts.allKeys filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"SELF IN %@", @[@"preinst", @"postinst", @"prerm", @"postrm"]]]}];
    if (root) res[@"destination"] = root;
    return icli_json(res);
}

static NSString *recordedPath(const char *raw) {
    NSString *p = entryName(raw);
    if (!p) return nil;
    if ([p hasPrefix:@"./"]) p = [p substringFromIndex:1];
    p = ([p hasPrefix:@"/"] ? p : [@"/" stringByAppendingString:p]).stringByStandardizingPath;
    return p.length > 1 ? p : @"/.";
}
static NSString *applyEntryMetadata(NSString *dst, struct archive_entry *e) {
    const char *fs = dst.fileSystemRepresentation;
    if ((archive_entry_filetype(e) != AE_IFLNK && chmod(fs, (archive_entry_perm(e) & 07777) ?: 0644) != 0)
        || (geteuid() == 0 && lchown(fs, (uid_t)archive_entry_uid(e), (gid_t)archive_entry_gid(e)) != 0))
        return @(strerror(errno));
    return nil;
}
static char *unpackDeb(const char *path, const char *prefix, const char **skip, int skip_count) {
    NSMutableSet *skipped = NSMutableSet.new;
    for (int i = 0; i < skip_count; i++) if (skip[i]) [skipped addObject:@(skip[i])];
    NSMutableArray *installed = NSMutableArray.new, *kept = NSMutableArray.new;
    NSString *err = nil, *root = prefix && *prefix ? @(prefix) : @"";
    BOOL allocated = NO;
    struct archive *ar = icli_archive_open(path, archive_read_support_format_ar, false, "could not open deb", &err, &allocated), *tar = NULL;
    if (!allocated) return icli_err_json(err);
    NestedMember *source = NULL; struct archive_entry *e;
    while (ar && !err && !tar && archive_read_next_header(ar, &e) == ARCHIVE_OK) {
        const char *raw = archive_entry_pathname(e);
        if (raw && strncmp(raw, "data.tar", 8) == 0) tar = nestedTarReader(ar, &source, &err);
    }
    if (!err && !tar) err = @"deb has no data member";
    int status = ARCHIVE_OK;
    while (!err && tar && (status = archive_read_next_header(tar, &e)) == ARCHIVE_OK) {
        NSString *rel = recordedPath(archive_entry_pathname(e));
        if (!rel) { err = @"deb contains an entry name that is not UTF-8"; break; }
        if ([rel.pathComponents containsObject:@".."]) { err = @"deb contains an unsafe path"; break; }
        [installed addObject:rel];
        if ([rel isEqualToString:@"/."]) continue;
        if ([skipped containsObject:rel]) { [kept addObject:rel]; continue; }
        NSString *dst = [root stringByAppendingString:rel];
        const char *dstFS = dst.fileSystemRepresentation; mode_t type = archive_entry_filetype(e);
        struct stat existing, resolved; BOOL exists = lstat(dstFS, &existing) == 0;
        if (type == AE_IFDIR) {
            if (stat(dstFS, &resolved) == 0 && S_ISDIR(resolved.st_mode)) continue; // /var etc. are symlinks on iOS
            err = exists ? [NSString stringWithFormat:@"%@ exists and is not a directory", dst]
                : (icli_archive_mkdir(dst, archive_entry_perm(e) & 07777 ?: 0755) ?: applyEntryMetadata(dst, e));
            continue;
        }
        if (exists && S_ISDIR(existing.st_mode)) { err = [NSString stringWithFormat:@"%@ is a directory but the package ships a file", dst]; break; }
        if ((err = icli_archive_mkdir(dst.stringByDeletingLastPathComponent, 0755))) break;
        NSString *stg = [dst stringByAppendingString:@".dpkg-new"];
        const char *stgFS = stg.fileSystemRepresentation, *hardlink = archive_entry_hardlink(e);
        unlink(stgFS);
        if (hardlink) {
            NSString *linked = recordedPath(hardlink);
            if (!linked || [linked.pathComponents containsObject:@".."] || [linked isEqualToString:@"/."])
                err = [NSString stringWithFormat:@"%@: unsafe hard link", rel];
            else if (link([root stringByAppendingString:linked].fileSystemRepresentation, stgFS) != 0) err = pathErr("hard link ", dst);
        } else if (type == AE_IFLNK) {
            const char *target = archive_entry_symlink(e);
            if (!target || !*target || symlink(target, stgFS) != 0) err = pathErr("symlink ", dst);
        } else if (type == AE_IFREG) {
            int fd = open(stgFS, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
            if (fd < 0) err = pathErr("", dst);
            else {
                err = icli_archive_copy_fd(tar, fd, NULL, 0, 0, dst, "deb data could not be read");
                if (!err && fsync(fd) != 0) err = @(strerror(errno));
                close(fd);
            }
        } else err = [NSString stringWithFormat:@"%@: unsupported file type", rel];
        if (!err) err = applyEntryMetadata(stg, e);
        if (!err && rename(stgFS, dstFS) != 0) err = pathErr("", dst);
        if (err) unlink(stgFS);
    }
    if (!err && tar && status != ARCHIVE_EOF) err = icli_archive_err(tar, "invalid data member");
    if (tar) archive_read_free(tar); free(source); if (ar) archive_read_free(ar);
    return err ? icli_json(@{@"error": err, @"installed": installed}) : icli_json(@{@"installed": installed, @"kept": kept});
}
char *icli_deb_read_json(const char *path, const char *destination) { return icli_archive_with_utf8_names(^{ return readDeb(path, destination); }); }
char *icli_deb_unpack_json(const char *p, const char *pfx, const char **skip, int n) { return icli_archive_with_utf8_names(^{ return unpackDeb(p, pfx, skip, n); }); }
char *icli_tar_entry_text(const char *path, const char *entry_name) {
    return icli_archive_with_utf8_names(^{
        struct archive *r = icli_archive_open(path, archive_read_support_format_tar, true, "", NULL, NULL);
        if (!r) return (char *)NULL;
        char *text = NULL;
        NSString *want = icli_str(entry_name), *err = nil;
        for (struct archive_entry *e; archive_read_next_header(r, &e) == ARCHIVE_OK; ) {
            NSString *name = entryName(archive_entry_pathname(e)).stringByStandardizingPath;
            if ([name hasPrefix:@"./"]) name = [name substringFromIndex:2];
            if (!name || ![name isEqualToString:want] || archive_entry_size(e) > 65536) continue;
            NSData *body = readMember(r, e, &err);
            if (body) text = strndup(body.bytes, body.length);
            break;
        }
        archive_read_free(r); return text;
    });
}
