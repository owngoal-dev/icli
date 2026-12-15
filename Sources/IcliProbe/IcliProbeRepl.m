#import "IcliProbe.h"
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static bool is_word(char c) {
    return c == '_' || c == '$' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
}

static bool regex_starts(const char *src, const char *last) {
    if (!last) return true;
    if (strchr(")]}'\"`", *last)) return false;
    if (!is_word(*last)) return true;
    const char *start = last;
    while (start > src && is_word(start[-1])) start--;
    size_t len = (size_t)(last + 1 - start);
    static const char *const kw[] = {"return", "typeof", "case", "in", "of", "new", "delete",
                                     "do", "else", "void", "instanceof", "yield", "await", "throw"};
    for (size_t i = 0; i < sizeof(kw) / sizeof(*kw); i++) if (strlen(kw[i]) == len && strncmp(start, kw[i], len) == 0) return true;
    return false;
}

static const char *after_regex(const char *slash) {
    bool in_class = false;
    for (const char *p = slash + 1; *p && *p != '\n'; p++) {
        if (*p == '\\') { if (!p[1] || p[1] == '\n') return NULL; p++; }
        else if (in_class) { if (*p == ']') in_class = false; }
        else if (*p == '[') in_class = true;
        else if (*p == '/') return p + 1;
    }
    return NULL;
}

// Non-static for Tests/Probe/main.m; not part of the public header.
bool icli_probe_source_is_incomplete(const char *src) {
    if (!src) return false;
    int depth = 0; char quote = '\0'; bool comment = false; const char *last = NULL;
    for (const char *p = src; *p; p++) {
        char c = *p;
        if (comment) { if (c == '*' && p[1] == '/') { comment = false; last = ++p; } continue; }
        if (quote) {
            if (c == '\\' && p[1]) p++; else if (c == quote) { quote = '\0'; last = p; }
            continue;
        }
        if (c == '\'' || c == '"' || c == '`') quote = c;
        else if (c == '/' && p[1] == '*') { comment = true; p++; continue; }
        else if (c == '/' && p[1] == '/') { while (p[1] && p[1] != '\n') p++; continue; }
        else if (c == '/' && regex_starts(src, last)) {
            const char *after = after_regex(p);
            if (after) { last = p = after - 1; continue; }
        } else if (c == '(' || c == '[' || c == '{') depth++;
        else if ((c == ')' || c == ']' || c == '}') && depth > 0) depth--;
        if (!strchr(" \t\n\r", c)) last = p;
    }
    // Only template literals may span lines in JS; unclosed quotes are left to the parser.
    return depth > 0 || comment || quote == '`';
}

static volatile sig_atomic_t g_interrupted, g_in_editor;
static sigjmp_buf g_editor_exit;
static char *(*g_readline)(const char *);
static void (*g_add_history)(const char *);

// libedit's readline swallows ^C; jump out and let the next readline call reset terminal state.
static void note_interrupt(int sig) {
    (void)sig; g_interrupted = 1;
    if (g_in_editor) siglongjmp(g_editor_exit, 1);
}

static char *read_line(const char *prompt, bool *interrupted) {
    *interrupted = false; g_interrupted = 0;
    if (g_readline) {
        if (sigsetjmp(g_editor_exit, 1)) { g_in_editor = 0; *interrupted = true; return NULL; }
        g_in_editor = 1;
        char *line = g_readline(prompt);
        g_in_editor = 0;
        if (line && *line && g_add_history) g_add_history(line);
        return line;
    }
    fputs(prompt, stdout); fflush(stdout);
    char buf[4096];
    if (!fgets(buf, sizeof buf, stdin)) {
        if (g_interrupted) { *interrupted = true; clearerr(stdin); }
        return NULL;
    }
    size_t len = strlen(buf);
    while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) buf[--len] = '\0';
    return strdup(buf);
}

static const char *kHelp =
    "icli probe. Everything here runs inline, in this process.\n"
    "\n"
    "  ObjC.use('NSProcessInfo')      a class; call its methods by name\n"
    "  ObjC.classes.NSFileManager     the same, by property\n"
    "  obj.setValue_forKey_(v, k)     an underscore stands for a colon\n"
    "  obj['setValue:forKey:'](v, k)  or write the selector out\n"
    "  obj.$value   obj.$class        a collection as plain JSON; its class\n"
    "  api('svc.list', {})            an icli capability, in process\n"
    "  fs.ls / read / write / stat    files, with this process's access\n"
    "  console.log, print, sleep(ms)  output and waiting\n"
    "  .exit  .help                   leave, or print this again\n"
    "  ^C                             abandon a half-finished statement;\n"
    "                                 while one runs, it ends this process\n";

int icli_probe_repl(void) {
    // Initialize before printing the banner so missing JSC or prelude errors surface immediately.
    char *err = NULL, *started = icli_probe_evaluate("1", &err, NULL);
    if (!started) { fprintf(stderr, "%s\n", err ?: "The probe could not start"); free(err); return 70; }
    free(started);
    void *lib = dlopen("/usr/lib/libedit.3.dylib", RTLD_LAZY | RTLD_LOCAL)
             ?: dlopen("libedit.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (lib && (g_readline = dlsym(lib, "readline"))) g_add_history = dlsym(lib, "add_history");
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    printf("icli probe on %ld.%ld.%ld, pid %d. .help for what is here.\n",
           (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion, getpid());
    fflush(stdout);
    // Catch ^C only while reading a line; during inline eval it keeps the host's disposition.
    struct sigaction note = {.sa_handler = note_interrupt}, prev;
    sigemptyset(&note.sa_mask);
    NSMutableString *pending = [NSMutableString string];
    for (;;) {
        sigaction(SIGINT, &note, &prev);
        bool interrupted = false;
        char *line = read_line(pending.length ? "   ... " : "probe> ", &interrupted);
        sigaction(SIGINT, &prev, NULL);
        if (interrupted) { [pending setString:@""]; fputs("\n", stdout); continue; }
        if (!line) break;
        NSString *text = @(line); free(line);
        if (!pending.length) {
            NSString *cmd = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if ([cmd isEqualToString:@".exit"] || [cmd isEqualToString:@".quit"]) break;
            if ([cmd isEqualToString:@".help"]) { fputs(kHelp, stdout); fflush(stdout); continue; }
            if (!cmd.length) continue;
        }
        [pending appendFormat:@"%@\n", text ?: @""];
        if (icli_probe_source_is_incomplete(pending.UTF8String)) continue;
        char *eval_err = NULL, *res = icli_probe_evaluate(pending.UTF8String, &eval_err, NULL);
        [pending setString:@""];
        if (res) { if (strcmp(res, "undefined") != 0) printf("%s\n", res); free(res); }
        else { fprintf(stderr, "%s\n", eval_err ?: "Unknown error"); free(eval_err); }
        fflush(stdout); fflush(stderr);
    }
    return 0;
}
