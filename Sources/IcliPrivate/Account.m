#import "IcliPrivate.h"
#import "IcliJSON.h"
#import "SHA512Crypt.h"
#include <db.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *tempPath(NSString *p) { return [p stringByAppendingFormat:@".icli-%@", NSUUID.UUID.UUIDString]; }
static NSString *writeStagedFile(NSString *tmp, NSData *data, struct stat *orig) {
    int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, orig->st_mode & 07777);
    if (fd < 0) return @(strerror(errno));
    NSString *err = write(fd, data.bytes, data.length) != (ssize_t)data.length
        || fchown(fd, orig->st_uid, orig->st_gid) != 0 || fsync(fd) != 0 ? @(strerror(errno)) : nil;
    close(fd); if (err) unlink(tmp.fileSystemRepresentation); return err;
}
static NSString *commitTemp(NSString *tmp, NSString *dst, NSString *err) {
    if (!err && rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) err = @(strerror(errno));
    if (err) unlink(tmp.fileSystemRepresentation); return err;
}
static NSString *updateHashDatabase(NSString *path, NSString *user, NSString *hash, NSUInteger *updated) {
    struct stat orig;
    if (stat(path.fileSystemRepresentation, &orig) != 0) return @(strerror(errno));
    NSData *contents = [NSData dataWithContentsOfFile:path];
    if (!contents) return @"database unreadable";
    NSString *tmp = tempPath(path), *err = writeStagedFile(tmp, contents, &orig);
    if (err) return err;
    DB *db = dbopen(tmp.fileSystemRepresentation, O_RDWR, 0, DB_HASH, NULL);
    if (!db) { unlink(tmp.fileSystemRepresentation); return [@"dbopen: " stringByAppendingString:@(strerror(errno))]; }
    NSMutableArray *keys = NSMutableArray.new, *vals = NSMutableArray.new;
    DBT key, val;
    const char *name = user.UTF8String, *hashStr = hash.UTF8String;
    size_t nameLen = strlen(name), hashLen = strlen(hashStr);
    for (int flag = R_FIRST; db->seq(db, &key, &val, flag) == 0; flag = R_NEXT) {
        const unsigned char *b = val.data;
        // pwd_mkdb keys start with '1'+name, '2'+recno, or '3'+uid.
        unsigned char kind = key.size ? ((unsigned char *)key.data)[0] : 0;
        if (kind < '1' || kind > '3' || val.size <= nameLen + 1 || memcmp(b, name, nameLen) != 0 || b[nameLen] != 0) continue;
        const unsigned char *pwEnd = memchr(b + nameLen + 1, 0, val.size - nameLen - 1);
        if (!pwEnd) continue;
        NSMutableData *rec = [NSMutableData dataWithBytes:b length:nameLen + 1];
        [rec appendBytes:hashStr length:hashLen]; [rec appendBytes:pwEnd length:val.size - (size_t)(pwEnd - b)];
        [keys addObject:[NSData dataWithBytes:key.data length:key.size]]; [vals addObject:rec];
    }
    for (NSUInteger i = 0; i < keys.count && !err; i++) {
        DBT k = {(void *)[keys[i] bytes], [keys[i] length]}, v = {(void *)[vals[i] bytes], [vals[i] length]};
        if (db->put(db, &k, &v, 0) != 0) err = @(strerror(errno));
    }
    if (!err && db->sync(db, 0) != 0) err = @(strerror(errno));
    if (db->close(db) != 0 && !err) err = @(strerror(errno));
    if (!err && !keys.count) err = @"user has no database record";
    *updated = keys.count; return commitTemp(tmp, path, err);
}

char *icli_account_set_password_json(const char *etc_directory, const char *user, const char *password) {
    if (!etc_directory || !user || !password || !*user) return icli_err_json(@"invalid account arguments");
    NSString *etc = @(etc_directory), *u = @(user);
    NSString *masterPath = [etc stringByAppendingPathComponent:@"master.passwd"], *dbPath = [etc stringByAppendingPathComponent:@"spwd.db"];
    struct stat orig;
    if (stat(masterPath.fileSystemRepresentation, &orig) != 0)
        return icli_err_json([@"master.passwd: " stringByAppendingString:@(strerror(errno))]);
    NSString *text = [NSString stringWithContentsOfFile:masterPath encoding:NSUTF8StringEncoding error:nil];
    if (!text) return icli_err_json(@"master.passwd unreadable (root required)");
    NSString *salt = icli_sha512_crypt_salt(); char *hashed = salt ? icli_sha512_crypt(password, salt.UTF8String) : NULL;
    if (!hashed) return icli_err_json(@"password hashing failed");
    NSString *hash = @(hashed), *prefix = [u stringByAppendingString:@":"]; free(hashed);
    NSMutableArray *lines = [[text componentsSeparatedByString:@"\n"] mutableCopy];
    NSUInteger matches = 0, updated = 0;
    for (NSUInteger i = 0; i < lines.count; i++) {
        if (![lines[i] hasPrefix:prefix]) continue;
        NSMutableArray *fields = [[lines[i] componentsSeparatedByString:@":"] mutableCopy];
        if (fields.count < 10) return icli_err_json(@"master.passwd entry is malformed");
        fields[1] = hash; lines[i] = [fields componentsJoinedByString:@":"]; matches++;
    }
    if (!matches) return icli_err_json([NSString stringWithFormat:@"user not found in master.passwd: %s", user]);
    NSString *err = updateHashDatabase(dbPath, u, hash, &updated);
    if (err) return icli_err_json([@"spwd.db: " stringByAppendingString:err]);
    NSString *tmp = tempPath(masterPath);
    err = commitTemp(tmp, masterPath, writeStagedFile(tmp, [[lines componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding], &orig));
    if (err) return icli_json(@{@"error": [@"master.passwd: " stringByAppendingString:err], @"spwd_db_updated": @YES});
    return icli_json(@{@"user": u, @"scheme": @"sha512crypt", @"salt": salt,
        @"master_passwd_entries": @(matches), @"spwd_db_records": @(updated), @"files": @[masterPath, dbPath]});
}
