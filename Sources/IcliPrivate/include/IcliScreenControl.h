#pragma once

#include <stdbool.h>
#include <stdint.h>

// Lock Screen, Auto-Lock, two-finger touch, displays, input devices,
// accessibility settings, the Location Services switch and shutdown.
// Behaviour ported from vphone's guest daemon; see THIRD_PARTY_NOTICES.md.

#ifdef __cplusplus
extern "C" {
#endif

/// Asks SpringBoard to light the display, without the toggle a side-button
/// press has. False when the system has no such call; a system may also ignore
/// it, so read icli_lock_status afterwards.
bool icli_undim_screen(void);
/// Whether SpringBoard has announced that its startup is over.
bool icli_springboard_started(void);

/// Asks profiled for a new Auto-Lock time in seconds; INT32_MAX is Never. "{}",
/// or an error when ManagedConfiguration cannot take the request. profiled
/// ignores an unentitled caller without a word, so the effective value has to
/// be read back.
char *icli_auto_lock_request_json(int32_t seconds);

/// One hand event with two fingers at 0…1 digitizer coordinates; the phase is
/// icli_hid_touch's: 0 down, 1 move, 3 up.
bool icli_hid_touch2(int phase, double nx1, double ny1, double nx2, double ny2);
/// The HID event services with their identifying properties, at most 64 of them.
char *icli_input_devices_json(void);

/// CoreAnimation's displays with their current and available modes.
char *icli_display_modes_json(void);
/// FrontBoard's layout of the main display beside CoreAnimation's inventory.
/// Needs the main run loop: a caller on another thread needs a process that
/// runs it, and a caller on the main thread has it run here. FrontBoard has
/// `seconds` for its first answer.
char *icli_display_layout_json(double seconds);
/// Renders the display FrontBoard shows as the main one into a PNG at its
/// native pixels, and reports which display it was. Waits as
/// icli_display_layout_json does, up to 45 s.
char *icli_display_capture_json(const char *path);
/// The display and GPU objects in the I/O Registry with their small properties.
char *icli_display_hardware_json(void);

/// {"features": {name: value}, "unavailable": [name]}.
char *icli_ax_settings_json(void);
/// Stores an on/off setting, or a text size by its short name. False when the
/// system lacks the setting or the name is not one of the twelve sizes.
bool icli_ax_setting_set(const char *feature, bool enabled);
bool icli_ax_text_size_set(const char *name);

bool icli_location_services_enabled(void);
/// False when CoreLocation has no such call. locationd ignores an unentitled
/// caller, so read the state back.
bool icli_location_services_set(bool enabled);

/// Halts the device through launchd; 0, or an errno.
int icli_shutdown(void);

#ifdef __cplusplus
}
#endif
