#import "mdnsresponder.h"
#import <Foundation/Foundation.h>

@interface Connection : NSObject
@property dispatch_queue_t queue;
@property NSMutableArray<void (^)(DNSServiceErrorType)> *records;
@property int confirmed;
@property bool closed;
@end
@implementation Connection
@end

static NSMutableArray<Connection *> *open_connections;
static NSObject *guard_object;
static DNSServiceErrorType connect_error, reply_error;
static double reply_delay;
static int connections;

__attribute__((constructor)) static void prepare(void) { open_connections = [NSMutableArray array]; guard_object = [NSObject new]; }

void stand_in_set(DNSServiceErrorType connect, DNSServiceErrorType reply, double delay) {
    @synchronized(guard_object) { connect_error = connect; reply_error = reply; reply_delay = delay; }
}
int stand_in_connections(void) { @synchronized(guard_object) { return connections; } }
int stand_in_records(void) {
    @synchronized(guard_object) { int n = 0; for (Connection *c in open_connections) n += c.confirmed; return n; }
}
void stand_in_crash(void) {
    NSArray<Connection *> *lost;
    @synchronized(guard_object) { lost = [open_connections copy]; for (Connection *c in lost) c.confirmed = 0; }
    for (Connection *c in lost) dispatch_async(c.queue, ^{
        if (c.closed) return;
        for (void (^record)(DNSServiceErrorType) in [c.records copy]) record(kDNSServiceErr_ServiceNotRunning);
    });
}

DNSServiceErrorType DNSServiceCreateConnection(DNSServiceRef *ref) {
    @synchronized(guard_object) {
        if (connect_error) return connect_error;
        Connection *c = [Connection new]; c.records = [NSMutableArray array];
        [open_connections addObject:c]; connections++;
        *ref = (DNSServiceRef)(void *)CFBridgingRetain(c);
        return kDNSServiceErr_NoError;
    }
}
DNSServiceErrorType DNSServiceRegisterRecord(DNSServiceRef ref, DNSRecordRef *record, DNSServiceFlags flags, uint32_t interface, const char *name,
                                             uint16_t type, uint16_t class, uint16_t length, const void *data, uint32_t ttl,
                                             DNSServiceRegisterRecordReply reply, void *context) {
    Connection *c = (__bridge Connection *)(void *)ref;
    [c.records addObject:^(DNSServiceErrorType error) { reply(ref, NULL, 0, error, context); }];
    *record = NULL;
    return kDNSServiceErr_NoError;
}
DNSServiceErrorType DNSServiceSetDispatchQueue(DNSServiceRef ref, dispatch_queue_t queue) {
    Connection *c = (__bridge Connection *)(void *)ref;
    c.queue = queue;
    double delay; DNSServiceErrorType error;
    @synchronized(guard_object) { delay = reply_delay; error = reply_error; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), queue, ^{
        if (c.closed) return;
        for (void (^record)(DNSServiceErrorType) in [c.records copy]) {
            @synchronized(guard_object) { if (!error) c.confirmed++; }
            record(error);
        }
    });
    return kDNSServiceErr_NoError;
}
void DNSServiceRefDeallocate(DNSServiceRef ref) {
    Connection *c = CFBridgingRelease((void *)ref);
    c.closed = true;
    @synchronized(guard_object) { c.confirmed = 0; [open_connections removeObject:c]; }
}
