#import "IcliSystemPrivate.h"
#import "SystemJSON.h"
#import "ForegroundUID.h"
#import <dlfcn.h>
#import <errno.h>
#import <mach/mach.h>
#import <xpc/xpc.h>

// Selects libxpc's launchctl client init path, matching /bin/launchctl.
__attribute__((used, section("__TEXT,__launchctl"))) static const uint8_t launchctlImageMarker = 1;

enum {
    RKickstart = 702, RPrintService = 708, RLoad = 800, RUnload = 801, REnable = 808, RDisable = 809,
    RKill = 812, RStart = 813, RStop = 814, RList = 815, RRemove = 816, RSetEnv = 819, RGetEnv = 820, RPrint = 828,
    DomainSystem = 1, DomainUser = 2, DomainCaller = 7, LaunchdNoSuchService = 113, LaunchdWrongSession = 134,
};
static const vm_size_t kShmemSize = 0x100000;

struct _os_alloc_once_s { long once; void *ptr; };
extern struct _os_alloc_once_s _os_alloc_once_table[];
struct xpc_global_data { uint64_t a, xpc_flags; mach_port_t task_bootstrap_port; xpc_object_t xpc_bootstrap_pipe; };
// Reply is returned retained; __strong avoids an extra ARC retain that leaks job listening sockets.
extern int _xpc_pipe_interface_routine(xpc_object_t pipe, uint64_t routine, xpc_object_t msg, xpc_object_t __strong *reply, uint64_t flags);
extern const char *xpc_strerror(int error);

typedef struct { uint64_t type, handle; NSString *__unsafe_unretained name; } Domain;

const char *icli_launchd_strerror(int error) { return xpc_strerror(error); }

static id fromXPC(xpc_object_t v) {
    xpc_type_t t = xpc_get_type(v);
    if (t == XPC_TYPE_STRING) return icli_system_string(xpc_string_get_string_ptr(v), xpc_string_get_length(v));
    if (t == XPC_TYPE_INT64) return @(xpc_int64_get_value(v));
    if (t == XPC_TYPE_UINT64) return @(xpc_uint64_get_value(v));
    if (t == XPC_TYPE_DOUBLE) return icli_system_double(xpc_double_get_value(v));
    if (t == XPC_TYPE_BOOL) return @(xpc_bool_get_value(v));
    if (t == XPC_TYPE_ARRAY) {
        NSMutableArray *a = [NSMutableArray array];
        xpc_array_apply(v, ^bool(size_t i, xpc_object_t x) { (void)i; [a addObject:fromXPC(x)]; return true; });
        return a;
    }
    if (t == XPC_TYPE_DICTIONARY) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        xpc_dictionary_apply(v, ^bool(const char *k, xpc_object_t x) { d[icli_system_string(k, SIZE_MAX)] = fromXPC(x); return true; });
        return d;
    }
    return [NSString stringWithFormat:@"<%s>", xpc_type_get_name(t)];
}

// iOS 16+ symbol; resolve from libxpc and guard via icli_foreground_uid (tvOS traps when user sessions are off).
static bool foregroundUID(uint64_t *uid) {
    static icli_foreground_uid_lookup lookup;
    static icli_user_sessions_enabled enabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *xpc = dlopen("/usr/lib/system/libxpc.dylib", RTLD_LAZY | RTLD_NOLOAD);
        if (!xpc) return;
        lookup = dlsym(xpc, "xpc_user_sessions_get_foreground_uid");
        enabled = dlsym(xpc, "xpc_user_sessions_enabled");
    });
    return icli_foreground_uid(lookup, enabled, uid);
}

static int serviceDomains(Domain d[2], bool userFirst) {
    uint64_t uid = 0;
    if (!foregroundUID(&uid)) { d[0] = (Domain){DomainSystem, 0, @"system"}; return 1; }
    d[!userFirst] = (Domain){DomainUser, uid, @"user"};
    d[userFirst] = (Domain){DomainSystem, 0, @"system"};
    return 2;
}

static xpc_object_t xpcDict(const char *name) {
    xpc_object_t m = xpc_dictionary_create(NULL, NULL, 0);
    if (name) xpc_dictionary_set_string(m, "name", name);
    return m;
}

static int launchdRoutine(uint64_t routine, uint64_t domain, uint64_t handle, xpc_object_t msg, xpc_object_t *reply) {
    struct xpc_global_data *g = _os_alloc_once_table[1].ptr;
    if (!g || !g->xpc_bootstrap_pipe) return ENXIO;
    xpc_dictionary_set_uint64(msg, "type", domain);
    xpc_dictionary_set_uint64(msg, "handle", handle);
    xpc_object_t resp = NULL;
    int st = _xpc_pipe_interface_routine(g->xpc_bootstrap_pipe, routine, msg, &resp, 0);
    if (st == 0 && resp) st = (int)xpc_dictionary_get_int64(resp, "error");
    if (reply) *reply = resp;
    return st;
}

