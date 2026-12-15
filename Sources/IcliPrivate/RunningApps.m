#import "IcliPrivate.h"
#import "IcliJSON.h"
#import <errno.h>
#import <sys/sysctl.h>

extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize); // libSystem; no libproc.h in SDK
static bool callBool(id obj, SEL sel) { return [obj respondsToSelector:sel] && ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel); }

char *icli_runningboard_apps_json(void) {
    @autoreleasepool {
        void *fw = icli_priv_framework("RunningBoardServices");
        Class idCls = NSClassFromString(@"RBSProcessIdentifier"), hCls = NSClassFromString(@"RBSProcessHandle");
        SEL idSel = NSSelectorFromString(@"identifierWithPid:"), hSel = NSSelectorFromString(@"handleForIdentifier:error:");
        if (!fw || ![idCls respondsToSelector:idSel] || ![hCls respondsToSelector:hSel])
            return icli_err_json(@"RunningBoard process handles unavailable");
        int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL}; size_t len = 0;
        if (sysctl(mib, 3, NULL, &len, NULL, 0) != 0) return icli_err_json(@(strerror(errno)));
        struct kinfo_proc *procs = calloc(1, len += 64 * sizeof(struct kinfo_proc));
        if (!procs || sysctl(mib, 3, procs, &len, NULL, 0) != 0) {
            int err = errno; BOOL allocOk = procs != NULL; free(procs);
            return icli_err_json(allocOk ? @(strerror(err)) : @"process allocation failed");
        }
        NSMutableArray *apps = NSMutableArray.new;
        SEL isAppSel = NSSelectorFromString(@"isApplication");
        for (size_t i = 0; i < len / sizeof(struct kinfo_proc); i++) {
            pid_t pid = procs[i].kp_proc.p_pid;
            char path[4096] = {0};
            if (pid <= 0) continue;
            // Upgraded running apps lose their path (dpkg replacement); fall back to RunningBoard identity.
            bool pathless = proc_pidpath(pid, path, sizeof(path)) <= 0;
            char *app = pathless ? NULL : strstr(path, ".app/");
            if (!pathless && (!app || strchr(app + 5, '/'))) continue; // exclude nested helpers/extensions
            @try {
                id ident = ((id (*)(id, SEL, int))objc_msgSend)(idCls, idSel, pid);
                id handle = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(hCls, hSel, ident, NULL);
                if (!callBool([handle valueForKey:@"currentState"], @selector(isRunning))) continue;
                id identity = [handle valueForKey:@"identity"];
                if (pathless && !callBool(identity, isAppSel)) continue;
                NSString *bundleID = [identity valueForKey:@"embeddedApplicationIdentifier"];
                if ([bundleID isKindOfClass:NSString.class] && bundleID.length)
                    [apps addObject:@{@"bundle_id": bundleID, @"pid": @(pid), @"executable": @(path)}];
            } @catch (NSException *ignored) { (void)ignored; }
        }
        free(procs); return icli_json_or_empty(@{@"apps": apps});
    }
}
