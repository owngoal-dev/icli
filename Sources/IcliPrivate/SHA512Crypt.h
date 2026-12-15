#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
char *_Nullable icli_sha512_crypt(const char *_Nullable key, const char *_Nullable salt);
NSString *_Nullable icli_sha512_crypt_salt(void);
NS_ASSUME_NONNULL_END
