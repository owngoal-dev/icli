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
#ifdef __cplusplus
}
#endif
