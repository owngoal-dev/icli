// Debian version parsing and comparison with dpkg semantics (ASCII-only, '~' sorts first).
#include "IcliPrivate.h"
#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

typedef struct { const char *s; size_t n; } Part;
typedef struct { unsigned int epoch; Part upstream, revision; } Ver;

static int sign(int v) { return (v > 0) - (v < 0); }
static int isBlank(unsigned char c) { return c == ' ' || c == '\t'; }
static int isDigit(unsigned char c) { return c >= '0' && c <= '9'; }
static int isAlpha(unsigned char c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'); }
static unsigned char at(Part p, size_t i) { return i < p.n ? (unsigned char)p.s[i] : '\0'; }
static int order(unsigned char c) { return isDigit(c) || !c ? 0 : isAlpha(c) ? c : c == '~' ? -1 : c + 256; }
static int validChars(Part p, size_t start, const char *extra) {
    for (size_t i = start; i < p.n; i++) {
        unsigned char c = at(p, i);
        if (!isDigit(c) && !isAlpha(c) && !strchr(extra, c)) return 0;
    }
    return 1;
}
static int parseVersion(const char *s, Ver *v) {
    if (!s) return 0; while (isBlank((unsigned char)*s)) s++;
    const char *end = s; while (*end && !isBlank((unsigned char)*end)) end++;
    if (end == s) return 0;
    for (const char *t = end; *t; t++) if (!isBlank((unsigned char)*t)) return 0;
    Part rem = {s, (size_t)(end - s)};
    const char *col = memchr(rem.s, ':', rem.n);
    v->epoch = 0;
    if (col) {
        char *epEnd = NULL; errno = 0; long ep = strtol(s, &epEnd, 10);
        if (epEnd == s || epEnd != col || ep < 0 || ep > INT_MAX || errno == ERANGE || col + 1 == end) return 0;
        v->epoch = (unsigned int)ep;
        rem = (Part){col + 1, (size_t)(end - col - 1)};
    }
    size_t hy = rem.n;
    while (hy > 0 && rem.s[hy - 1] != '-') hy--;
    if (hy == rem.n) return 0;
    v->upstream = hy ? (Part){rem.s, hy - 1} : rem;
    v->revision = hy ? (Part){rem.s + hy, rem.n - hy} : (Part){rem.s + rem.n, 0};
    return v->upstream.n > 0 && isDigit(at(v->upstream, 0))
        && validChars(v->upstream, 1, ".-+~:") && validChars(v->revision, 0, ".+~");
}
static int compareParts(Part a, Part b) {
    for (size_t l = 0, r = 0; l < a.n || r < b.n; ) {
        int diff = 0;
        unsigned char lc = at(a, l), rc = at(b, r);
        while ((lc && !isDigit(lc)) || (rc && !isDigit(rc))) {
            int d = order(lc) - order(rc);
            if (d) return sign(d);
            lc = at(a, ++l); rc = at(b, ++r);
        }
        while (lc == '0') lc = at(a, ++l);
        while (rc == '0') rc = at(b, ++r);
        while (isDigit(lc) && isDigit(rc)) { if (!diff) diff = lc - rc; lc = at(a, ++l); rc = at(b, ++r); }
        if (isDigit(lc) || isDigit(rc)) return isDigit(lc) ? 1 : -1;
        if (diff) return sign(diff);
    }
    return 0;
}
int icli_compare_debian_versions(const char *left, const char *right, int *comparison) {
    Ver a, b;
    if (!comparison || !parseVersion(left, &a) || !parseVersion(right, &b)) return 0;
    int c = a.epoch != b.epoch ? (a.epoch > b.epoch ? 1 : -1) : compareParts(a.upstream, b.upstream);
    *comparison = c ? c : compareParts(a.revision, b.revision);
    return 1;
}
