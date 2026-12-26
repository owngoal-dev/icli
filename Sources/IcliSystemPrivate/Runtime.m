#import "IcliSystemPrivate.h"
#import "ProcessList.h"
#import "SystemJSON.h"
#import <CommonCrypto/CommonDigest.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <mach-o/dyld.h>
#import <mach/mach_time.h>
#import <os/lock.h>
#import <sys/mount.h>
#import <sys/resource.h>
#import <sys/sysctl.h>
#import <unistd.h>

extern int proc_listpids(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize);
extern int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int buffersize);
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

int icli_list_pids(pid_t **pids_out, size_t *count_out) {
    return icli_list_pids_with(proc_listpids, pids_out, count_out);
}

bool icli_process_is_live(pid_t pid) {
    return icli_process_is_live_with(proc_pidinfo, pid);
}

static os_unfair_lock bootstrapLock = OS_UNFAIR_LOCK_INIT;
static NSString *bootstrapPrefix, *rootfsPrefix, *bootstrapSource;
static char *(*convertJB)(const char *, char *), *(*convertRoot)(const char *, char *);
static const char *const roothideParent = "/private/var/containers/Bundle/Application";
static struct timespec roothideParentSeen;

static void setRootLocked(NSString *jb, NSString *rootfs, NSString *src) {
    while (jb.length > 1 && [jb hasSuffix:@"/"]) jb = [jb substringToIndex:jb.length - 1];
    bootstrapPrefix = jb; rootfsPrefix = rootfs; bootstrapSource = src;
}

