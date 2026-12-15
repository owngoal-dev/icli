#pragma once
#import <Foundation/Foundation.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/// A malloc'd JSON string for the bridge's `*_json` functions, or NULL when
/// the value cannot be serialized. The caller frees it. The validity check
/// comes first because NSJSONSerialization throws, rather than failing, on a
/// NaN or infinite number.
static inline char *icli_json(NSDictionary *value) {
    if (![NSJSONSerialization isValidJSONObject:value]) return NULL;
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    return data ? strndup((const char *)data.bytes, data.length) : NULL;
}

/// icli_json, or "{}" when the value cannot be serialized.
static inline char *icli_json_or_empty(NSDictionary *value) {
    return icli_json(value) ?: strdup("{}");
}

static inline char *icli_err_json(NSString *msg) { return icli_json(@{@"error": msg ?: @"failed"}); }

static inline void *icli_framework(const char *path) { return dlopen(path, RTLD_NOW); }
static inline void *icli_priv_framework(const char *name) {
    char p[256];
    if (!name || !*name) return NULL;
    int n = snprintf(p, sizeof p, "/System/Library/PrivateFrameworks/%s.framework/%s", name, name);
    return (n > 0 && (size_t)n < sizeof p) ? icli_framework(p) : NULL;
}
static inline void *icli_pub_framework(const char *name) {
    char p[256];
    if (!name || !*name) return NULL;
    int n = snprintf(p, sizeof p, "/System/Library/Frameworks/%s.framework/%s", name, name);
    return (n > 0 && (size_t)n < sizeof p) ? icli_framework(p) : NULL;
}

static inline NSString *icli_str(const char *s) { return s ? [NSString stringWithUTF8String:s] : nil; }
static inline char *icli_strdup_ns(NSString *s) { return s.length ? strdup(s.UTF8String) : NULL; }

static inline id icli_fbs_service(void) {
    icli_priv_framework("FrontBoardServices");
    Class cls = NSClassFromString(@"FBSSystemService");
    SEL sel = NSSelectorFromString(@"sharedService");
    return [cls respondsToSelector:sel] ? ((id (*)(Class, SEL))objc_msgSend)(cls, sel) : nil;
}
