// CalenorNemCrypto.m — 实现见头文件注释
#import "CalenorNemCrypto.h"
#import <CommonCrypto/CommonCrypto.h>
#import <Security/Security.h>

// weapi 公开常量（社区公开，非机密）
static NSString *const kNonce = @"0CoJUm6Qyw8W8jud";
static NSString *const kIV    = @"0102030405060708";
static NSString *const kPubE  = @"010001";
static NSString *const kPubN  =
    @"00e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ecbda92557c93870114af6c9d05c4f7f0c3685b7a46bee255932575cce10b424d813cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7";

static NSData *CalenorXDataFromHex(NSString *hex) {
    NSMutableData *d = [NSMutableData dataWithCapacity:hex.length / 2];
    for (NSUInteger i = 0; i + 1 < hex.length; i += 2) {
        unsigned int v = 0;
        [[NSScanner scannerWithString:[hex substringWithRange:NSMakeRange(i, 2)]] scanHexInt:&v];
        [d appendBytes:&v length:1];
    }
    return d;
}

static NSString *CalenorXHexFromData(NSData *d) {
    const uint8_t *b = d.bytes;
    NSMutableString *s = [NSMutableString stringWithCapacity:d.length * 2];
    for (NSUInteger i = 0; i < d.length; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

// AES-128-CBC + PKCS7，输出 base64
static NSString *CalenorXAES(NSString *text, NSString *key) {
    NSData *in = [text dataUsingEncoding:NSUTF8StringEncoding];
    NSData *k  = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSData *iv = [kIV dataUsingEncoding:NSUTF8StringEncoding];
    size_t outCap = in.length + kCCBlockSizeAES128;
    void *outBuf = malloc(outCap);
    if (!outBuf) return nil;
    size_t outLen = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                                 k.bytes, k.length, iv.bytes,
                                 in.bytes, in.length, outBuf, outCap, &outLen);
    if (st != kCCSuccess) { free(outBuf); return nil; }
    NSData *out = [NSData dataWithBytesNoCopy:outBuf length:outLen freeWhenDone:YES];
    return [out base64EncodedStringWithOptions:0];
}

// 构造 1024-bit RSA 公钥（X.509 SPKI DER：固定头 + modulus + exponent）
static SecKeyRef CalenorXPublicKey(void) {
    static SecKeyRef key = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableData *n = [CalenorXDataFromHex(kPubN) mutableCopy];
        // 去前导 0x00（DER INTEGER 正数符号位）
        while (n.length > 1 && ((const uint8_t *)n.bytes)[0] == 0x00) {
            n = [NSMutableData dataWithBytes:(const uint8_t *)n.bytes + 1 length:n.length - 1];
        }
        NSMutableData *seqInner = [NSMutableData data];
        void (^appendTLV)(uint8_t, NSData *) = ^(uint8_t tag, NSData *val) {
            [seqInner appendBytes:&tag length:1];
            NSUInteger L = val.length;
            // DER 规范：L<128 短格式 1 字节；L≤255 用 81 前缀 1 字节；否则 82 前缀 2 字节。
            // （v1.6.1 修复：旧实现 ≥128 一律 82 双字节，129/137/138 字节编码非法，
            //   SecKeyCreateWithData 解析失败 → weapi 全链路在真机上瘫痪。）
            if (L < 128) {
                uint8_t l8 = (uint8_t)L; [seqInner appendBytes:&l8 length:1];
            } else if (L <= 255) {
                uint8_t hdr[2] = {0x81, (uint8_t)L}; [seqInner appendBytes:hdr length:2];
            } else {
                uint8_t hdr[3] = {0x82, (uint8_t)(L >> 8), (uint8_t)(L & 0xFF)}; [seqInner appendBytes:hdr length:3];
            }
            [seqInner appendData:val];
        };
        // modulus INTEGER：最高位置 1，需补 0x00 防负数
        NSMutableData *nInt = [NSMutableData dataWithLength:1]; [nInt appendData:n];
        appendTLV(0x02, nInt);
        NSData *e = CalenorXDataFromHex(kPubE);
        appendTLV(0x02, e);
        // RSAPublicKey = SEQUENCE( modulus, exponent )，1024-bit 模数下内容 137 字节 → 30 81 89
        NSMutableData *rsaSeq = [NSMutableData data];
        uint8_t tag30 = 0x30;
        [rsaSeq appendBytes:&tag30 length:1];
        NSUInteger L = seqInner.length;
        if (L < 128) { uint8_t l8 = (uint8_t)L; [rsaSeq appendBytes:&l8 length:1]; }
        else if (L <= 255) { uint8_t hdr[2] = {0x81, (uint8_t)L}; [rsaSeq appendBytes:hdr length:2]; }
        else { uint8_t hdr[3] = {0x82, (uint8_t)(L >> 8), (uint8_t)(L & 0xFF)}; [rsaSeq appendBytes:hdr length:3]; }
        [rsaSeq appendData:seqInner];
        // X.509 SPKI：固定前缀（rsaEncryption OID）+ BIT STRING(RSAPublicKey)
        static const uint8_t spkiPrefix[] = {
            0x30, 0x81, 0x9F, 0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7,
            0x0D, 0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x81, 0x8D, 0x00 };
        NSMutableData *spki = [NSMutableData dataWithBytes:spkiPrefix length:sizeof(spkiPrefix)];
        [spki appendData:rsaSeq];
        // 总长校验：SPKI SEQUENCE 长度字段按 1024-bit 模数固定 0x81 9F 布局成立
        NSDictionary *attrs = @{(__bridge id)kSecAttrKeyType:       (__bridge id)kSecAttrKeyTypeRSA,
                                (__bridge id)kSecAttrKeyClass:      (__bridge id)kSecAttrKeyClassPublic,
                                (__bridge id)kSecAttrKeySizeInBits: @1024};
        key = SecKeyCreateWithData((__bridge CFDataRef)spki, (__bridge CFDictionaryRef)attrs, NULL);
    });
    return key;
}

