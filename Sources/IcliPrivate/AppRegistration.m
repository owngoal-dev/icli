#import "IcliPrivate.h"
#import "IcliJSON.h"
#import "RegistrationInternal.h"

@interface NSObject (IcliLS)
+ (id)applicationProxyForIdentifier:(NSString *)identifier;
+ (id)enumeratorWithOptions:(NSUInteger)options;
- (NSArray *)allInstalledApplications;
- (BOOL)uninstallApplication:(NSString *)bundleID withOptions:(id)options;
- (BOOL)unregisterApplication:(NSURL *)url;
- (BOOL)registerContainerizedApplicationWithInfoDictionaries:(NSArray *)infos operationUUID:(NSUUID *)uuid
    requestContext:(id)context saveObserver:(id)observer registrationError:(NSError **)error;
@end

static NSString *lsStr(id o, NSString *k) { return icli_ls_string(icli_ls_value(o, k)); }
static NSString *proxyBundleID(id p) { return lsStr(p, @"applicationIdentifier") ?: lsStr(p, @"bundleIdentifier"); }
static NSMutableArray *mapPlugins(id proxy, id (^fn)(id p, NSString *bid)) {
    NSMutableArray *out = NSMutableArray.new;
    id raw = icli_ls_value(proxy, @"plugInKitPlugins");
    for (id p in [raw isKindOfClass:NSArray.class] ? raw : @[]) { NSString *i = lsStr(p, @"pluginIdentifier"); if (i) [out addObject:fn(p, i)]; }
    return out;
}
static NSArray *sorted(NSArray *a) { return [a sortedArrayUsingSelector:@selector(compare:)]; }
static char *plistStr(id obj) {
    NSData *d = [NSPropertyListSerialization dataWithPropertyList:obj format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
    return d ? strndup(d.bytes, d.length) : NULL;
}
// Resolve the longest surviving ancestor (handles deleted bundles behind /var/jb symlinks) and normalize /private/var/.
static NSString *normalizedAppPath(NSString *path) {
    path = [NSURL fileURLWithPath:path].path.stringByStandardizingPath;
    NSMutableArray *suffix = NSMutableArray.new;
    for (NSString *anc = path, *parent; anc.length; anc = parent) {
        char *resolved = realpath(anc.fileSystemRepresentation, NULL);
        if (resolved) {
            path = @(resolved); free(resolved);
            for (NSString *c in suffix.reverseObjectEnumerator) path = [path stringByAppendingPathComponent:c];
            break;
        }
        if ([(parent = anc.stringByDeletingLastPathComponent) isEqual:anc]) break;
        [suffix addObject:anc.lastPathComponent];
    }
    return [path hasPrefix:@"/private/var/"] ? [path substringFromIndex:8] : path;
}
static NSDictionary<NSString *, id> *registeredAppsByPath(void) {
    id ws = icli_ls_workspace();
    NSArray *apps = [ws respondsToSelector:@selector(allInstalledApplications)] ? [ws allInstalledApplications] : nil;
    if (!apps) return nil;
    NSMutableDictionary *byPath = NSMutableDictionary.new;
    for (id p in apps) { NSString *path = lsStr(p, @"bundleURL"); if (path) byPath[normalizedAppPath(path)] = p; }
    return byPath;
}
static void addIndexEntry(NSMutableArray *idx, id obj, NSString *bid, NSString *urlKey, NSString *typeKey) {
    NSString *path = lsStr(obj, urlKey);
    if (!bid || !path) return;
    NSMutableDictionary *e = [@{@"bundle_id": bid, @"path": normalizedAppPath(path)} mutableCopy];
    e[@"type"] = lsStr(obj, typeKey); e[@"signer"] = lsStr(obj, @"signerIdentity"); [idx addObject:e];
}
static NSArray<NSDictionary *> *appIndex(void) {
    id ws = icli_ls_workspace();
    NSMutableArray *idx = NSMutableArray.new;
    Class recCls = NSClassFromString(@"LSApplicationRecord");
    if ([recCls respondsToSelector:@selector(enumeratorWithOptions:)]) {
        @try {
            for (id r in [recCls enumeratorWithOptions:0])
                addIndexEntry(idx, r, lsStr(r, @"bundleIdentifier"), @"URL", @"typeForInstallMachinery");
        } @catch (NSException *ignored) { (void)ignored; [idx removeAllObjects]; }
        if (idx.count) return idx;
    }
    if (![ws respondsToSelector:@selector(allInstalledApplications)]) return nil;
    for (id p in [ws allInstalledApplications]) addIndexEntry(idx, p, proxyBundleID(p), @"bundleURL", @"applicationType");
    return idx;
}
static id proxyForIdentifierAtPath(NSString *bundleID, NSString *path) {
    icli_ls_workspace();
    Class cls = NSClassFromString(@"LSApplicationProxy");
    if (bundleID && [cls respondsToSelector:@selector(applicationProxyForIdentifier:)]) {
        id p = [cls applicationProxyForIdentifier:bundleID];
        NSString *pp = lsStr(p, @"bundleURL");
        if (pp && [normalizedAppPath(pp) isEqual:path]) return p;
    }
    return registeredAppsByPath()[path];
}
static id proxyAtPath(NSString *path) {
    NSArray *idx = appIndex();
    if (!idx) return registeredAppsByPath()[path];
    for (NSDictionary *e in idx) if ([e[@"path"] isEqual:path]) return proxyForIdentifierAtPath(e[@"bundle_id"], path);
    return nil;
}
static BOOL unregisterProxy(id ws, id proxy, NSString *path) {
    if (![ws respondsToSelector:@selector(unregisterApplication:)]) return NO;
    // Keep LS's exact directory URL; rebuilding from a deleted path produces a file URL.
    NSURL *url = icli_ls_value(proxy, @"bundleURL") ?: [[NSURL fileURLWithPath:path isDirectory:YES] URLByResolvingSymlinksInPath];
    return [ws unregisterApplication:url];
}
static NSDictionary *registrationOfProxy(id p, NSString *bundleID) {
    NSMutableDictionary *rec = [NSMutableDictionary dictionary];
    rec[@"bundle_id"] = bundleID;
    NSString *path = lsStr(p, @"bundleURL");
    if (path) rec[@"path"] = normalizedAppPath(path);
    NSDictionary *strMap = @{@"build": @"bundleVersion", @"version": @"shortVersionString",
        @"type": @"applicationType", @"signer": @"signerIdentity", @"data_container": @"dataContainerURL"};
    for (NSString *k in strMap) rec[k] = lsStr(p, strMap[k]);
    rec[@"containerized"] = @([icli_ls_value(p, @"isContainerized") boolValue]); rec[@"settings"] = @([icli_ls_value(p, @"hasSettingsBundle") boolValue]);
    NSDictionary *dictMap = @{@"environment": @"environmentVariables", @"entitlements": @"entitlements"};
    for (NSString *k in dictMap) { id v = icli_ls_value(p, dictMap[k]); if ([v isKindOfClass:NSDictionary.class]) rec[k] = v; }
    id groups = icli_ls_value(p, @"groupContainerURLs");
    if ([groups isKindOfClass:NSDictionary.class]) rec[@"groups"] = sorted([groups allKeys]);
    return rec;
}

BOOL icli_ls_register_containerized(id workspace, NSDictionary *info, NSError **error) {
    SEL sel = @selector(registerContainerizedApplicationWithInfoDictionaries:operationUUID:requestContext:saveObserver:registrationError:);
    if (!info || ![workspace respondsToSelector:sel]) return NO;
    // LS expects plug-ins as sibling info dicts after the app, ignoring nested _LSBundlePlugins.
    NSMutableDictionary *app = [info mutableCopy];
    id plugIns = app[@"_LSBundlePlugins"]; [app removeObjectForKey:@"_LSBundlePlugins"];
    NSMutableArray *infos = [NSMutableArray arrayWithObject:app];
    if ([plugIns isKindOfClass:NSDictionary.class]) for (NSString *k in sorted([plugIns allKeys])) [infos addObject:plugIns[k]];
    NSError *regErr = nil;
    [workspace registerContainerizedApplicationWithInfoDictionaries:infos operationUUID:[NSUUID UUID]
        requestContext:nil saveObserver:nil registrationError:&regErr];
    if (error) *error = regErr; return regErr == nil;
}
bool icli_uninstall_app(const char *bundle_id) {
    id ws = bundle_id && *bundle_id ? icli_ls_workspace() : nil;
    return [ws respondsToSelector:@selector(uninstallApplication:withOptions:)] && [ws uninstallApplication:icli_str(bundle_id) withOptions:nil];
}
bool icli_unregister_app(const char *path) { return path && unregisterProxy(icli_ls_workspace(), proxyAtPath(normalizedAppPath(@(path))), @(path)); }
char *icli_app_index_plist(void) { NSArray *idx = appIndex(); return idx ? plistStr(idx) : NULL; }
char *icli_normalized_app_path(const char *path) { return path ? strdup(normalizedAppPath(@(path)).fileSystemRepresentation) : NULL; }
char *icli_app_registration_json(const char *path) {
    if (!path) return icli_json_or_empty(@{@"registered": @NO});
    if (!icli_ls_workspace()) return icli_err_json(@"LaunchServices application list unavailable");
    id proxy = proxyAtPath(normalizedAppPath(@(path)));
    if (!proxy) return icli_json_or_empty(@{@"registered": @NO, @"path": @(path)});
    NSMutableDictionary *res = [icli_ls_app_dictionary(proxy) mutableCopy];
    res[@"registered"] = @YES; res[@"plugins"] = sorted(mapPlugins(proxy, ^(id p, NSString *i) { (void)p; return i; }));
    return icli_json_or_empty(res);
}
char *icli_app_record_plist(const char *bundle_id, const char *path) {
    if (!bundle_id || !path || !icli_ls_workspace()) return NULL;
    id proxy = proxyForIdentifierAtPath(@(bundle_id), normalizedAppPath(@(path)));
    if (!proxy) return plistStr(@{});
    NSMutableDictionary *rec = [registrationOfProxy(proxy, proxyBundleID(proxy) ?: @(bundle_id)) mutableCopy];
    rec[@"plugins"] = mapPlugins(proxy, ^(id p, NSString *i) { return registrationOfProxy(p, i); });
    return plistStr(rec);
}
char *icli_apps_unregister_directory_json(const char *directory) {
    if (!directory) return icli_err_json(@"directory required");
    NSString *root = normalizedAppPath(@(directory)), *prefix = [root stringByAppendingString:@"/"];
    NSMutableArray *unreg = NSMutableArray.new, *failed = NSMutableArray.new, *rem = NSMutableArray.new;
    id ws = icli_ls_workspace(); NSDictionary *apps = registeredAppsByPath();
    for (NSString *path in apps) {
        if (![path hasPrefix:prefix] || [[path substringFromIndex:prefix.length] containsString:@"/"]) continue;
        [unregisterProxy(ws, apps[path], path) ? unreg : failed addObject:path];
    }
    NSDictionary *after = registeredAppsByPath();
    for (NSString *path in unreg) if (after[path]) [rem addObject:path];
    return icli_json_or_empty(@{@"directory": root, @"unregistered": unreg, @"failed": failed, @"unverified": rem});
}
