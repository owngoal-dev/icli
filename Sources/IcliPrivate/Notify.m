#import "IcliPrivate.h"
#import <dispatch/dispatch.h>
#import <notify.h>

uint32_t icli_notify_post(const char *name, bool set_state, uint64_t state, bool *delivered) {
    *delivered = false;
    dispatch_semaphore_t received = dispatch_semaphore_create(0);
    int token = 0;
    uint32_t st = notify_register_dispatch(name, &token, dispatch_queue_create("icli.notify", DISPATCH_QUEUE_SERIAL),
        ^(int t) { (void)t; dispatch_semaphore_signal(received); });
    if (st != NOTIFY_STATUS_OK) return st;
    if (set_state) st = notify_set_state(token, state);
    if (st == NOTIFY_STATUS_OK) st = notify_post(name);
    if (st == NOTIFY_STATUS_OK) *delivered = dispatch_semaphore_wait(received, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0;
    notify_cancel(token);
    return st;
}
uint32_t icli_notify_get_state(const char *name, uint64_t *state) {
    int token = 0;
    uint32_t st = notify_register_check(name, &token);
    if (st != NOTIFY_STATUS_OK) return st;
    st = notify_get_state(token, state);
    notify_cancel(token);
    return st;
}