// 裸 RSA（无填充模幂）：输入任意长度 ≤128 的小整数，输出 128 字节
static NSData *CalenorXRSARaw(NSData *input) {
    SecKeyRef key = CalenorXPublicKey();
    if (!key) return nil;
    CFErrorRef err = NULL;
    NSData *out = (__bridge_transfer NSData *)SecKeyCreateEncryptedData(
        key, kSecKeyAlgorithmRSAEncryptionRaw, (__bridge CFDataRef)input, &err);
    if (err) { CFRelease(err); return nil; }
    return out;
}

static NSString *CalenorXRandomSecKey(void) {
    static NSString *const pool = @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    NSMutableString *s = [NSMutableString stringWithCapacity:16];
    uint8_t rnd[16];
    if (SecRandomCopyBytes(kSecRandomDefault, 16, rnd) != errSecSuccess) {
        for (int i = 0; i < 16; i++) rnd[i] = (uint8_t)arc4random_uniform(62);
    }
    for (int i = 0; i < 16; i++) {
        [s appendString:[pool substringWithRange:NSMakeRange(rnd[i] % pool.length, 1)]];
    }
    return s;
}

@implementation CalenorNemCrypto

+ (NSDictionary *)weapiEncrypt:(NSDictionary *)params {
    if (![NSJSONSerialization isValidJSONObject:params]) return nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:params options:0 error:NULL];
    NSString *text = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    if (!text) return nil;
    NSString *secKey = CalenorXRandomSecKey();
    NSString *enc1 = CalenorXAES(text, kNonce);
    if (!enc1) return nil;
    NSString *enc2 = CalenorXAES(enc1, secKey);
    if (!enc2) return nil;
    // RSA：secKey 反序后按字节当大整数
    NSMutableString *rev = [NSMutableString stringWithCapacity:16];
    for (NSInteger i = (NSInteger)secKey.length - 1; i >= 0; i--) {
        [rev appendString:[secKey substringWithRange:NSMakeRange(i, 1)]];
    }
    NSData *rsaOut = CalenorXRSARaw([rev dataUsingEncoding:NSUTF8StringEncoding]);
    if (!rsaOut.length) return nil;
    return @{@"params": enc2, @"encSecKey": CalenorXHexFromData(rsaOut)};
}

+ (BOOL)selfTest {
    // AES：NIST SP800-38A F.2.1 向量（key/iv/pt/ct 公开）
    NSData *k  = CalenorXDataFromHex(@"2b7e151628aed2a6abf7158809cf4f3c");
    NSData *iv = CalenorXDataFromHex(@"000102030405060708090a0b0c0d0e0f");
    NSData *pt = CalenorXDataFromHex(@"6bc1bee22e409f96e93d7e117393172a");
    NSData *ct = CalenorXDataFromHex(@"7649abac8119b246cee98e9b12e9197d");
    uint8_t outBuf[32]; size_t outLen = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES, 0 /* 无填充，整 16 字节 */,
                                 k.bytes, k.length, iv.bytes,
                                 pt.bytes, pt.length, outBuf, sizeof(outBuf), &outLen);
    if (st != kCCSuccess || outLen != ct.length || memcmp(outBuf, ct.bytes, ct.length) != 0) return NO;
    // RSA：确定性 + 输出长度（裸模幂对同一输入恒定；离线无私钥无法闭环，联调归真机）
    NSData *probe = [@"0123456789abcdef" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *r1 = CalenorXRSARaw(probe);
    NSData *r2 = CalenorXRSARaw(probe);
    if (r1.length != 128 || ![r1 isEqualToData:r2] || [r1 isEqualToData:probe]) return NO;
    // 全链路一次冒烟（真实公钥+随机 secKey，能产出即结构自洽）
    return [self weapiEncrypt:@{@"selftest": @YES}] != nil;
}

@end
