#import "IcliPrivate.h"
#import "IcliJSON.h"
#import "OpenURLInternal.h"

@interface NSObject (IcliLS)
- (BOOL)openSensitiveURL:(NSURL *)url withOptions:(id)options;
- (NSArray *)applicationsAvailableForOpeningURL:(NSURL *)url;
- (NSArray *)applicationsAvailableForHandlingURLScheme:(NSString *)scheme;
- (id)operationToOpenResource:(NSURL *)url usingApplication:(NSString *)bundleID userInfo:(id)userInfo;
- (BOOL)openURL:(NSURL *)url withOptions:(id)options;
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
#if TARGET_OS_TV
// tvOS lacks SpringBoard, so route URL opens through FrontBoard (PineBoard).
bool icli_frontboard_open_url(NSURL *url, NSString *bundleID) {
    if (!url) return false;
    if (!bundleID.length) {
        NSArray *p = handlerProxies(icli_ls_workspace(), url, url.scheme, YES);
        bundleID = p.count ? icli_ls_app_dictionary(p.firstObject)[@"bundle_id"] : nil;
        if (!bundleID.length) return false;
    }
    id service = icli_fbs_service();
    SEL open = NSSelectorFromString(@"openURL:application:options:clientPort:withResult:");
    if (![service respondsToSelector:open]) return false;
    __block BOOL opened = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    ((void (*)(id, SEL, id, id, id, unsigned int, id))objc_msgSend)(service, open, url, bundleID, @{}, 0, ^(NSError *error) {
        opened = error == nil; dispatch_semaphore_signal(done);
    });
    return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0 && opened;
}
#endif
bool icli_open_url_in_app(const char *url, const char *bundle_id) {
    if (!url) return false;
    if (!bundle_id || !*bundle_id) return icli_open_url(url);
    NSURL *u = [NSURL URLWithString:icli_str(url)];
    NSString *bid = icli_str(bundle_id);
    if (!u || !bid.length) return false;
#if TARGET_OS_TV
    return icli_frontboard_open_url(u, bid);
#endif
    id ws = icli_ls_workspace();
    if ([ws respondsToSelector:@selector(operationToOpenResource:usingApplication:userInfo:)]) {
        id op = [ws operationToOpenResource:u usingApplication:bid userInfo:nil];
        if ([op respondsToSelector:@selector(start)]) { [op performSelector:@selector(start)]; return true; }
    }
    NSDictionary *opts = @{@"LSApplicationIdentifier": bid, @"bundleid": bid};
    if ([ws respondsToSelector:@selector(openSensitiveURL:withOptions:)]) return [ws openSensitiveURL:u withOptions:opts];
    return [ws respondsToSelector:@selector(openURL:withOptions:)] && [ws openURL:u withOptions:opts];
}
