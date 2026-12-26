#include "IcliSystemPrivate.h"
#include <ctype.h>
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

// `.jbroot-<16 hex>` where the low byte equals the XOR of the upper seven bytes.
bool icli_roothide_root_name(const char *name) {
    if (!name || strncmp(name, ".jbroot-", 8) != 0) return false;
    const char *d = name + 8;
    for (int i = 0; i < 16; i++) if (!isxdigit((unsigned char)d[i])) return false;
    if (d[16]) return false;
    uint64_t v = strtoull(d, NULL, 16);
    uint8_t check = 0;
    for (int s = 8; s < 64; s += 8) check ^= (uint8_t)(v >> s);
    return check == (uint8_t)v;
}

// Unique real (non-symlink) RootHide root directory in `parent`, or NULL.
char *icli_roothide_root_in(const char *parent) {
    DIR *dir = parent ? opendir(parent) : NULL;
    if (!dir) return NULL;
    char *found = NULL;
    int count = 0;
    for (struct dirent *e; (e = readdir(dir));) {
        char *path = NULL;
        struct stat st;
        if (!icli_roothide_root_name(e->d_name) || asprintf(&path, "%s/%s", parent, e->d_name) < 0) continue;
        if (lstat(path, &st) == 0 && S_ISDIR(st.st_mode) && count++ == 0) found = path;
        else free(path);
    }
    closedir(dir);
    if (count != 1) { free(found); return NULL; }
    return found;
}

// When something last came to or left the folder; zero if there is no such folder.
struct timespec icli_folder_changed(const char *path) {
    struct stat st;
    return path && stat(path, &st) == 0 ? st.st_mtimespec : (struct timespec){0};
}
