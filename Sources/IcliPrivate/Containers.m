#import "IcliPrivate.h"
#import "IcliJSON.h"
#import "RegistrationInternal.h"

@interface NSObject (IcliMCM)
+ (id)containerWithIdentifier:(NSString *)identifier createIfNecessary:(BOOL)create existed:(BOOL *)existed error:(NSError **)error;
- (NSURL *)url;
- (id)destroyContainerWithCompletion:(void (^)(id))completion;
- (BOOL)registerApplicationDictionary:(NSDictionary *)dict;
@end

static id lookupContainer(Class cls, NSString *identifier, BOOL create, BOOL *existed, NSError **error) {
    id c = [cls containerWithIdentifier:identifier createIfNecessary:create existed:existed error:error];
    if (!create && !c) *error = nil; return c;
}
static id resolveContainer(const char *kind, const char *identifier, BOOL create, BOOL *existed, Class *outCls, char **reply) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ icli_priv_framework("MobileContainerManager"); });
    NSDictionary *map = @{@"app": @"MCMAppContainer", @"data": @"MCMAppDataContainer",
        @"plugin": @"MCMPluginKitPluginDataContainer", @"group": @"MCMSharedDataContainer", @"system-group": @"MCMSystemDataContainer"};
    Class cls = kind && map[@(kind)] ? NSClassFromString(map[@(kind)]) : Nil;
    if (![cls respondsToSelector:@selector(containerWithIdentifier:createIfNecessary:existed:error:)]) {
        *reply = icli_err_json(@"MobileContainerManager is unavailable"); return nil;
    }
    if (!identifier || !*identifier) { *reply = icli_err_json(@"container identifier required"); return nil; }
    NSError *err = nil;
    id c = lookupContainer(cls, @(identifier), create, existed, &err);
    if (err) { *reply = icli_err_json(err.localizedDescription ?: @"container lookup failed"); return nil; }
    if (!c) { *reply = icli_json_or_empty(@{@"missing": @YES}); return nil; }
    if (outCls) *outCls = cls; return c;
}
char *icli_container_json(const char *kind, const char *identifier, bool create) {
    BOOL existed = NO; char *reply = NULL;
    id c = resolveContainer(kind, identifier, create, &existed, NULL, &reply);
    if (!c) return reply;
    NSString *path = [c url].path;
    return path.length ? icli_json_or_empty(@{@"path": path, @"existed": @(create ? existed : YES)})
        : icli_err_json(@"container has no path");
}
char *icli_container_destroy_json(const char *kind, const char *identifier) {
    Class cls = Nil; char *reply = NULL;
    id c = resolveContainer(kind, identifier, NO, NULL, &cls, &reply);
    if (!c) return reply;
    if (![c respondsToSelector:@selector(destroyContainerWithCompletion:)]) return icli_err_json(@"container deletion is unavailable");
    NSString *path = [c url].path ?: @"";
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    id fail = [c destroyContainerWithCompletion:^(id ignored) { (void)ignored; dispatch_semaphore_signal(done); }];
    if ([fail isKindOfClass:NSError.class]) return icli_err_json([fail localizedDescription] ?: @"container deletion failed");
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)); NSError *err = nil;
    return lookupContainer(cls, @(identifier), NO, NULL, &err)
        ? icli_json_or_empty(@{@"error": @"container still exists after deletion", @"path": path})
        : icli_json_or_empty(@{@"destroyed": @YES, @"path": path});
}
bool icli_register_app_dictionary(const char *plist_xml) {
    if (!plist_xml) return false;
    NSDictionary *dict = [NSPropertyListSerialization propertyListWithData:[NSData dataWithBytes:plist_xml length:strlen(plist_xml)]
        options:0 format:NULL error:nil];
    id ws = icli_ls_workspace();
    if (![dict isKindOfClass:NSDictionary.class] || !ws) return false;
    return ([ws respondsToSelector:@selector(registerApplicationDictionary:)] && [ws registerApplicationDictionary:dict])
        || icli_ls_register_containerized(ws, dict, NULL);
}
