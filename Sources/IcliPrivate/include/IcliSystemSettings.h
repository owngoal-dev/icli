#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <stdbool.h>

// configd's network preferences and APFS snapshots, for IcliKit's network and
// storage settings. IcliPrivate.h includes this header.

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    IcliNetworkPreferencesOK = 0,
    /// SystemConfiguration does not have the calls.
    IcliNetworkPreferencesUnavailable = -1,
    /// The call failed without naming a reason.
    IcliNetworkPreferencesUnknown = -2,
} IcliNetworkPreferencesStatus;

/// Opens configd's network preferences. A caller that wants to change them
/// takes the lock first, so that it reads what it then replaces. Release with
/// icli_network_preferences_close. `status` receives 0 or an SCError code.
void *icli_network_preferences_open(int *status);
/// Takes the preferences lock without waiting for another holder: 0, or an
/// SCError code (3002 while someone else holds it).
int icli_network_preferences_lock(void *preferences);
/// The value of a top-level key, or NULL when there is none.
CFPropertyListRef icli_network_preferences_copy(void *preferences, CFStringRef key) CF_RETURNS_RETAINED;
/// Stores one top-level value, commits it to disk and has configd apply it.
/// Needs the lock. 0 or an SCError code, with the call that failed in `step`.
int icli_network_preferences_store(void *preferences, CFStringRef key, CFPropertyListRef value, const char **step);
/// Gives the lock back, when it was taken, and closes the preferences.
void icli_network_preferences_close(void *preferences);
/// The text SystemConfiguration has for an SCError code, or NULL.
const char *icli_network_error_text(int status);
/// A value of configd's dynamic store, such as State:/Network/Service/<id>/IPv4;
/// NULL when there is none.
CFPropertyListRef icli_network_state_copy(CFStringRef key) CF_RETURNS_RETAINED;

/// The snapshots of the APFS volume mounted at `mount`, as
/// {"snapshots": [names]}. NULL on failure, with an errno value in `status`.
char *icli_apfs_snapshots_json(const char *mount, int *status);
/// Deletes one snapshot by name: 0 or an errno value. Which snapshot may go is
/// the caller's decision. The process needs root and com.apple.private.vfs.snapshot.
int icli_apfs_snapshot_delete(const char *mount, const char *name);

#ifdef __cplusplus
}
#endif
