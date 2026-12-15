#import "SHA512Crypt.h"
#include <stdio.h>
#include <stdlib.h>

static int failures;
#define CHECK(c, ...) do { if (!(c)) { fputs("FAIL: ", stderr); fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); failures++; } } while (0)
static NSString *hashed(const char *k, const char *s) { char *h = icli_sha512_crypt(k, s); NSString *r = h ? @(h) : nil; free(h); return r; }

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc != 2) { fprintf(stderr, "usage: sha512-crypt-tests <vectors.json>\n"); return 64; }
        NSArray<NSDictionary *> *vectors = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:@(argv[1])] options:0 error:nil];
        CHECK(vectors.count > 0, "vectors.json has no vectors");
        for (NSDictionary *v in vectors) {
            NSString *h = hashed([v[@"key"] UTF8String], [v[@"salt"] UTF8String]);
            CHECK([h isEqualToString:v[@"hash"]], "salt %s: got %s, expected %s", [v[@"salt"] UTF8String], h.UTF8String, [v[@"hash"] UTF8String]);
        }
        const char *bad[][2] = {{NULL, "salt"}, {"key", NULL}, {"key", "has$dollar"}, {"key", "has space"}};
        for (int i = 0; i < 4; i++) CHECK(hashed(bad[i][0], bad[i][1]) == nil, "invalid input %d hashed", i);
        NSCharacterSet *outside = [NSCharacterSet characterSetWithCharactersInString:@"./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"].invertedSet;
        NSString *salt = icli_sha512_crypt_salt(), *h = hashed("alpine", salt.UTF8String);
        NSString *pat = [NSString stringWithFormat:@"^\\$6\\$%@\\$[./0-9A-Za-z]{86}$", salt];
        CHECK(salt.length == 16 && [salt rangeOfCharacterFromSet:outside].location == NSNotFound, "bad salt: %s", salt.UTF8String);
        CHECK(![salt isEqualToString:icli_sha512_crypt_salt()], "two generated salts matched");
        CHECK(h && [h rangeOfString:pat options:NSRegularExpressionSearch].location == 0, "malformed hash: %s", h.UTF8String ?: "(null)");
        if (failures) return 1;
        printf("sha512 crypt: %lu known answers, invalid input and generated salts\n", (unsigned long)vectors.count);
        return 0;
    }
}
