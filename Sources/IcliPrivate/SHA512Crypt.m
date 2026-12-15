#import "SHA512Crypt.h"
#import <CommonCrypto/CommonDigest.h>
#import <Security/SecRandom.h>

static const char kAlpha[] = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
static void b64(NSMutableString *out, unsigned b2, unsigned b1, unsigned b0, int n) {
    for (unsigned w = (b2 << 16) | (b1 << 8) | b0; n-- > 0; w >>= 6) [out appendFormat:@"%c", kAlpha[w & 0x3f]];
}
char *icli_sha512_crypt(const char *key, const char *salt) {
    if (!key || !salt) return NULL;
    size_t kLen = strlen(key), sLen = MIN(strlen(salt), (size_t)16);
    for (size_t i = 0; i < sLen; i++) if (!strchr(kAlpha, salt[i])) return NULL;
    unsigned char dA[64], dB[64], dP[64], dS[64], dC[64], sBytes[16];
    CC_SHA512_CTX ctx, alt;
#define UPD(c, p, n) CC_SHA512_Update(&(c), (p), (CC_LONG)(n))
    CC_SHA512_Init(&alt); UPD(alt, key, kLen); UPD(alt, salt, sLen); UPD(alt, key, kLen); CC_SHA512_Final(dB, &alt);
    CC_SHA512_Init(&ctx); UPD(ctx, key, kLen); UPD(ctx, salt, sLen);
    for (size_t rem = kLen; rem > 0; rem -= MIN((size_t)64, rem)) UPD(ctx, dB, MIN((size_t)64, rem));
    for (size_t bits = kLen; bits; bits >>= 1) { if (bits & 1) UPD(ctx, dB, 64); else UPD(ctx, key, kLen); }
    CC_SHA512_Final(dA, &ctx);
    CC_SHA512_Init(&alt);
    for (size_t i = 0; i < kLen; i++) UPD(alt, key, kLen);
    CC_SHA512_Final(dP, &alt);
    unsigned char *pBytes = malloc(kLen ?: 1);
    if (!pBytes) return NULL;
    for (size_t i = 0; i < kLen; i += 64) memcpy(pBytes + i, dP, MIN((size_t)64, kLen - i));
    CC_SHA512_Init(&alt);
    for (int i = 0; i < 16 + dA[0]; i++) UPD(alt, salt, sLen);
    CC_SHA512_Final(dS, &alt);
    memcpy(sBytes, dS, sLen); // sLen <= 16 < 64
    memcpy(dC, dA, 64);
    for (int r = 0; r < 5000; r++) {
        CC_SHA512_Init(&ctx);
        if (r & 1) UPD(ctx, pBytes, kLen); else UPD(ctx, dC, 64);
        if (r % 3) UPD(ctx, sBytes, sLen);
        if (r % 7) UPD(ctx, pBytes, kLen);
        if (r & 1) UPD(ctx, dC, 64); else UPD(ctx, pBytes, kLen);
        CC_SHA512_Final(dC, &ctx);
    }
#undef UPD
    free(pBytes);
    NSMutableString *out = [NSMutableString stringWithFormat:@"$6$%.*s$", (int)sLen, salt];
    for (int i = 0, j; i < 21; i++) { j = (i * 22) % 63; b64(out, dC[j], dC[(j + 21) % 63], dC[(j + 42) % 63], 4); }
    b64(out, 0, 0, dC[63], 2);
    return strdup(out.UTF8String);
}
NSString *icli_sha512_crypt_salt(void) {
    unsigned char bytes[16];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) return nil;
    NSMutableString *salt = NSMutableString.new;
    for (int i = 0; i < 16; i++) [salt appendFormat:@"%c", kAlpha[bytes[i] & 0x3f]];
    return salt;
}
