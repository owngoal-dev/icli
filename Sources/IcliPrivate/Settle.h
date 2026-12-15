#pragma once
#import <CoreFoundation/CoreFoundation.h>
#include <unistd.h>

// Pump the current run loop; sleep the remainder when it has no sources (e.g. GCD worker).
static inline void icli_settle(CFTimeInterval seconds) {
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + seconds;
    for (CFTimeInterval left; (left = deadline - CFAbsoluteTimeGetCurrent()) > 0; )
        if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, left, false) == kCFRunLoopRunFinished) {
            usleep((useconds_t)(left * 1000000));
            return;
        }
}
