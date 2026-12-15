#pragma once
#import <Foundation/Foundation.h>
#import "IcliPrivate.h"

NS_ASSUME_NONNULL_BEGIN
int icli_syslog_level_rank(const char *_Nullable level);
int icli_syslog_type_rank(unsigned long long type);
NSString *icli_syslog_severity(unsigned long long type);
@interface IcliSyslogMatcher : NSObject
- (nullable instancetype)initWithProcess:(const char *_Nullable)process pid:(int)pid
    subsystem:(const char *_Nullable)subsystem category:(const char *_Nullable)category
    messageContains:(const char *_Nullable)message level:(const char *_Nullable)level;
- (BOOL)matchesProcess:(nullable NSString *)process pid:(int)pid subsystem:(nullable NSString *)subsystem
    category:(nullable NSString *)category type:(unsigned long long)type message:(nullable NSString *)message;
@end
@interface IcliSyslogStream : NSObject
- (instancetype)initWithStream:(id)stream matcher:(IcliSyslogMatcher *)matcher maxEntries:(long)maxEntries
    entry:(IcliSyslogEntryHandler)entry end:(nullable IcliSyslogEndHandler)end NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (void)startWithSeconds:(double)seconds;
- (void)stopWithReason:(IcliSyslogEnd)reason;
@property (readonly) long delivered;
@end
NSDictionary *icli_syslog_capture(id stream, IcliSyslogMatcher *matcher, double seconds, int maxLines);
id _Nullable icli_syslog_live_stream(void);
NS_ASSUME_NONNULL_END
