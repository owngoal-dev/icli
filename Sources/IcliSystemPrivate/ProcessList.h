#pragma once

#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/types.h>

// Stable libsystem_kernel libproc ABI (present since iOS 5 / macOS 10.7; headers
// are omitted from the iOS and tvOS SDKs). Enumerating via proc_listpids and
// proc_pidinfo avoids sysctl(KERN_PROC_ALL), whose kernel proc_iterate path omits
// PROC_NOWAITTRANS and sleeps uninterruptibly on any P_LINTRANSIT process.
#define ICLI_PROC_ALL_PIDS 1
#define ICLI_PROC_PIDTBSDINFO 3
#define ICLI_PROC_PIDT_SHORTBSDINFO 13
#define ICLI_PROC_NAME_MAX 16

// Matches XNU's struct proc_bsdinfo (136 bytes on 64-bit Darwin).
struct icli_proc_bsdinfo {
    uint32_t pbi_flags;
    uint32_t pbi_status;
    uint32_t pbi_xstatus;
    uint32_t pbi_pid;
    uint32_t pbi_ppid;
    uid_t pbi_uid;
    gid_t pbi_gid;
    uid_t pbi_ruid;
    gid_t pbi_rgid;
    uid_t pbi_svuid;
    gid_t pbi_svgid;
    uint32_t rfu_1;
    char pbi_comm[16];
    char pbi_name[32];
    uint32_t pbi_nfiles;
    uint32_t pbi_pgid;
    uint32_t pbi_pjobc;
    uint32_t e_tdev;
    uint32_t e_tpgid;
    int32_t pbi_nice;
    uint64_t pbi_start_tvsec;
    uint64_t pbi_start_tvusec;
};
_Static_assert(sizeof(struct icli_proc_bsdinfo) == 136, "proc_bsdinfo ABI size mismatch");

// Matches XNU's struct proc_bsdshortinfo (64 bytes on 64-bit Darwin).
struct icli_proc_bsdshortinfo {
    uint32_t pbsi_pid;
    uint32_t pbsi_ppid;
    uint32_t pbsi_pgid;
    uint32_t pbsi_status;
    char pbsi_comm[16];
    uint32_t pbsi_flags;
    uid_t pbsi_uid;
    gid_t pbsi_gid;
    uid_t pbsi_ruid;
    gid_t pbsi_rgid;
    uid_t pbsi_svuid;
    gid_t pbsi_svgid;
    uint32_t pbsi_rfu;
};
_Static_assert(sizeof(struct icli_proc_bsdshortinfo) == 64, "proc_bsdshortinfo ABI size mismatch");

typedef int (*icli_proc_listpids_fn)(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize);
typedef int (*icli_proc_pidinfo_fn)(int pid, int flavor, uint64_t arg, void *buffer, int buffersize);

// Kept standalone for test-process-list.sh: sizes the PID buffer and retries
// with bounded growth if new processes appear before the second call.
static inline int icli_list_pids_with(icli_proc_listpids_fn list_fn, pid_t **pids_out, size_t *count_out) {
    if (!pids_out || !count_out) return EINVAL;
    *pids_out = NULL;
    *count_out = 0;
    if (!list_fn) return ENOSYS;

    errno = 0;
    int bytes = list_fn(ICLI_PROC_ALL_PIDS, 0, NULL, 0);
    if (bytes < 0) return errno ? errno : EIO;

    const size_t max_bytes = 64u * 1024u * 1024u;
    size_t cap = (size_t)bytes + 64u * sizeof(pid_t);
    if (cap < 64u * sizeof(pid_t)) cap = 64u * sizeof(pid_t);
    if (cap > max_bytes) cap = max_bytes;

    for (int attempt = 0; attempt < 4; attempt++) {
        pid_t *buf = (pid_t *)calloc(1, cap);
        if (!buf) return ENOMEM;
        errno = 0;
        int filled = list_fn(ICLI_PROC_ALL_PIDS, 0, buf, (int)cap);
        if (filled < 0) {
            int err = errno ? errno : EIO;
            free(buf);
            return err;
        }
        if ((size_t)filled + sizeof(pid_t) > cap && cap < max_bytes && attempt < 3) {
            free(buf);
            cap = cap > max_bytes / 2u ? max_bytes : cap * 2u;
            continue;
        }
        size_t usable = (size_t)filled > cap ? cap : (size_t)filled;
        *pids_out = buf;
        *count_out = usable / sizeof(pid_t);
        return 0;
    }
    return ENOMEM;
}

// Preserve kinfo_proc.kp_proc.p_comm's 16-byte width (MAXCOMLEN): read up to
// 16 bytes from pbi_name (pbi_comm is NUL-terminated at 15 bytes), falling back
// to pbi_comm only when pbi_name is empty.
static inline const char *icli_proc_bsdinfo_name(const struct icli_proc_bsdinfo *info, size_t *length_out) {
    const char *src = info->pbi_name[0] != '\0' ? info->pbi_name : info->pbi_comm;
    size_t limit = info->pbi_name[0] != '\0' ? ICLI_PROC_NAME_MAX : sizeof(info->pbi_comm);
    if (length_out) *length_out = strnlen(src, limit);
    return src;
}

static inline bool icli_process_is_live_with(icli_proc_pidinfo_fn info_fn, pid_t pid) {
    if (!info_fn || pid <= 0) return false;
    struct icli_proc_bsdshortinfo info;
    memset(&info, 0, sizeof(info));
    int got = info_fn((int)pid, ICLI_PROC_PIDT_SHORTBSDINFO, 0, &info, (int)sizeof(info));
    return got == (int)sizeof(info) && info.pbsi_status != SZOMB;
}
