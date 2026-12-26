#include "ProcessList.h"
#include <libproc.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/proc_info.h>
#include <unistd.h>

// Verify our inline libproc ABI definitions match the Darwin kernel headers byte-for-byte.
_Static_assert(ICLI_PROC_ALL_PIDS == PROC_ALL_PIDS, "PROC_ALL_PIDS mismatch");
_Static_assert(ICLI_PROC_PIDTBSDINFO == PROC_PIDTBSDINFO, "PROC_PIDTBSDINFO mismatch");
_Static_assert(ICLI_PROC_PIDT_SHORTBSDINFO == PROC_PIDT_SHORTBSDINFO, "PROC_PIDT_SHORTBSDINFO mismatch");
_Static_assert(ICLI_PROC_NAME_MAX == MAXCOMLEN, "MAXCOMLEN mismatch");

_Static_assert(sizeof(struct icli_proc_bsdinfo) == sizeof(struct proc_bsdinfo), "proc_bsdinfo size mismatch");
_Static_assert(offsetof(struct icli_proc_bsdinfo, pbi_status) == offsetof(struct proc_bsdinfo, pbi_status), "pbi_status offset");
_Static_assert(offsetof(struct icli_proc_bsdinfo, pbi_pid) == offsetof(struct proc_bsdinfo, pbi_pid), "pbi_pid offset");
_Static_assert(offsetof(struct icli_proc_bsdinfo, pbi_ppid) == offsetof(struct proc_bsdinfo, pbi_ppid), "pbi_ppid offset");
_Static_assert(offsetof(struct icli_proc_bsdinfo, pbi_uid) == offsetof(struct proc_bsdinfo, pbi_uid), "pbi_uid offset");
_Static_assert(offsetof(struct icli_proc_bsdinfo, pbi_comm) == offsetof(struct proc_bsdinfo, pbi_comm), "pbi_comm offset");
_Static_assert(offsetof(struct icli_proc_bsdinfo, pbi_name) == offsetof(struct proc_bsdinfo, pbi_name), "pbi_name offset");
_Static_assert(offsetof(struct icli_proc_bsdinfo, pbi_start_tvsec) == offsetof(struct proc_bsdinfo, pbi_start_tvsec), "pbi_start_tvsec offset");
_Static_assert(offsetof(struct icli_proc_bsdinfo, pbi_start_tvusec) == offsetof(struct proc_bsdinfo, pbi_start_tvusec), "pbi_start_tvusec offset");

_Static_assert(sizeof(struct icli_proc_bsdshortinfo) == sizeof(struct proc_bsdshortinfo), "proc_bsdshortinfo size mismatch");
_Static_assert(offsetof(struct icli_proc_bsdshortinfo, pbsi_pid) == offsetof(struct proc_bsdshortinfo, pbsi_pid), "pbsi_pid offset");
_Static_assert(offsetof(struct icli_proc_bsdshortinfo, pbsi_status) == offsetof(struct proc_bsdshortinfo, pbsi_status), "pbsi_status offset");
_Static_assert(offsetof(struct icli_proc_bsdshortinfo, pbsi_comm) == offsetof(struct proc_bsdshortinfo, pbsi_comm), "pbsi_comm offset");
_Static_assert(offsetof(struct icli_proc_bsdshortinfo, pbsi_uid) == offsetof(struct proc_bsdshortinfo, pbsi_uid), "pbsi_uid offset");

static int failures;
static void expect(bool ok, const char *what) {
    if (!ok) {
        fprintf(stderr, "FAIL: %s\n", what);
        failures++;
    }
}

static int mockFailErrno;
static int mockFailList(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize) {
    (void)type; (void)typeinfo; (void)buffer; (void)buffersize;
    errno = mockFailErrno;
    return -1;
}

static int mockEmptyList(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize) {
    (void)type; (void)typeinfo; (void)buffer; (void)buffersize;
    return 0;
}

static int growCalls;
static int mockGrowingList(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize) {
    (void)type; (void)typeinfo;
    growCalls++;
    if (!buffer) return 2 * (int)sizeof(pid_t);
    int totalPids = 80; // Exceeds initial 2 + 64 = 66 slots, fits after doubling to 132.
    int maxSlots = buffersize / (int)sizeof(pid_t);
    int toWrite = totalPids < maxSlots ? totalPids : maxSlots;
    pid_t *out = (pid_t *)buffer;
    for (int i = 0; i < toWrite; i++) out[i] = 1000 + i;
    return toWrite * (int)sizeof(pid_t);
}

static uint32_t mockStatus;
static int mockInfoRet;
static int mockPidInfo(int pid, int flavor, uint64_t arg, void *buffer, int buffersize) {
    (void)pid; (void)arg;
    if (flavor != ICLI_PROC_PIDT_SHORTBSDINFO || buffersize < (int)sizeof(struct icli_proc_bsdshortinfo)) return -1;
    if (mockInfoRet <= 0) return mockInfoRet;
    struct icli_proc_bsdshortinfo *s = (struct icli_proc_bsdshortinfo *)buffer;
    s->pbsi_pid = (uint32_t)pid;
    s->pbsi_status = mockStatus;
    return mockInfoRet;
}

