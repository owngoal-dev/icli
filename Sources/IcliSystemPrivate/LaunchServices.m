#import "IcliSystemPrivate.h"
#import "SystemJSON.h"
#import <dlfcn.h>
#import <stdlib.h>

@interface NSObject (IcliSystemLS)
+ (id)defaultWorkspace;
- (NSArray *)allInstalledApplications;
@end

void icli_string_free(char *s) { free(s); }
id icli_ls_value(id proxy, NSString *key) { @try { return [proxy valueForKey:key]; } @catch (NSException *) { return nil; } }

id icli_ls_workspace(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ // dlopen so this target never links MobileCoreServices.
        dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY);
    });
    Class cls = NSClassFromString(@"LSApplicationWorkspace");
    return [cls respondsToSelector:@selector(defaultWorkspace)] ? [cls defaultWorkspace] : nil;
}

NSString *icli_ls_string(id value) {
    if (value == NSNull.null) return nil;
    if ([value isKindOfClass:NSURL.class]) return [(NSURL *)value path];
    NSString *s = [value isKindOfClass:NSString.class] ? value
        : [value isKindOfClass:NSNumber.class] ? [value stringValue] : [value description];
    return s.length ? s : nil;
}

static NSString *lsStr(id proxy, NSString *key) { return icli_ls_string(icli_ls_value(proxy, key)); }

NSDictionary *icli_ls_app_dictionary(id proxy) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary], *groups = [NSMutableDictionary dictionary];
    struct { NSString *__unsafe_unretained out, *__unsafe_unretained a, *__unsafe_unretained b; } fields[] = {
        {@"bundle_id", @"applicationIdentifier", @"bundleIdentifier"}, {@"name", @"localizedName", nil},
        {@"bundle_path", @"bundleURL", nil}, {@"data_path", @"dataContainerURL", nil},
        {@"version", @"shortVersionString", nil}, {@"build", @"bundleVersion", nil},
        {@"type", @"applicationType", nil}, {@"signer", @"signerIdentity", @"teamID"},
    };
    for (size_t i = 0; i < 8; i++) d[fields[i].out] = lsStr(proxy, fields[i].a) ?: (fields[i].b ? lsStr(proxy, fields[i].b) : nil);
    id rawGroups = icli_ls_value(proxy, @"groupContainerURLs");
    if ([rawGroups isKindOfClass:NSDictionary.class]) for (NSString *k in rawGroups) groups[k] = icli_ls_string(rawGroups[k]);
    d[@"group_containers"] = groups;
    id running = icli_ls_value(proxy, @"isRunning");
    if ([running respondsToSelector:@selector(boolValue)]) d[@"running"] = @([running boolValue]);
    id schemes = icli_ls_value(proxy, @"claimedURLSchemes");
    if ([schemes isKindOfClass:NSArray.class]) {
        NSMutableArray *names = [NSMutableArray array];
        for (id s in schemes) { NSString *n = icli_ls_string(s); if (n) [names addObject:n]; }
        if (names.count) d[@"schemes"] = names;
    }
    return d;
}

char *icli_apps_json(void) {
    id ws = icli_ls_workspace();
    NSArray *apps = [ws respondsToSelector:@selector(allInstalledApplications)] ? [ws allInstalledApplications] : nil;
    NSMutableArray *out = [NSMutableArray array];
    for (id proxy in apps) [out addObject:icli_ls_app_dictionary(proxy)];
    return icli_system_json(out) ?: strdup("[]");
}
