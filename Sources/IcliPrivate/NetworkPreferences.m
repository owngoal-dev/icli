#import "IcliPrivate.h"
#import "IcliJSON.h"

// Ported from vphone's vphoned_network.m (MIT). The iOS SDK marks these calls
// unavailable, so all of them are looked up. Writing needs root and
// com.apple.SystemConfiguration.SCPreferences-write-access.
typedef struct { CFTypeRef prefs; bool locked; } NetworkPreferences;

static CFTypeRef (*pCreate)(CFAllocatorRef, CFStringRef, CFStringRef);
static Boolean (*pLock)(CFTypeRef, Boolean), (*pUnlock)(CFTypeRef), (*pCommit)(CFTypeRef), (*pApply)(CFTypeRef);
static CFPropertyListRef (*pGetValue)(CFTypeRef, CFStringRef);
static Boolean (*pSetValue)(CFTypeRef, CFStringRef, CFPropertyListRef);
static int (*pError)(void);
static const char *(*pErrorText)(int);
static CFPropertyListRef (*pCopyState)(CFTypeRef, CFStringRef);

static bool loadPreferences(void) {
    static bool loaded;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sc = icli_pub_framework("SystemConfiguration");
        if (!sc) return;
        pCreate = dlsym(sc, "SCPreferencesCreate"); pLock = dlsym(sc, "SCPreferencesLock"); pUnlock = dlsym(sc, "SCPreferencesUnlock");
        pCommit = dlsym(sc, "SCPreferencesCommitChanges"); pApply = dlsym(sc, "SCPreferencesApplyChanges");
        pGetValue = dlsym(sc, "SCPreferencesGetValue"); pSetValue = dlsym(sc, "SCPreferencesSetValue");
        pError = dlsym(sc, "SCError"); pErrorText = dlsym(sc, "SCErrorString"); pCopyState = dlsym(sc, "SCDynamicStoreCopyValue");
        loaded = pCreate && pLock && pUnlock && pCommit && pApply && pGetValue && pSetValue && pError;
    });
    return loaded;
}
static int lastError(void) { return pError() ?: IcliNetworkPreferencesUnknown; }

void *icli_network_preferences_open(int *status) {
    *status = IcliNetworkPreferencesUnavailable;
    if (!loadPreferences()) return NULL;
    NetworkPreferences *handle = calloc(1, sizeof(*handle));
    if (handle) handle->prefs = pCreate(NULL, CFSTR("icli"), NULL);
    if (!handle || !handle->prefs) { *status = handle ? lastError() : IcliNetworkPreferencesUnknown; free(handle); return NULL; }
    *status = IcliNetworkPreferencesOK;
    return handle;
}
int icli_network_preferences_lock(void *preferences) {
    NetworkPreferences *handle = preferences;
    if (handle->locked) return IcliNetworkPreferencesOK;
    handle->locked = pLock(handle->prefs, false);
    return handle->locked ? IcliNetworkPreferencesOK : lastError();
}
CFPropertyListRef icli_network_preferences_copy(void *preferences, CFStringRef key) {
    CFPropertyListRef value = pGetValue(((NetworkPreferences *)preferences)->prefs, key);
    return value ? CFRetain(value) : NULL;
}
int icli_network_preferences_store(void *preferences, CFStringRef key, CFPropertyListRef value, const char **step) {
    CFTypeRef prefs = ((NetworkPreferences *)preferences)->prefs;
    CFPropertyListRef before = icli_network_preferences_copy(preferences, key);
    int status = IcliNetworkPreferencesOK;
    *step = "SCPreferencesSetValue";
    if (!pSetValue(prefs, key, value)) status = lastError();
    else if (*step = "SCPreferencesCommitChanges", !pCommit(prefs)) status = lastError();
    else if (*step = "SCPreferencesApplyChanges", !pApply(prefs)) {
        status = lastError();
        // Stored but not in use: take it back, or the next restart would bring it.
        if (before && pSetValue(prefs, key, before)) pCommit(prefs);
    }
    if (before) CFRelease(before);
    return status;
}
void icli_network_preferences_close(void *preferences) {
    NetworkPreferences *handle = preferences;
    if (!handle) return;
    if (handle->locked) pUnlock(handle->prefs);
    CFRelease(handle->prefs); free(handle);
}
const char *icli_network_error_text(int status) { return loadPreferences() && pErrorText && status > 0 ? pErrorText(status) : NULL; }
CFPropertyListRef icli_network_state_copy(CFStringRef key) { return loadPreferences() && pCopyState ? pCopyState(NULL, key) : NULL; }
