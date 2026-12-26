#include "IcliSystemPrivate.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures;
static void check(int ok, const char *msg) { if (!ok) { fprintf(stderr, "FAIL: %s\n", msg); failures++; } }
static int finds(const char *parent, const char *expected) {
    char *found = icli_roothide_root_in(parent);
    int same = expected ? found && strcmp(found, expected) == 0 : found == NULL;
    free(found); return same;
}
static int changed(const char *path, struct timespec *seen) {
    struct timespec was = *seen;
    *seen = icli_folder_changed(path);
    return was.tv_sec != seen->tv_sec || was.tv_nsec != seen->tv_nsec;
}
#define JOIN(v, name) char v[128]; snprintf(v, sizeof v, "%s/%s", parent, name)

int main(void) {
    const char *good[] = {".jbroot-0123456789ABCDEF", ".jbroot-000114514191980C", ".jbroot-fedcba9876543210"};
    const char *bad[] = {".jbroot-0001145141919810", ".jbroot-0123456789ABCDE", ".jbroot-0123456789ABCDEF0",
                         ".jbroot-0x23456789ABCDEF", ".jbroot", "jbroot-0123456789ABCDEF", NULL};
    for (size_t i = 0; i < 3; i++) check(icli_roothide_root_name(good[i]), good[i]);
    for (size_t i = 0; i < 7; i++) check(!icli_roothide_root_name(bad[i]), bad[i] ? bad[i] : "NULL");
    char parent[] = "/tmp/icli-roothide-root.XXXXXX";
    if (!mkdtemp(parent)) abort();
    JOIN(root, ".jbroot-0123456789ABCDEF"); JOIN(other, ".jbroot-000114514191980C");
    JOIN(unchecked, ".jbroot-0001145141919810"); JOIN(container, "5F2B1C0A-0000-4000-8000-000000000000"); JOIN(missing, "missing");
    check(finds(parent, NULL) && finds(missing, NULL) && finds(NULL, NULL), "empty/missing/NULL holds no root");
    mkdir(container, 0755); mkdir(unchecked, 0755); check(finds(parent, NULL), "container/bad check byte");
    FILE *f = fopen(root, "w"); if (f) fclose(f); check(finds(parent, NULL), "file is not a root"); unlink(root);
    symlink(container, root); check(finds(parent, NULL), "symlink is not a root"); unlink(root);
    struct timespec seen = {0};
    check(!changed(missing, &seen) && !changed(NULL, &seen), "missing/NULL never changes");
    check(changed(parent, &seen) && !changed(parent, &seen), "a folder nobody touches does not change");
    mkdir(root, 0755); check(finds(parent, root), "single root found");
    check(changed(parent, &seen) && !changed(parent, &seen), "a new root changes its folder once");
    JOIN(inside, ".jbroot-0123456789ABCDEF/var"); mkdir(inside, 0755); rmdir(inside);
    check(!changed(parent, &seen), "what is made in a root does not");
    mkdir(other, 0755); check(finds(parent, NULL), "two roots rejected");
    rmdir(other); check(finds(parent, root), "single root found again");
    check(changed(parent, &seen), "a root that left does");
    rmdir(root); rmdir(unchecked); rmdir(container); rmdir(parent);
    if (failures) return 1;
    puts("RootHide root: all checks passed");
    return 0;
}
