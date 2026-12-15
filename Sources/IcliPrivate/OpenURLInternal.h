#pragma once
#import <Foundation/Foundation.h>
#if TARGET_OS_TV
bool icli_frontboard_open_url(NSURL *url, NSString *bundleID);
#endif
