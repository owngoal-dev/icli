#pragma once
#import <Foundation/Foundation.h>
// Returns NO even on success on iOS 27, so success is `!error`; plug-ins are flattened from _LSBundlePlugins.
BOOL icli_ls_register_containerized(id workspace, NSDictionary *info, NSError **error);
