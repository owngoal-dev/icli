#import "IcliSystemPrivate.h"
#import "SystemJSON.h"
#import <errno.h>
#import <sys/sysctl.h>

extern int memorystatus_control(uint32_t cmd, int32_t pid, uint32_t flags, void *buf, size_t bufsize);
extern int proc_name(int pid, void *buf, uint32_t bufsize);
typedef struct { int32_t pid, priority; uint64_t user_data; int32_t limit; uint32_t state; } IcliMemEntry;

// Retries on EINVAL when the priority list grows between size query and read.
static NSArray *priorityList(NSString **error) {
    IcliMemEntry *entries = NULL;
    int written = 0;
    for (int i = 0; i < 3; i++) {
        errno = 0;
        int size = memorystatus_control(1, 0, 0, NULL, 0); // MEMORYSTATUS_CMD_GET_PRIORITY_LIST
        if (size <= 0) { *error = @(strerror(errno ?: EINVAL)); return nil; }
        size_t cap = (size_t)size + 64 * sizeof(*entries);
        if (!(entries = calloc(1, cap))) { *error = @"priority list allocation failed"; return nil; }
        errno = 0;
        if ((written = memorystatus_control(1, 0, 0, entries, cap)) > 0) break;
        int err = errno ?: EINVAL;
        free(entries);
        if (err != EINVAL || i == 2) { *error = @(strerror(err)); return nil; }
    }
    NSMutableArray *rows = [NSMutableArray array];
    for (size_t i = 0; i < (size_t)written / sizeof(*entries); i++) {
        char name[256] = {0};
        IcliMemEntry *e = &entries[i];
        proc_name(e->pid, name, sizeof(name));
        [rows addObject:@{@"pid": @(e->pid), @"name": icli_system_string(name, sizeof(name)), @"priority": @(e->priority),
                          @"limit_mb": @(e->limit), @"state": @(e->state), @"user_data": @(e->user_data)}];
    }
    free(entries);
    return rows;
}

char *icli_jetsam_json(void) {
    NSString *error = nil;
    NSArray *priorities = priorityList(&error);
    NSMutableDictionary *mem = [NSMutableDictionary dictionary];
    struct { NSString *__unsafe_unretained k; const char *n; } syms[] = {
        {@"hw_memsize", "hw.memsize"}, {@"memorystatus_level", "kern.memorystatus_level"},
        {@"memorystatus_vm_pressure_level", "kern.memorystatus_vm_pressure_level"},
    };
    for (size_t i = 0; i < 3; i++) {
        uint64_t v = 0; // Zero-init so 32-bit sysctls read back cleanly.
        size_t sz = sizeof(v);
        if (sysctlbyname(syms[i].n, &v, &sz, NULL, 0) == 0) mem[syms[i].k] = @(v);
    }
    return icli_system_json(@{priorities ? @"priorities" : @"priorities_error": priorities ?: error, @"memory": mem});
}
