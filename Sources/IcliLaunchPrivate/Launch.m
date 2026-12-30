#import "IcliLaunchPrivate.h"
#import "IcliSystemPrivate.h"
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <notify.h>
#import <objc/message.h>
#import <stdlib.h>
#import <string.h>

#define MSG(ret, ...) ((ret (*)(__VA_ARGS__))objc_msgSend)

@interface NSObject (IcliLaunchLS)
- (BOOL)openApplicationWithBundleID:(NSString *)bundleID;
@end
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);

#if TARGET_OS_TV
static NSString *const kShell = @"com.apple.PineBoard";
#else
static NSString *const kShell = @"com.apple.springboard";
static const char *const kShellPath = "/System/Library/CoreServices/SpringBoard.app/SpringBoard";
#endif

static mach_port_t (*pSBSServerPort)(void);
static kern_return_t (*pSBGetLock)(mach_port_t, BOOL *, BOOL *);
static NSString *(*pSBSCopyFrontmost)(void) NS_RETURNS_RETAINED; // Copy rule: returned retained.
static int (*pSBSLaunch)(NSString *, NSDictionary *, NSDictionary *, BOOL);
static NSString *(*pSBSLaunchError)(int);
static NSString *(*pRBSRoleName)(uint8_t);
static Class handleCls, idCls;
static SEL roleSel, idSel, handleSel, isAppSel, runningSel;

static void *privFW(const char *name) {
    return dlopen([NSString stringWithFormat:@"/System/Library/PrivateFrameworks/%s.framework/%s", name, name].UTF8String, RTLD_NOW);
}

static void launchInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sbs = privFW("SpringBoardServices");
        if (!sbs) return;
        pSBSServerPort = dlsym(sbs, "SBSSpringBoardServerPort");
        pSBGetLock = dlsym(sbs, "SBGetScreenLockStatus");
        pSBSCopyFrontmost = dlsym(sbs, "SBSCopyFrontmostApplicationDisplayIdentifier");
        pSBSLaunch = dlsym(sbs, "SBSLaunchApplicationWithIdentifierAndLaunchOptions");
        pSBSLaunchError = dlsym(sbs, "SBSApplicationLaunchingErrorString");
    });
}

// Kept separate from launchInit so icli_lock_status never loads RunningBoard.
static void runningBoardInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *fw = privFW("RunningBoardServices");
        if (fw) pRBSRoleName = dlsym(fw, "NSStringFromRBSRole");
        handleCls = NSClassFromString(@"RBSProcessHandle");
        idCls = NSClassFromString(@"RBSProcessIdentifier");
        roleSel = NSSelectorFromString(@"cpuRole");
        idSel = NSSelectorFromString(@"identifierWithPid:");
        handleSel = NSSelectorFromString(@"handleForIdentifier:error:");
        isAppSel = NSSelectorFromString(@"isApplication");
        runningSel = NSSelectorFromString(@"isRunning");
    });
}

static char *frontJSON(NSString *bid, BOOL verified, NSString *src, NSDictionary *why, NSNumber *pid) {
    NSMutableDictionary *v = [@{@"bundle_id": bid, @"verified": @(verified), @"source": src} mutableCopy];
    if (why) v[@"runningboard"] = why;
    if (pid.intValue > 1) v[@"running_pid"] = pid;
    NSData *d = [NSJSONSerialization dataWithJSONObject:v options:0 error:nil];
    return d ? strndup((const char *)d.bytes, d.length) : strdup("{}");
}

static bool notifyFlag(const char *name) {
    int token = 0;
    if (notify_register_check(name, &token) != NOTIFY_STATUS_OK) return false;
    uint64_t state = 0;
    notify_get_state(token, &state);
    notify_cancel(token);
    return state != 0;
}

// Combine notify state and SBGetScreenLockStatus: SBSGetScreenLockStatus reads unlocked on iOS 26.
IcliLockStatus icli_lock_status(void) {
    launchInit();
    IcliLockStatus st = {notifyFlag("com.apple.springboard.lockstate"), notifyFlag("com.apple.springboard.hasBlankedScreen"), false};
    if (pSBSServerPort && pSBGetLock) {
        BOOL locked = NO, passcode = NO;
        kern_return_t answer = pSBGetLock(pSBSServerPort(), &locked, &passcode);
        // Without an answer SpringBoard is still starting. It comes up locked and opens nothing before that,
        // while the notification still has the state that the last SpringBoard left, or none.
        st.starting = !TARGET_OS_TV && answer != KERN_SUCCESS;
        st.locked = st.locked || locked || st.starting;
        st.passcode_enabled = passcode;
    }
    return st;
}

