#pragma once
#import <Foundation/Foundation.h>

/// How many of CoreAnimation's displays the reports list.
enum { IcliDisplayLimit = 16 };

/// The main display's layout, or nil and why not.
NSDictionary *icli_display_layout(NSTimeInterval seconds, NSString **reason);

/// Waits for work that needs the main queue, which only the run loop drains
/// when the caller is itself on the main thread.
bool icli_wait_running_main(dispatch_semaphore_t done, NSTimeInterval seconds);
