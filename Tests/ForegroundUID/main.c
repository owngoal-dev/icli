#include "ForegroundUID.h"
#include <stdio.h>
#include <stdlib.h>

static bool sessionsOn;
static int lookups, failures;

// Stands in for libxpc on tvOS, which traps when user sessions are off.
static uint64_t lookup(uint64_t flags) {
    (void)flags;
    if (!sessionsOn) { fprintf(stderr, "FAIL: lookup called while user sessions are off\n"); abort(); }
    return lookups++, 501;
}
static bool enabled(void) { return sessionsOn; }
static void expect(bool ok, const char *what) { if (!ok) { fprintf(stderr, "FAIL: %s\n", what); failures++; } }

int main(void) {
    uint64_t uid = 0;
    expect(!icli_foreground_uid(NULL, enabled, &uid), "no lookup gives no uid");
    expect(!icli_foreground_uid(lookup, enabled, &uid) && lookups == 0, "sessions off skips lookup");
    sessionsOn = true;
    expect(icli_foreground_uid(lookup, enabled, &uid) && uid == 501 && lookups == 1, "sessions on returns 501");
    uid = 0;
    expect(icli_foreground_uid(lookup, NULL, &uid) && uid == 501, "no predicate keeps lookup");
    if (failures) return 1;
    puts("foreground uid guard: ok");
    return 0;
}
