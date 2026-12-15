#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef uint64_t (*icli_foreground_uid_lookup)(uint64_t);
typedef bool (*icli_user_sessions_enabled)(void);

// Kept standalone for test-foreground-uid.sh; tvOS traps in lookup when user sessions are off.
static inline bool icli_foreground_uid(icli_foreground_uid_lookup lookup, icli_user_sessions_enabled enabled, uint64_t *uid) {
    if (!lookup || (enabled && !enabled())) return false;
    *uid = lookup(0);
    return true;
}