#if TARGET_OS_TV
static BOOL frontBoardOpen(NSString *bundleID, NSString **reason) {
    privFW("FrontBoardServices");
    Class cls = NSClassFromString(@"FBSSystemService");
    SEL shared = NSSelectorFromString(@"sharedService"), open = NSSelectorFromString(@"openApplication:options:withResult:");
    id svc = [cls respondsToSelector:shared] ? MSG(id, id, SEL)(cls, shared) : nil;
    if (![svc respondsToSelector:open]) return NO;
    __block NSError *failure = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    MSG(void, id, SEL, id, id, id)(svc, open, bundleID, @{}, ^(NSError *err) { failure = err; dispatch_semaphore_signal(done); });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) != 0) {
        *reason = @"FrontBoard did not answer the open request";
        return NO;
    }
    if (failure) *reason = failure.localizedFailureReason ?: failure.localizedDescription;
    return failure == nil;
}
#endif

IcliLaunchResult icli_launch_app(const char *bundle_id, char **reason) {
    launchInit();
    if (reason) *reason = NULL;
    @autoreleasepool {
        NSString *bid = [NSString stringWithUTF8String:bundle_id];
        int refused = pSBSLaunch ? pSBSLaunch(bid, nil, nil, NO) : 0;
        if (pSBSLaunch && refused == 0) return IcliLaunchAccepted;
        id ws = icli_ls_workspace();
        if ([ws respondsToSelector:@selector(openApplicationWithBundleID:)] && [ws openApplicationWithBundleID:bid])
            return IcliLaunchAccepted;
#if TARGET_OS_TV
        NSString *refusal = nil;
        if (frontBoardOpen(bid, &refusal)) return IcliLaunchAccepted;
#else
        // 7 is "application not found": launchApp has checked that LaunchServices lists the app.
        NSString *refusal = refused == 7 ? @"SpringBoard does not know this app; register it again with `icli app register`"
            : refused && pSBSLaunchError ? pSBSLaunchError(refused) : nil;
#endif
        if (reason && refusal.length) *reason = strdup(refusal.UTF8String);
    }
    IcliLockStatus lock = icli_lock_status();
    return lock.locked || lock.screen_off ? IcliLaunchLocked : IcliLaunchRefused;
}

static BOOL hiddenApp(const char *path) {
    static NSMutableDictionary<NSString *, NSNumber *> *cache;
    const char *app = path ? strstr(path, ".app/") : NULL;
    NSString *bundle = app ? [[NSString alloc] initWithBytes:path length:(NSUInteger)(app + 4 - path) encoding:NSUTF8StringEncoding] : nil;
    if (!bundle) return NO;
    @synchronized(NSProcessInfo.class) {
        if (!cache) cache = [NSMutableDictionary dictionary];
        if (!cache[bundle]) {
            id tags = [NSDictionary dictionaryWithContentsOfFile:[bundle stringByAppendingPathComponent:@"Info.plist"]][@"SBAppTags"];
            cache[bundle] = @([tags isKindOfClass:NSArray.class] && [tags containsObject:@"hidden"]);
        }
        return cache[bundle].boolValue;
    }
}

static NSArray *sortedSet(NSSet *s) { return [s.allObjects sortedArrayUsingSelector:@selector(compare:)]; }