// Resolve bootstrap APIs at runtime so one Mach-O works across rootful/rootless/roothide; caller holds bootstrapLock.
static void resolveBootstrapLocked(void) {
    if (bootstrapPrefix) return;
    for (NSString *p in @[@"@executable_path/../lib/libroot.dylib", @"@executable_path/.jbroot/usr/lib/libroot.dylib",
                          @"/var/jb/usr/lib/libroot.dylib", @"/usr/lib/libroot.dylib"]) {
        void *h = dlopen(p.UTF8String, RTLD_NOW | RTLD_LOCAL);
        if (!h) continue;
        const char *(*getJB)(void) = dlsym(h, "libroot_get_jbroot_prefix"), *(*getRoot)(void) = dlsym(h, "libroot_get_root_prefix");
        const char *prefix = getJB ? getJB() : NULL;
        if (!prefix) { dlclose(h); continue; }
        const char *root = getRoot ? getRoot() : NULL;
        setRootLocked(prefix[0] ? @(prefix) : @"/", root && root[0] ? @(root) : @"/", @"libroot");
        convertJB = dlsym(h, "libroot_jbrootpath");
        convertRoot = dlsym(h, "libroot_rootfspath");
        return; // Keep loaded for conversion functions.
    }
    for (NSString *p in @[@"@executable_path/.jbroot/usr/lib/libroothide.dylib", @"@executable_path/../lib/libroothide.dylib"]) {
        void *h = dlopen(p.UTF8String, RTLD_NOW | RTLD_LOCAL);
        if (!h) continue;
        const char *(*getJB)(const char *) = dlsym(h, "jbroot"), *prefix = getJB ? getJB("/") : NULL;
        if (prefix && prefix[0] == '/') setRootLocked(@(prefix), @"/rootfs", @"libroothide");
        dlclose(h);
        if (bootstrapPrefix) return;
    }
    char exe[PATH_MAX], resolved[PATH_MAX];
    uint32_t sz = sizeof(exe);
    if (_NSGetExecutablePath(exe, &sz) == 0 &&
        realpath([[@(exe) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@".jbroot"].fileSystemRepresentation, resolved)) {
        setRootLocked(@(resolved), @"/rootfs", @"executable .jbroot");
        return;
    }
    void *hook = dlopen("systemhook.dylib", RTLD_NOLOAD);
    if (hook) {
        const char *(*getJB)(void) = dlsym(hook, "get_jbroot"), *prefix = getJB ? getJB() : NULL;
        BOOL isDir = NO;
        if (prefix && prefix[0] == '/' && strcmp(prefix, "/") != 0 &&
            [NSFileManager.defaultManager fileExistsAtPath:@(prefix) isDirectory:&isDir] && isDir)
            setRootLocked(@(prefix), @"/rootfs", @"systemhook");
        dlclose(hook);
        if (bootstrapPrefix) return;
    }
    roothideParentSeen = icli_folder_changed(roothideParent);
    if (access("/var/jb", F_OK) != 0) {
        char *root = icli_roothide_root_in(roothideParent);
        if (root) { setRootLocked(@(root), @"/rootfs", @"filesystem .jbroot"); free(root); return; }
    }
    setRootLocked(access("/var/jb", F_OK) == 0 ? @"/var/jb" : @"/", @"/", @"filesystem fallback");
}

static NSString *bootstrapLayoutLocked(void) {
    if ([rootfsPrefix isEqual:@"/rootfs"] || [bootstrapPrefix containsString:@".jbroot-"]) return @"roothide";
    if (![bootstrapPrefix isEqual:@"/"]) return @"rootless";
    struct statfs mnt;
    return statfs("/", &mnt) == 0 && !(mnt.f_flags & MNT_RDONLY) ? @"rootful" : nil;
}

// The disk had no bootstrap, which counts as rootful on a writable /, and since then /var/jb came or the folder of RootHide's root changed.
static BOOL isOvertakenLocked(void) {
    if (![bootstrapPrefix isEqual:@"/"] || ![bootstrapSource isEqual:@"filesystem fallback"]) return NO;
    struct timespec now = icli_folder_changed(roothideParent);
    return access("/var/jb", F_OK) == 0 || now.tv_sec != roothideParentSeen.tv_sec || now.tv_nsec != roothideParentSeen.tv_nsec;
}

bool icli_bootstrap_is_overtaken(void) {
    os_unfair_lock_lock(&bootstrapLock);
    BOOL isOvertaken = isOvertakenLocked();
    os_unfair_lock_unlock(&bootstrapLock);
    return isOvertaken;
}

char *icli_bootstrap_json(void) {
    os_unfair_lock_lock(&bootstrapLock);
    // Re-probe if the prior lookup found none, the directory disappeared, or one may have come since.
    if (bootstrapPrefix && (isOvertakenLocked() || !bootstrapLayoutLocked() || access(bootstrapPrefix.fileSystemRepresentation, F_OK) != 0)) {
        setRootLocked(nil, nil, nil);
        convertJB = convertRoot = NULL;
    }
    resolveBootstrapLocked();
    NSString *layout = bootstrapLayoutLocked();
    NSDictionary *info = @{@"jbroot": layout ? bootstrapPrefix : NSNull.null, @"rootfs": rootfsPrefix,
                           @"layout": layout ?: NSNull.null, @"source": bootstrapSource};
    os_unfair_lock_unlock(&bootstrapLock);
    return icli_system_json(info);
}

static char *convertPath(const char *path, bool toRootfs) {
    if (!path || path[0] != '/') return path ? strdup(path) : NULL;
    os_unfair_lock_lock(&bootstrapLock);
    resolveBootstrapLocked();
    char *(*fn)(const char *, char *) = toRootfs ? convertRoot : convertJB;
    NSString *jb = bootstrapPrefix, *rootfs = rootfsPrefix;
    os_unfair_lock_unlock(&bootstrapLock);
    if (fn) return fn(path, NULL);
    NSString *input = @(path), *base = toRootfs ? rootfs : jb;
    if (!input) return strdup(path);
    if (toRootfs && ![jb isEqual:@"/"] && [input hasPrefix:[jb stringByAppendingString:@"/"]])
        return strdup([input substringFromIndex:jb.length].UTF8String);
    if ([base isEqual:@"/"] || (!toRootfs && [input isEqual:jb]) || [input hasPrefix:[base stringByAppendingString:@"/"]])
        return strdup(path);
    return strdup([base stringByAppendingPathComponent:input].fileSystemRepresentation);
}
char *icli_jbroot_path(const char *path) { return convertPath(path, false); }
char *icli_rootfs_path(const char *path) { return convertPath(path, true); }

// CPU time and memory of a process this one may inspect; empty for any other.
static NSDictionary *processUsage(pid_t pid) {
    static int (*usageOf)(int, int, rusage_info_t *); static mach_timebase_info_data_t timebase; static dispatch_once_t once;
    dispatch_once(&once, ^{ usageOf = dlsym(RTLD_DEFAULT, "proc_pid_rusage"); mach_timebase_info(&timebase); });
    struct rusage_info_v4 usage = {0};
    if (!usageOf || !timebase.denom || usageOf(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) return @{};
    double tick = (double)timebase.numer / timebase.denom / 1e9;
    uint64_t now = mach_absolute_time(), start = usage.ri_proc_start_abstime;
    return @{@"cpu_seconds": @((double)(usage.ri_user_time + usage.ri_system_time) * tick), @"age_seconds": @(now > start ? (double)(now - start) * tick : 0),
             @"footprint_bytes": @(usage.ri_phys_footprint), @"resident_bytes": @(usage.ri_resident_size)};
}
char *icli_processes_json(void) {
    pid_t *pids = NULL;
    size_t count = 0;
    int err = icli_list_pids(&pids, &count);
    if (err != 0) return icli_system_json(@{@"error": @(strerror(err))});
    NSMutableArray *rows = [NSMutableArray array];
    for (size_t i = 0; i < count; i++) {
        pid_t pid = pids[i];
        struct icli_proc_bsdinfo bsd = {0};
        if (proc_pidinfo(pid, ICLI_PROC_PIDTBSDINFO, 0, &bsd, (int)sizeof(bsd)) != (int)sizeof(bsd)) continue;
        char path[4096] = {0};
        proc_pidpath(pid, path, sizeof(path));
        size_t nameLen = 0;
        const char *name = icli_proc_bsdinfo_name(&bsd, &nameLen);
        NSMutableDictionary *row = [@{@"pid": @((pid_t)bsd.pbi_pid), @"name": icli_system_string(name, nameLen),
                                      @"executable": icli_system_string(path, sizeof(path)),
                                      @"ppid": @((pid_t)bsd.pbi_ppid), @"uid": @(bsd.pbi_uid)} mutableCopy];
        [row addEntriesFromDictionary:processUsage(pid)];
        [rows addObject:row];
    }
    free(pids);
    return icli_system_json(@{@"processes": rows});
}

char *icli_boot_info_json(void) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    struct timeval boot = {0};
    char session[64] = {0};
    size_t sz = sizeof(boot);
    if (sysctlbyname("kern.boottime", &boot, &sz, NULL, 0) == 0) {
        info[@"boot_time"] = @((double)boot.tv_sec + boot.tv_usec / 1e6);
        info[@"uptime_seconds"] = @(NSProcessInfo.processInfo.systemUptime);
    }
    sz = sizeof(session) - 1;
    if (sysctlbyname("kern.bootsessionuuid", session, &sz, NULL, 0) == 0)
        info[@"boot_session_uuid"] = icli_system_string(session, sizeof(session));
    return icli_system_json(info);
}

// Stream in 1 MiB chunks: CC_MD5 takes a 32-bit length (dpkg md5sums requires MD5).
char *icli_file_md5(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NULL;
    void *buf = malloc(1 << 20);
    if (!buf) { close(fd); return NULL; }
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
    ssize_t n;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5_CTX ctx;
    CC_MD5_Init(&ctx);
    while ((n = read(fd, buf, 1 << 20)) != 0) {
        if (n < 0) { if (errno == EINTR) continue; break; }
        CC_MD5_Update(&ctx, buf, (CC_LONG)n);
    }
    CC_MD5_Final(digest, &ctx);
#pragma clang diagnostic pop
    free(buf); close(fd);
    if (n < 0) return NULL;
    char hex[CC_MD5_DIGEST_LENGTH * 2 + 1];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) snprintf(hex + i * 2, 3, "%02x", digest[i]);
    return strdup(hex);
}
