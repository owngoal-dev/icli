#import "IcliPrivate.h"
#import "IcliJSON.h"
#import "OpenURLInternal.h"

@interface NSObject (IcliLS)
- (NSArray *)applicationsAvailableForOpeningURL:(NSURL *)url;
- (NSArray *)applicationsAvailableForHandlingURLScheme:(NSString *)scheme;
@end

static NSArray *handlerProxies(id ws, NSURL *url, NSString *scheme, BOOL fallbackOnEmpty) {
    NSArray *p = url && [ws respondsToSelector:@selector(applicationsAvailableForOpeningURL:)]
        ? [ws applicationsAvailableForOpeningURL:url] : nil;
    if ((fallbackOnEmpty ? !p.count : !p) && scheme && [ws respondsToSelector:@selector(applicationsAvailableForHandlingURLScheme:)])
        p = [ws applicationsAvailableForHandlingURLScheme:scheme];
    return p;
}
char *icli_app_handlers_json(const char *url_or_scheme) {
    if (!url_or_scheme) return icli_err_json(@"missing url");
    NSString *arg = icli_str(url_or_scheme);
    NSURL *url = [arg containsString:@"://"] ? [NSURL URLWithString:arg] : nil;
    NSString *scheme = url.scheme ?: arg;
    NSMutableArray *apps = NSMutableArray.new;
    for (id p in handlerProxies(icli_ls_workspace(), url, scheme, NO)) [apps addObject:icli_ls_app_dictionary(p)];
    return icli_json_or_empty(@{@"url": arg, @"scheme": scheme, @"apps": apps, @"count": @(apps.count)});
}
// SpringBoard and PineBoard answer whether the app opened the URL, and why it did not.
static bool frontBoardOpenURL(NSURL *url, NSString *bundleID, NSString **reason) {
    id service = icli_fbs_service();
    SEL open = NSSelectorFromString(@"openURL:application:options:clientPort:withResult:");
    if (![service respondsToSelector:open]) { *reason = @"FrontBoard does not open URLs on this system"; return false; }
    __block NSError *failure = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    ((void (*)(id, SEL, id, id, id, unsigned int, id))objc_msgSend)(service, open, url, bundleID, @{}, 0, ^(NSError *error) {
        failure = error; dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) != 0) {
        *reason = @"FrontBoard did not answer the open request";
        return false;
    }
    if (failure) *reason = failure.localizedFailureReason ?: failure.localizedDescription;
    return failure == nil;
}
#if TARGET_OS_TV
// tvOS lacks SpringBoard, so name the app that takes the URL.
bool icli_frontboard_open_url(NSURL *url) {
    NSArray *p = url ? handlerProxies(icli_ls_workspace(), url, url.scheme, YES) : nil;
    NSString *bundleID = p.count ? icli_ls_app_dictionary(p.firstObject)[@"bundle_id"] : nil, *reason = nil;
    return bundleID.length && frontBoardOpenURL(url, bundleID, &reason);
}
#endif
bool icli_open_url_in_app(const char *url, const char *bundle_id, char **reason) {
    *reason = NULL;
    NSString *text = icli_str(url), *bid = icli_str(bundle_id), *why = nil;
    NSURL *u = text ? [NSURL URLWithString:text] : nil;
    if (!u || !bid.length) { *reason = strdup("not a URL"); return false; }
    // Not LaunchServices' operationToOpenResource: it finishes the same whether or not the app opened.
    if (frontBoardOpenURL(u, bid, &why)) return true;
    *reason = icli_strdup_ns(why);
    return false;
}

int32_t icli_frontboard_app_pid(const char *bundle_id) {
    @autoreleasepool {
        NSString *bid = icli_str(bundle_id);
        if (!bid.length) return -1;
        @try {
            id service = icli_fbs_service();
            SEL sel = NSSelectorFromString(@"pidForApplication:");
            if (![service respondsToSelector:sel]) return -1;
            int32_t pid = ((int32_t (*)(id, SEL, id))objc_msgSend)(service, sel, bid);
            return pid > 0 ? pid : -1;
        } @catch (NSException *ignored) {
            (void)ignored;
            return -1;
        }
    }
}