static NSString *runningBoardFocal(NSMutableDictionary *why, bool *shellRunning, NSMutableDictionary *running) {
    if (shellRunning) *shellRunning = false;
    runningBoardInit();
    if (![idCls respondsToSelector:idSel] || ![handleCls respondsToSelector:handleSel]) { why[@"reason"] = @"runningboard_unavailable"; return nil; }
    pid_t *pids = NULL;
    size_t count = 0;
    if (icli_list_pids(&pids, &count) != 0) {
        why[@"reason"] = @"process_list_failed"; return nil;
    }
    long candidates = 0, handles = 0, states = 0, pathlessCount = 0;
    NSString *handleErr = nil;
    NSMutableSet *focalIDs = [NSMutableSet set], *fgFocalIDs = [NSMutableSet set],
                 *hiddenFocal = [NSMutableSet set], *hostedFocal = [NSMutableSet set], *focalRole = [NSMutableSet set];
    bool tellsHosted = false;
    for (size_t i = 0; i < count; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        char path[4096] = {0};
        bool pathless = proc_pidpath(pid, path, sizeof(path)) <= 0; // Replaced-in-place app has no path.
#if !TARGET_OS_TV
        if (shellRunning && !pathless && strcmp(path, kShellPath) == 0 && icli_process_is_live(pid)) *shellRunning = true;
#endif
        char *app = pathless ? NULL : strstr(path, ".app/");
        if (!pathless && (!app || strchr(app + 5, '/') || strstr(path, "WidgetRenderer"))) continue;
        candidates++;
        pathlessCount += pathless;
        @autoreleasepool { @try { // Drain RunningBoard objects when polled on threads without a pool.
            NSError *err = nil;
            id handle = MSG(id, id, SEL, id, NSError **)(handleCls, handleSel, MSG(id, id, SEL, int)(idCls, idSel, pid), &err);
            if (!handle) { if (!handleErr) handleErr = err.description ?: @"no handle"; continue; }
            handles++;
            id identity = [handle valueForKey:@"identity"];
            if (pathless && !([identity respondsToSelector:isAppSel] && MSG(BOOL, id, SEL)(identity, isAppSel))) continue;
            NSString *bid = [identity valueForKey:@"embeddedApplicationIdentifier"];
            if (![bid isKindOfClass:NSString.class] || !bid.length || [bid containsString:@"WidgetRenderer"]) continue;
            id state = [handle valueForKey:@"currentState"];
            if (running && runningSel && [state respondsToSelector:runningSel] && MSG(BOOL, id, SEL)(state, runningSel)) {
                running[bid] = running[bid] ? @0 : @(pid);
            }
            if (state) states++;
            if (pRBSRoleName && [state respondsToSelector:roleSel] &&
                [pRBSRoleName(MSG(uint8_t, id, SEL)(state, roleSel)) isEqualToString:@"UserInteractiveFocal"])
                [focalRole addObject:bid];
            BOOL focal = NO, fgFocal = NO, hosted = NO;
            for (id a in [state valueForKey:@"assertions"]) {
                NSString *dom = [a valueForKey:@"domain"];
                if ([dom isKindOfClass:NSString.class] &&
                    ([dom containsString:@"Workspace-ForegroundFocal"] || [dom containsString:@"com.apple.frontboard:SuspendableRole-UIFocal"])) {
                    focal = YES;
                    fgFocal = fgFocal || [dom containsString:@"JetsamPriority-ForegroundFocal"];
                }
                hosted = hosted || ([dom isKindOfClass:NSString.class] && [dom containsString:@"AfterLife-Subordinate"]);
            }
            tellsHosted = tellsHosted || hosted;
            if (focal && !pathless && hiddenApp(path)) [hosted ? hostedFocal : hiddenFocal addObject:bid];
            else if (focal) { [focalIDs addObject:bid]; if (fgFocal) [fgFocalIDs addObject:bid]; }
        } @catch (NSException *) {} }
    }
    free(pids);
    NSUInteger hiddenInFront = 0;
#if TARGET_OS_TV
    [hiddenFocal unionSet:hostedFocal];
    if ([hiddenFocal containsObject:@"com.apple.IdleScreen"]) return @"com.apple.IdleScreen";
#endif
    if (focalIDs.count == 1) return focalIDs.anyObject;
    if (focalIDs.count > 1 && fgFocalIDs.count == 1) return fgFocalIDs.anyObject;
#if TARGET_OS_TV
    if (!focalIDs.count && hiddenFocal.count == 1) return hiddenFocal.anyObject; // HeadBoard/Setup/IdleScreen are tagged hidden.
#else
    // Tagged hidden are apps such as Setup and Diagnostics, and the view services that SpringBoard hosts, which hold the same assertion
    // on the Home Screen (the Dock's folder stack on iPad). FrontBoard marks the hosted ones as subordinate; where it marks no process, nothing tells them apart.
    if (tellsHosted) hiddenInFront = hiddenFocal.count;
    if (!focalIDs.count && hiddenInFront == 1) return hiddenFocal.anyObject;
    [hiddenFocal unionSet:hostedFocal];
#endif
    [focalRole minusSet:hiddenFocal];
    if (!focalIDs.count && focalRole.count == 1) return focalRole.anyObject;
    [why addEntriesFromDictionary:@{
        @"reason": focalIDs.count ? @"several_focal_apps" : focalRole.count ? @"several_focal_roles"
                 : !handles ? @"no_process_handles" : !states ? @"no_process_states"
                 : hiddenInFront ? @"several_hidden_apps" : @"no_focal_app",
        @"app_processes": @(candidates), @"pathless_processes": @(pathlessCount), @"handles": @(handles), @"states": @(states),
    }];
    if (handleErr) why[@"handle_error"] = handleErr;
    NSSet *anyFocal = focalIDs.count ? focalIDs : focalRole;
    if (anyFocal.count) why[@"focal"] = sortedSet(anyFocal);
    if (hiddenFocal.count) why[@"hidden_focal"] = sortedSet(hiddenFocal);
    return nil;
}

char *icli_frontmost_app_json(void) {
    launchInit();
    NSMutableDictionary *why = [NSMutableDictionary dictionary];
    bool shellRunning = false;
    NSMutableDictionary *running = [NSMutableDictionary dictionary];
    NSString *bid = runningBoardFocal(why, &shellRunning, running);
    if (bid.length) return frontJSON(bid, YES, @"runningboard", nil, running[bid]);
#if !TARGET_OS_TV
    // All candidate handles readable and none focal => Home/Lock Screen (SpringBoard); stay unverified if shell absent or any handle failed.
    if (shellRunning && !why[@"handle_error"] && [why[@"reason"] isEqualToString:@"no_focal_app"])
        return frontJSON(kShell, YES, @"runningboard", nil, nil);
#else
    (void)shellRunning;
#endif
    if (pSBSCopyFrontmost) bid = pSBSCopyFrontmost();
    return frontJSON(bid.length ? bid : kShell, NO, bid.length ? @"springboard_query" : @"unavailable", why, nil);
}
