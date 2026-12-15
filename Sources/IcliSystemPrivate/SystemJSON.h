#pragma once
#import <Foundation/Foundation.h>
#include <string.h>

// Check validity first: NSJSONSerialization throws (uncatchable in Swift) on NaN/Inf.
static inline char *icli_system_json(id value) {
    if (![NSJSONSerialization isValidJSONObject:value]) return NULL;
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    return data ? strndup((const char *)data.bytes, data.length) : NULL;
}
// Decode UTF-8, falling back to Latin-1 for arbitrary/truncated kernel bytes; never nil.
static inline NSString *icli_system_string(const char *bytes, size_t limit) {
    if (!bytes) return @"";
    size_t n = strnlen(bytes, limit);
    return [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithBytes:bytes length:n encoding:NSISOLatin1StringEncoding] ?: @"";
}
static inline id icli_system_double(double value) { return isfinite(value) ? @(value) : [NSString stringWithFormat:@"%f", value]; }