// A remove answers ESRCH for a service the domain does not have. To other requests that can mean a service without a process.
static bool isMissing(uint64_t routine, int status) { return status == LaunchdNoSuchService || (routine == RRemove && status == ESRCH); }

static int serviceCall(uint64_t routine, xpc_object_t msg, xpc_object_t (^make)(void), NSString **domain, xpc_object_t *reply) {
    Domain d[2];
    int n = serviceDomains(d, true), st = LaunchdNoSuchService;
    for (int i = 0; i < n && isMissing(routine, st); i++) {
        st = launchdRoutine(routine, d[i].type, d[i].handle, make ? make() : msg, reply);
        *domain = d[i].name;
    }
    return st;
}

static int shmemCall(uint64_t routine, const char *label, NSString **domain, NSString **text) {
    vm_address_t addr = 0;
    if (vm_allocate(mach_task_self(), &addr, kShmemSize, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) return -1;
    bool perService = domain != NULL;
    xpc_object_t reply = NULL;
    xpc_object_t (^build)(void) = ^{
        if (perService) memset((void *)addr, 0, kShmemSize);
        xpc_object_t m = xpcDict(label);
        xpc_dictionary_set_value(m, "shmem", xpc_shmem_create((void *)addr, kShmemSize));
        if (!perService) xpc_dictionary_set_bool(m, "disabled", true);
        return m;
    };
    int st = perService ? serviceCall(routine, NULL, build, domain, &reply) : launchdRoutine(routine, DomainSystem, 0, build(), &reply);
    uint64_t n = st == 0 && reply ? xpc_dictionary_get_uint64(reply, "bytes-written") : 0;
    *text = [[NSString alloc] initWithBytes:(void *)addr length:MIN(n, kShmemSize) encoding:NSUTF8StringEncoding] ?: @"";
    vm_deallocate(mach_task_self(), addr, kShmemSize);
    return st;
}

static NSMutableDictionary *statusDict(int st, NSDictionary *extra) {
    NSMutableDictionary *d = [@{@"status": @(st), @"message": @(xpc_strerror(st))} mutableCopy];
    if (extra) [d addEntriesFromDictionary:extra];
    return d;
}
static char *statusJSON(int st, NSDictionary *extra) { return icli_system_json(statusDict(st, extra)); }

static NSDictionary *errorsFromReply(xpc_object_t reply) {
    NSMutableDictionary *errs = [NSMutableDictionary dictionary];
    xpc_object_t tbl = reply ? xpc_dictionary_get_value(reply, "errors") : NULL;
    if (tbl && xpc_get_type(tbl) == XPC_TYPE_DICTIONARY) {
        xpc_dictionary_apply(tbl, ^bool(const char *k, xpc_object_t v) {
            if (xpc_get_type(v) == XPC_TYPE_INT64) {
                int c = (int)xpc_int64_get_value(v);
                errs[icli_system_string(k, SIZE_MAX)] = @{@"code": @(c), @"message": icli_system_string(xpc_strerror(c), SIZE_MAX)};
            }
            return true;
        });
    }
    return errs;
}

static NSMutableDictionary *batchCall(uint64_t routine, Domain domain, const char *key, const char **items, int count, void (^cfg)(xpc_object_t)) {
    xpc_object_t m = xpcDict(NULL), a = xpc_array_create(NULL, 0), reply = NULL;
    for (int i = 0; i < count; i++) xpc_array_set_string(a, XPC_ARRAY_APPEND, items[i]);
    xpc_dictionary_set_value(m, key, a);
    if (cfg) cfg(m);
    int st = launchdRoutine(routine, domain.type, domain.handle, m, &reply);
    return statusDict(st, @{@"errors": errorsFromReply(reply)});
}

static NSMutableDictionary *loadCall(Domain domain, const char **paths, int count, bool load, bool override) {
    return batchCall(load ? RLoad : RUnload, domain, "paths", paths, count, ^(xpc_object_t m) {
        xpc_dictionary_set_bool(m, "legacy-load", true);
        xpc_dictionary_set_bool(m, load ? "enable" : "disable", override);
        // Omit no-einprogress on unload: if launchd cannot terminate the job (e.g. ENOTSUP on iDroid),
        // it transitions the job to languishing and never replies. Callers wait and escalate in Services.swift.
    });
}
char *icli_launchd_load_json(const char **paths, int count, bool load, bool override) {
    return icli_system_json(loadCall((Domain){DomainCaller, 0, nil}, paths, count, load, override));
}
char *icli_launchd_load_elsewhere_json(const char *path, bool load, bool override) {
    Domain d[2];
    NSMutableDictionary *res = nil;
    for (int i = 0, n = serviceDomains(d, true); i < n; i++) {
        res = loadCall(d[i], &path, 1, load, override);
        NSDictionary *error = [res[@"errors"] allValues].firstObject;
        if ([error[@"code"] intValue] != (load ? LaunchdWrongSession : LaunchdNoSuchService)) break;
    }
    return icli_system_json(res);
}
char *icli_launchd_enable_json(const char *label, bool enable) {
    return icli_system_json(batchCall(enable ? REnable : RDisable, (Domain){DomainSystem, 0, nil}, "names", &label, 1, nil));
}

static char *domainListJSON(const char *label) {
    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    Domain d[2];
    const char *field = label ? "service" : "services";
    for (int i = 0, n = serviceDomains(d, false); i < n; i++) {
        xpc_object_t reply = NULL;
        int st = launchdRoutine(RList, d[i].type, d[i].handle, xpcDict(label), &reply);
        xpc_object_t v = st == 0 && reply ? xpc_dictionary_get_value(reply, field) : NULL;
        res[d[i].name] = statusDict(st, v && xpc_get_type(v) == XPC_TYPE_DICTIONARY ? @{@(field): fromXPC(v)} : nil);
    }
    return icli_system_json(res);
}
char *icli_launchd_service_json(const char *label) { return domainListJSON(label); }
char *icli_launchd_services_json(void) { return domainListJSON(NULL); }

char *icli_launchd_disabled_json(void) {
    NSString *text = nil;
    int st = shmemCall(RPrint, NULL, NULL, &text);
    if (st < 0) return icli_system_json(@{@"status": @(ENOMEM)});
    NSMutableDictionary *overrides = [NSMutableDictionary dictionary];
    NSCharacterSet *trim = [NSCharacterSet characterSetWithCharactersInString:@"\t \""];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSArray *parts = [line componentsSeparatedByString:@"\" => "];
        if (parts.count != 2) continue;
        NSString *s = [parts[1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        // iOS 16+ uses disabled/enabled; iOS 15 used true/false.
        overrides[[parts[0] stringByTrimmingCharactersInSet:trim]] = @([s isEqualToString:@"disabled"] || [s isEqualToString:@"true"]);
    }
    return statusJSON(st, @{@"disabled": overrides});
}

static char *serviceActionJSON(uint64_t routine, xpc_object_t msg) {
    NSString *domain = nil;
    int st = serviceCall(routine, msg, nil, &domain, NULL);
    return statusJSON(st, @{@"domain": domain});
}
char *icli_launchd_start_json(const char *label) { return serviceActionJSON(RStart, xpcDict(label)); }
char *icli_launchd_stop_json(const char *label) { return serviceActionJSON(RStop, xpcDict(label)); }
char *icli_launchd_remove_json(const char *label) { return serviceActionJSON(RRemove, xpcDict(label)); }
int icli_launchd_stop(const char *label) { return launchdRoutine(RStop, DomainSystem, 0, xpcDict(label), NULL); }

char *icli_launchd_kickstart_json(const char *label, bool kill) {
    xpc_object_t m = xpcDict(label), reply = NULL;
    if (kill) xpc_dictionary_set_bool(m, "kill", true);
    NSString *domain = nil;
    int st = serviceCall(RKickstart, m, nil, &domain, &reply);
    int64_t pid = (st == 0 || st == EALREADY) && reply ? xpc_dictionary_get_int64(reply, "pid") : 0;
    return statusJSON(st, @{@"domain": domain, @"pid": @(pid)});
}

char *icli_launchd_kill_json(const char *label, int signal) {
    xpc_object_t m = xpcDict(label);
    xpc_dictionary_set_int64(m, "signal", signal);
    return serviceActionJSON(RKill, m);
}

char *icli_launchd_print_json(const char *label) {
    NSString *domain = nil, *text = nil;
    int st = shmemCall(RPrintService, label, &domain, &text);
    return st < 0 ? statusJSON(ENOMEM, nil) : statusJSON(st, @{@"domain": domain, @"description": text});
}

char *icli_launchd_getenv_json(const char *key) {
    xpc_object_t m = xpcDict(NULL), reply = NULL;
    xpc_dictionary_set_string(m, "envvar", key);
    int st = launchdRoutine(RGetEnv, DomainCaller, 0, m, &reply);
    const char *v = st == 0 && reply ? xpc_dictionary_get_string(reply, "value") : NULL;
    return statusJSON(st, v ? @{@"exists": @YES, @"value": icli_system_string(v, SIZE_MAX)} : @{@"exists": @NO});
}

char *icli_launchd_setenv_json(const char *key, const char *value, bool unset) {
    xpc_object_t m = xpcDict(NULL), env = xpcDict(NULL);
    if (unset) xpc_dictionary_set_value(env, key, xpc_null_create());
    else xpc_dictionary_set_string(env, key, value);
    xpc_dictionary_set_value(m, "envvars", env);
    return statusJSON(launchdRoutine(RSetEnv, DomainCaller, 0, m, NULL), nil);
}
