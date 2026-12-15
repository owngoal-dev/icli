#import "IcliPrivate.h"
#import "Settle.h"
#import "IcliJSON.h"

static id audioController(void) {
    static id controller; static dispatch_once_t once;
    dispatch_once(&once, ^{
        icli_priv_framework("MediaExperience"); icli_priv_framework("Celestial");
        Class cls = NSClassFromString(@"AVSystemController");
        SEL shared = NSSelectorFromString(@"sharedAVSystemController");
        if ([cls respondsToSelector:shared]) controller = ((id (*)(id, SEL))objc_msgSend)(cls, shared);
    });
    return controller;
}
static NSDictionary *audioState(id ctl) {
    SEL getVol = NSSelectorFromString(@"getActiveCategoryVolume:andName:"), getMute = NSSelectorFromString(@"getActiveCategoryMuted:");
    float vol = 0; NSString *cat = nil; BOOL muted = NO;
    if (![ctl respondsToSelector:getVol] || ![ctl respondsToSelector:getMute]
        || !((BOOL (*)(id, SEL, float *, NSString **))objc_msgSend)(ctl, getVol, &vol, &cat)
        || !((BOOL (*)(id, SEL, BOOL *))objc_msgSend)(ctl, getMute, &muted))
        return @{@"error": @"active audio state unavailable"};
    return @{@"active_volume": @(vol), @"active_category": cat ?: @"", @"active_muted": @(muted)};
}
char *icli_active_audio_json(void) { return icli_json(audioState(audioController())); }
char *icli_audio_button_json(const char *button) {
    id ctl = audioController(); NSString *name = icli_str(button);
    BOOL mute = [name isEqual:@"mute"], up = [name isEqual:@"volume-up"];
    if (!mute && !up && ![name isEqual:@"volume-down"]) return icli_err_json(@"invalid audio button");
    NSDictionary *before = audioState(ctl), *after = nil;
    if (before[@"error"]) return icli_json(before);
    if (!icli_hid_button(button)) return icli_err_json(@"audio HID event unavailable");
    NSString *key = mute ? @"active_muted" : @"active_volume", *method = @"hid";
    // Poll so a delayed HID press isn't applied twice by the fallback below (which would un-mute).
    for (int i = 0; i < 10; i++) {
        icli_settle(0.05); after = audioState(ctl);
        if (after[@"error"] || ![before[key] isEqual:after[key]]) break;
    }
    if ([before[key] isEqual:after[key]]) {
        SEL sel = NSSelectorFromString(mute ? @"toggleActiveCategoryMuted" : @"changeActiveCategoryVolume:");
        BOOL ok = [ctl respondsToSelector:sel] && (mute ? ((BOOL (*)(id, SEL))objc_msgSend)(ctl, sel) : ((BOOL (*)(id, SEL, BOOL))objc_msgSend)(ctl, sel, up));
        if (!ok) return icli_err_json(mute ? @"audio mute control unavailable" : @"audio volume control unavailable");
        method = @"audio_control"; icli_settle(0.1); after = audioState(ctl);
    }
    if (after[@"error"]) return icli_json(after);
    BOOL boundary = !mute && (up ? [before[key] doubleValue] >= 1 : [before[key] doubleValue] <= 0);
    if (!boundary && [before[key] isEqual:after[key]]) return icli_err_json(@"system did not apply the requested audio change");
    NSMutableDictionary *result = [after mutableCopy];
    [result addEntriesFromDictionary:@{@"button": name, @"method": method, @"before": before}];
    return icli_json(result);
}