int main(void) {
    // 1. Live host check using real proc_listpids + proc_pidinfo.
    pid_t *pids = NULL;
    size_t count = 0;
    pid_t self = getpid();
    expect(icli_list_pids_with(proc_listpids, &pids, &count) == 0 && pids != NULL && count > 0, "live proc_listpids succeeds");
    bool sawSelf = false;
    for (size_t i = 0; i < count; i++) {
        if (pids[i] == self) { sawSelf = true; break; }
    }
    expect(sawSelf, "live proc_listpids includes current pid");
    free(pids);

    struct icli_proc_bsdinfo bsd = {0};
    int got = proc_pidinfo(self, ICLI_PROC_PIDTBSDINFO, 0, &bsd, (int)sizeof(bsd));
    expect(got == (int)sizeof(bsd), "live proc_pidinfo(PROC_PIDTBSDINFO) returns 136 bytes");
    expect((pid_t)bsd.pbi_pid == self, "live pbi_pid matches getpid()");
    expect((pid_t)bsd.pbi_ppid == getppid(), "live pbi_ppid matches getppid()");
    expect(bsd.pbi_uid == geteuid(), "live pbi_uid matches geteuid()");
    size_t nameLen = 0;
    const char *selfName = icli_proc_bsdinfo_name(&bsd, &nameLen);
    expect(selfName && selfName[0] != '\0' && nameLen > 0, "live process name is non-empty");
    expect(icli_process_is_live_with(proc_pidinfo, self), "live current process reports live");

    // 2. Error handling and empty list.
    mockFailErrno = EPERM;
    expect(icli_list_pids_with(mockFailList, &pids, &count) == EPERM && pids == NULL && count == 0, "propagates errno");
    mockFailErrno = 0;
    expect(icli_list_pids_with(mockFailList, &pids, &count) == EIO && pids == NULL && count == 0, "falls back to EIO when errno is 0");
    expect(icli_list_pids_with(NULL, &pids, &count) == ENOSYS, "NULL function returns ENOSYS");
    expect(icli_list_pids_with(mockEmptyList, &pids, &count) == 0 && count == 0, "empty list returns 0 entries");
    free(pids);

    // 3. Buffer growth retry when process count jumps between sizing and read.
    growCalls = 0;
    expect(icli_list_pids_with(mockGrowingList, &pids, &count) == 0 && count == 80 && growCalls == 3, "grows buffer when filled to capacity");
    if (pids && count == 80) {
        expect(pids[0] == 1000 && pids[79] == 1079, "grown buffer preserves all pids");
    }
    free(pids);

    // 4. Name selection: match kinfo_proc.p_comm's 16-byte width using pbi_name,
    // preserving the 16th character that pbi_comm drops and falling back to pbi_comm only when empty.
    struct icli_proc_bsdinfo named = {0};
    memcpy(named.pbi_comm, "sixteencharname", 16);
    memcpy(named.pbi_name, "sixteencharnameX", 17);
    const char *chosen = icli_proc_bsdinfo_name(&named, &nameLen);
    expect(nameLen == 16 && memcmp(chosen, "sixteencharnameX", 16) == 0, "preserves exact 16-character pbi_name");

    memset(&named, 0, sizeof(named));
    memcpy(named.pbi_comm, "com.apple.datam", 16);
    memcpy(named.pbi_name, "com.apple.datamigrator", 23);
    chosen = icli_proc_bsdinfo_name(&named, &nameLen);
    expect(nameLen == 16 && memcmp(chosen, "com.apple.datami", 16) == 0, "caps longer pbi_name at 16 characters");

    memset(&named, 0, sizeof(named));
    memcpy(named.pbi_comm, "SpringBoard", 12);
    memcpy(named.pbi_name, "SpringBoard", 12);
    chosen = icli_proc_bsdinfo_name(&named, &nameLen);
    expect(nameLen == 11 && memcmp(chosen, "SpringBoard", 11) == 0, "keeps shorter pbi_name length intact");

    named.pbi_name[0] = '\0';
    memcpy(named.pbi_comm, "com.apple.datam", 16);
    chosen = icli_proc_bsdinfo_name(&named, &nameLen);
    expect(nameLen == 15 && memcmp(chosen, "com.apple.datam", 15) == 0, "falls back to pbi_comm when pbi_name is empty");

    // 5. Zombie / vanished process detection.
    mockInfoRet = (int)sizeof(struct icli_proc_bsdshortinfo);
    mockStatus = SRUN;
    expect(icli_process_is_live_with(mockPidInfo, 42), "SRUN process is live");
    mockStatus = SZOMB;
    expect(!icli_process_is_live_with(mockPidInfo, 42), "SZOMB process is not live");
    mockInfoRet = 0;
    expect(!icli_process_is_live_with(mockPidInfo, 42), "vanished process is not live");
    mockInfoRet = (int)sizeof(struct icli_proc_bsdshortinfo);
    mockStatus = SRUN;
    expect(!icli_process_is_live_with(mockPidInfo, 0), "pid <= 0 is not live");

    if (failures) return 1;
    puts("process list ABI, retries and liveness: ok");
    return 0;
}
