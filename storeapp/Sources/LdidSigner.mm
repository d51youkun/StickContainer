//
//  LdidSigner.mm
//  StickStore (integrated store)
//
//  See LdidSigner.h. The ldid sources are fetched in CI from
//  SideStore/ldid (pinned) into Vendor/ldid and compiled into
//  this translation unit, the same way AltSign and SideStore
//  embed ldid. libplist (ldid's plist parser) is compiled from
//  Vendor/ldid/libplist-src. OpenSSL is AltSign's own 1.0.2
//  copy (AltOpenSSL.framework, the single copy embedded in
//  the host app), so the .p12 handling below is byte-compatible
//  with the certificate AltSign created.
//

#import "LdidSigner.h"

#import <AltSign/ALTApplication.h>
#import <AltSign/ALTCertificate.h>
#import <AltSign/ALTProvisioningProfile.h>

#include <string>

#include <openssl/pkcs12.h>
#include <openssl/pem.h>

// ldid is a single-file implementation with a CLI main();
// rename it away like AltSign's alt_ldid.cpp does.
#define main ldid_main
#include "ldid.cpp"
#undef main

namespace {

NSError *LdidError(NSString *message)
{
    return [NSError errorWithDomain:@"StickContainer"
                               code:-40
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

/// Port of ALTSigner's CertificatesContent: extract key +
/// certificate from the ALTCertificate .p12 (empty password),
/// add the Apple chain from apple.pem, and re-pack as a .p12
/// with empty password for ldid. Returns empty string and
/// sets `error` on failure (ALTSigner ignored these failures;
/// a signing failure must say why).
std::string CertificatesContent(ALTCertificate *altCertificate, NSError **error)
{
    NSData *altCertificateP12Data = [altCertificate p12Data];
    if (altCertificateP12Data.length == 0)
    {
        if (error) *error = LdidError(@"証明書データ（.p12）が空です。サインインし直してから、もう一度お試しください。");
        return std::string();
    }

    // apple.pem ships in the store bundle (packaging copies it
    // there), the host app bundle and AltSign.framework; check
    // each so signing works in every process context.
    NSURL *pemURL = [[NSBundle bundleForClass:[LdidSigner class]] URLForResource:@"apple" withExtension:@"pem"];
    if (pemURL == nil)
    {
        pemURL = [[NSBundle mainBundle] URLForResource:@"apple" withExtension:@"pem"];
    }
    if (pemURL == nil)
    {
        NSURL *frameworksURL = [[[NSBundle mainBundle] bundleURL] URLByAppendingPathComponent:@"Frameworks"];
        pemURL = [frameworksURL URLByAppendingPathComponent:@"AltSign.framework/apple.pem"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:pemURL.path])
        {
            pemURL = nil;
        }
    }
    if (pemURL == nil)
    {
        if (error) *error = LdidError(@"署名に必要な apple.pem が見つかりませんでした。");
        return std::string();
    }

    BIO *inputP12Buffer = BIO_new(BIO_s_mem());
    BIO_write(inputP12Buffer, altCertificateP12Data.bytes, (int)altCertificateP12Data.length);
    auto inputP12 = d2i_PKCS12_bio(inputP12Buffer, NULL);
    BIO_free(inputP12Buffer);
    if (inputP12 == NULL)
    {
        if (error) *error = LdidError(@"証明書（.p12）を読み取れませんでした。");
        return std::string();
    }

    EVP_PKEY *key = NULL;
    X509 *certificate = NULL;
    int parsed = PKCS12_parse(inputP12, "", &key, &certificate, NULL);
    PKCS12_free(inputP12);
    if (!parsed || key == NULL || certificate == NULL)
    {
        if (key) EVP_PKEY_free(key);
        if (certificate) X509_free(certificate);
        if (error) *error = LdidError(@"証明書（.p12）の秘密鍵を取り出せませんでした。");
        return std::string();
    }

    FILE *pemFile = fopen(pemURL.path.fileSystemRepresentation, "r");
    if (pemFile == NULL)
    {
        EVP_PKEY_free(key);
        X509_free(certificate);
        if (error) *error = LdidError(@"署名に必要な apple.pem を開けませんでした。");
        return std::string();
    }
    auto *certificates = sk_X509_new(NULL);
    while (auto chainCertificate = PEM_read_X509(pemFile, NULL, NULL, NULL))
    {
        sk_X509_push(certificates, chainCertificate);
    }
    fclose(pemFile);

    char emptyString[] = "";
    auto outputP12 = PKCS12_create(emptyString, emptyString, key, certificate, certificates, 0, 0, 0, 0, 0);
    EVP_PKEY_free(key);
    X509_free(certificate);
    sk_X509_pop_free(certificates, X509_free);
    if (outputP12 == NULL)
    {
        if (error) *error = LdidError(@"署名用証明書（.p12）を作成できませんでした。");
        return std::string();
    }

    BIO *outputP12Buffer = BIO_new(BIO_s_mem());
    i2d_PKCS12_bio(outputP12Buffer, outputP12);
    PKCS12_free(outputP12);

    char *buffer = NULL;
    long size = BIO_get_mem_data(outputP12Buffer, &buffer);
    std::string output(buffer, (size_t)size);
    BIO_free(outputP12Buffer);
    return output;
}

struct ProgressAdapter : ldid::Progress {
    void operator()(const std::string &) const override {}
    void operator()(double) const override {}
};

/// Path key for the entitlements map (9.5.8). ldid reports
/// bundle roots with a trailing slash ("PlugIns/X.appex/"),
/// while ALTApplication fileURLs usually carry none, so a
/// raw path key can miss — and a miss makes ldid fall back
/// to whatever entitlements the binary already carried
/// (for the host's extensions: the CI placeholder team
/// AAAAA11111). installd accepts such a bundle, but
/// SpringBoard refuses it at launch (black screen). Strip
/// trailing slashes on BOTH the store and lookup sides.
NSString *StandardizedBundlePath(NSString *path)
{
    while (path.length > 1 && [path hasSuffix:@"/"])
    {
        path = [path substringToIndex:path.length - 1];
    }
    return path;
}

/// Whether `pattern` (which may contain `*` wildcards, as
/// in a provisioning profile's application-identifier or
/// keychain-access-groups) matches `value`. Each `*` matches
/// any run of characters, including none.
BOOL WildcardStringMatches(NSString *pattern, NSString *value)
{
    if (![pattern containsString:@"*"])
    {
        return [pattern isEqualToString:value];
    }
    NSArray<NSString *> *parts = [pattern componentsSeparatedByString:@"*"];
    NSUInteger position = 0;
    for (NSUInteger i = 0; i < parts.count; i++)
    {
        NSString *part = parts[i];
        if (part.length == 0)
        {
            continue;
        }
        if (i == 0)
        {
            if (![value hasPrefix:part])
            {
                return NO;
            }
            position = part.length;
        }
        else if (i == parts.count - 1 && ![pattern hasSuffix:@"*"])
        {
            if (![value hasSuffix:part] || value.length - part.length < position)
            {
                return NO;
            }
            position = value.length;
        }
        else
        {
            NSRange range = [value rangeOfString:part options:0 range:NSMakeRange(position, value.length - position)];
            if (range.location == NSNotFound)
            {
                return NO;
            }
            position = range.location + range.length;
        }
    }
    return YES;
}

/// The entitlements to sign one bundle with (9.6.1). For a
/// profile granted for exactly this bundle these are the
/// profile's own. When the profile's application-identifier
/// does not name this bundle — a wildcard grant ("TEAM.*",
/// the shape E-Sign certificate pairs commonly ship) or a
/// single explicit profile being applied to an extension —
/// the application-identifier is concretized to
/// "TEAM.<bundleID>" for this bundle. Every other value is
/// used verbatim, exactly as the profile grants it.
NSDictionary *EffectiveEntitlements(ALTProvisioningProfile *profile, NSString *bundleID)
{
    NSMutableDictionary *entitlements = [profile.entitlements mutableCopy] ?: [NSMutableDictionary dictionary];
    id appIDObject = [entitlements objectForKey:@"application-identifier"];
    if ([appIDObject isKindOfClass:[NSString class]])
    {
        NSString *granted = (NSString *)appIDObject;
        NSString *teamPrefix = [NSString stringWithFormat:@"%@.", profile.teamIdentifier];
        NSString *grantedBundle = [granted hasPrefix:teamPrefix] ? [granted substringFromIndex:teamPrefix.length] : granted;
        if (![grantedBundle isEqualToString:bundleID])
        {
            entitlements[@"application-identifier"] = [teamPrefix stringByAppendingString:bundleID];
        }
    }
    return entitlements;
}

/// Whether the value a profile grants covers the value that
/// was actually signed (9.6.1). Strings may be covered by a
/// wildcard pattern in the profile; arrays are covered
/// element-by-element; dictionaries recurse; everything
/// else must be equal.
BOOL EntitlementValueCovers(id profileValue, id signedValue)
{
    if ([profileValue isKindOfClass:[NSString class]] && [signedValue isKindOfClass:[NSString class]])
    {
        return WildcardStringMatches((NSString *)profileValue, (NSString *)signedValue);
    }
    if ([profileValue isKindOfClass:[NSArray class]] && [signedValue isKindOfClass:[NSArray class]])
    {
        for (id signedElement in (NSArray *)signedValue)
        {
            BOOL covered = NO;
            for (id profileElement in (NSArray *)profileValue)
            {
                if (EntitlementValueCovers(profileElement, signedElement))
                {
                    covered = YES;
                    break;
                }
            }
            if (!covered)
            {
                return NO;
            }
        }
        return YES;
    }
    if ([profileValue isKindOfClass:[NSDictionary class]] && [signedValue isKindOfClass:[NSDictionary class]])
    {
        NSDictionary *profileDict = (NSDictionary *)profileValue;
        NSDictionary *signedDict = (NSDictionary *)signedValue;
        for (id key in signedDict)
        {
            id profileSub = [profileDict objectForKey:key];
            if (profileSub == nil || !EntitlementValueCovers(profileSub, signedDict[key]))
            {
                return NO;
            }
        }
        return YES;
    }
    return [profileValue isEqual:signedValue];
}

// MARK: - DER entitlements (9.6.1)
//
// ldid emits a DER-encoded copy of the entitlements next to
// the XML copy (superblob slot 7), and the kernel validates
// the DER copy, so verification decodes it and compares it
// with the XML dictionary. The encoding is the one ldid's
// der() produces: dict = SET (0x31) of SEQUENCE entries
// {UTF8String key, value}, array = SEQUENCE (0x30),
// string = UTF8String (0x0c), bool = BOOLEAN (0x01),
// integer = INTEGER (0x02), data = OCTET STRING (0x04).

struct DERReader {
    const uint8_t *cursor = nullptr;
    const uint8_t *end = nullptr;
    bool failed = false;

    bool ReadByte(uint8_t &out)
    {
        if (cursor >= end)
        {
            failed = true;
            return false;
        }
        out = *cursor++;
        return true;
    }

    bool ReadLength(NSUInteger &out)
    {
        uint8_t first = 0;
        if (!ReadByte(first))
        {
            return false;
        }
        if (first < 0x80)
        {
            out = first;
            return true;
        }
        unsigned count = first & 0x7f;
        if (count == 0 || count > 4)
        {
            failed = true;
            return false;
        }
        NSUInteger value = 0;
        for (unsigned i = 0; i < count; i++)
        {
            uint8_t byte = 0;
            if (!ReadByte(byte))
            {
                return false;
            }
            value = (value << 8) | byte;
        }
        out = value;
        return true;
    }

    // Reads one TLV; on success `content` spans the value
    // bytes and this reader is positioned past them.
    bool ReadTLV(uint8_t &tag, DERReader &content)
    {
        if (!ReadByte(tag))
        {
            return false;
        }
        NSUInteger length = 0;
        if (!ReadLength(length))
        {
            return false;
        }
        if ((NSUInteger)(end - cursor) < length)
        {
            failed = true;
            return false;
        }
        content.cursor = cursor;
        content.end = cursor + length;
        cursor += length;
        return true;
    }
};

id DERDecodeValue(DERReader &reader, unsigned depth)
{
    if (depth > 32)
    {
        reader.failed = true;
        return nil;
    }
    uint8_t tag = 0;
    DERReader content;
    if (!reader.ReadTLV(tag, content))
    {
        reader.failed = true;
        return nil;
    }
    switch (tag)
    {
        case 0x01: // BOOLEAN
        {
            if (content.end - content.cursor != 1)
            {
                reader.failed = true;
                return nil;
            }
            return @(*content.cursor != 0);
        }
        case 0x02: // INTEGER (unsigned minimal form, as ldid emits)
        {
            NSUInteger length = (NSUInteger)(content.end - content.cursor);
            if (length == 0 || length > 8)
            {
                reader.failed = true;
                return nil;
            }
            uint64_t value = 0;
            for (const uint8_t *p = content.cursor; p < content.end; p++)
            {
                value = (value << 8) | *p;
            }
            return @(value);
        }
        case 0x04: // OCTET STRING
        {
            return [NSData dataWithBytes:content.cursor length:(NSUInteger)(content.end - content.cursor)];
        }
        case 0x0c: // UTF8String
        {
            NSString *string = [[NSString alloc] initWithBytes:content.cursor
                                                        length:(NSUInteger)(content.end - content.cursor)
                                                      encoding:NSUTF8StringEncoding];
            if (string == nil)
            {
                reader.failed = true;
                return nil;
            }
            return string;
        }
        case 0x30: // SEQUENCE -> array
        {
            NSMutableArray *array = [NSMutableArray array];
            while (content.cursor < content.end)
            {
                id value = DERDecodeValue(content, depth + 1);
                if (value == nil || content.failed)
                {
                    reader.failed = true;
                    return nil;
                }
                [array addObject:value];
            }
            return array;
        }
        case 0x31: // SET -> dict of SEQUENCE {key, value}
        {
            NSMutableDictionary *dict = [NSMutableDictionary dictionary];
            while (content.cursor < content.end)
            {
                uint8_t entryTag = 0;
                DERReader entry;
                if (!content.ReadTLV(entryTag, entry) || entryTag != 0x30)
                {
                    reader.failed = true;
                    return nil;
                }
                id key = DERDecodeValue(entry, depth + 1);
                if (![key isKindOfClass:[NSString class]] || entry.failed || entry.cursor >= entry.end)
                {
                    reader.failed = true;
                    return nil;
                }
                id value = DERDecodeValue(entry, depth + 1);
                if (value == nil || entry.failed || entry.cursor != entry.end)
                {
                    reader.failed = true;
                    return nil;
                }
                dict[(NSString *)key] = value;
            }
            return dict;
        }
        default:
            reader.failed = true;
            return nil;
    }
}

/// Decodes a DER entitlements blob into a dictionary, or
/// returns nil if the blob is not a well-formed DER plist
/// dictionary of the shape ldid emits.
NSDictionary *DERDecodeEntitlements(NSData *data)
{
    DERReader reader;
    reader.cursor = (const uint8_t *)data.bytes;
    reader.end = reader.cursor + data.length;
    id value = DERDecodeValue(reader, 0);
    if (reader.failed || ![value isKindOfClass:[NSDictionary class]] || reader.cursor != reader.end)
    {
        return nil;
    }
    return (NSDictionary *)value;
}

uint32_t DEReadBE32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

uint64_t DEReadBE64(const uint8_t *p)
{
    return ((uint64_t)DEReadBE32(p) << 32) | (uint64_t)DEReadBE32(p + 4);
}

uint32_t DEReadLE32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

/// Locates the DER entitlements blob (superblob slot 7) in
/// a bundle's main executable by walking the Mach-O load
/// commands to LC_CODE_SIGNATURE and parsing the signature
/// superblob. Returns nil without an error when the bundle
/// simply has no DER slot; sets `error` when the executable
/// cannot be read or parsed.
NSData *DEREntitlementsData(NSURL *bundleURL, NSString *bundleID, NSError **error)
{
    NSBundle *bundle = [NSBundle bundleWithURL:bundleURL];
    NSString *executablePath = bundle.executablePath;
    NSFileHandle *file = executablePath != nil ? [NSFileHandle fileHandleForReadingAtPath:executablePath] : nil;
    if (file == nil)
    {
        if (error) *error = LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」の実行ファイルを開けませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
        return nil;
    }

    NSData *(^readAt)(unsigned long long, NSUInteger) = ^NSData *(unsigned long long offset, NSUInteger length) {
        [file seekToFileOffset:offset];
        NSData *data = [file readDataOfLength:length];
        return data.length == length ? data : nil;
    };

    NSData *magicData = readAt(0, 4);
    if (magicData == nil)
    {
        if (error) *error = LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」の実行ファイルを読み取れませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
        return nil;
    }
    const uint8_t *magic = (const uint8_t *)magicData.bytes;

    uint64_t sliceOffset = 0;
    BOOL is64Bit = YES;
    NSData *sliceMagicData = nil;
    if (magic[0] == 0xca && magic[1] == 0xfe && magic[2] == 0xba && (magic[3] == 0xbe || magic[3] == 0xbf))
    {
        // FAT / FAT64: header fields are big-endian; prefer
        // the arm64 slice, else fall back to the first slice.
        BOOL fat64 = (magic[3] == 0xbf);
        NSData *countData = readAt(4, 4);
        if (countData == nil)
        {
            if (error) *error = LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」の実行ファイル（FAT）を読み取れませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
            return nil;
        }
        uint32_t archCount = DEReadBE32((const uint8_t *)countData.bytes);
        BOOL found = NO;
        for (uint32_t i = 0; i < archCount && i < 16; i++)
        {
            NSUInteger entrySize = fat64 ? 32 : 20;
            NSData *entryData = readAt(8 + (uint64_t)i * entrySize, entrySize);
            if (entryData == nil)
            {
                break;
            }
            const uint8_t *entry = (const uint8_t *)entryData.bytes;
            uint32_t cpuType = DEReadBE32(entry);
            uint64_t offset = fat64 ? DEReadBE64(entry + 8) : DEReadBE32(entry + 8);
            if (!found)
            {
                sliceOffset = offset;
                found = YES;
            }
            if (cpuType == 0x0100000c) // CPU_TYPE_ARM64
            {
                sliceOffset = offset;
                break;
            }
        }
        if (!found)
        {
            if (error) *error = LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」の実行ファイル（FAT）にスライスがありませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
            return nil;
        }
        sliceMagicData = readAt(sliceOffset, 4);
        if (sliceMagicData == nil)
        {
            if (error) *error = LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」の実行ファイルを読み取れませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
            return nil;
        }
        magic = (const uint8_t *)sliceMagicData.bytes;
    }

    NSUInteger headerSize = 0;
    if (magic[0] == 0xcf && magic[1] == 0xfa && magic[2] == 0xed && magic[3] == 0xfe)
    {
        is64Bit = YES;
        headerSize = 32;
    }
    else if (magic[0] == 0xce && magic[1] == 0xfa && magic[2] == 0xed && magic[3] == 0xfe)
    {
        is64Bit = NO;
        headerSize = 28;
    }
    else
    {
        if (error) *error = LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」の実行ファイル形式に対応していません。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
        return nil;
    }
    (void)is64Bit;

    NSData *countData = readAt(sliceOffset + 16, 4);
    if (countData == nil)
    {
        if (error) *error = LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」のMach-Oヘッダを読み取れませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
        return nil;
    }
    uint32_t commandCount = DEReadLE32((const uint8_t *)countData.bytes);

    uint32_t signatureOffset = 0;
    uint32_t signatureSize = 0;
    uint64_t commandOffset = sliceOffset + headerSize;
    for (uint32_t i = 0; i < commandCount; i++)
    {
        NSData *commandData = readAt(commandOffset, 16);
        if (commandData == nil)
        {
            break;
        }
        const uint8_t *command = (const uint8_t *)commandData.bytes;
        uint32_t type = DEReadLE32(command);
        uint32_t size = DEReadLE32(command + 4);
        if (type == 0x1d) // LC_CODE_SIGNATURE
        {
            signatureOffset = DEReadLE32(command + 8);
            signatureSize = DEReadLE32(command + 12);
            break;
        }
        if (size < 8)
        {
            break;
        }
        commandOffset += size;
    }
    if (signatureSize == 0 || signatureSize > 64 * 1024 * 1024)
    {
        // No code signature at all: no DER slot either.
        return nil;
    }

    NSData *superblob = readAt(sliceOffset + signatureOffset, signatureSize);
    if (superblob == nil || superblob.length < 12)
    {
        if (error) *error = LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」のコード署名を読み取れませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
        return nil;
    }
    const uint8_t *bytes = (const uint8_t *)superblob.bytes;
    if (DEReadBE32(bytes) != 0xfade0cc0) // CSMAGIC_EMBEDDED_SIGNATURE
    {
        if (error) *error = LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」のコード署名形式が想定と異なります。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
        return nil;
    }
    uint32_t blobCount = DEReadBE32(bytes + 8);
    for (uint32_t i = 0; i < blobCount; i++)
    {
        NSUInteger indexOffset = 12 + (NSUInteger)i * 8;
        if (indexOffset + 8 > superblob.length)
        {
            break;
        }
        uint32_t type = DEReadBE32(bytes + indexOffset);
        uint32_t offset = DEReadBE32(bytes + indexOffset + 4);
        if (type != 7) // CSSLOT_DERFORMAT
        {
            continue;
        }
        if (offset + 8 > superblob.length)
        {
            break;
        }
        if (DEReadBE32(bytes + offset) != 0xfade7172) // CSMAGIC_EMBEDDED_DERFORMAT
        {
            break;
        }
        uint32_t length = DEReadBE32(bytes + offset + 4);
        if (length < 8 || offset + length > superblob.length)
        {
            break;
        }
        return [superblob subdataWithRange:NSMakeRange(offset + 8, length - 8)];
    }
    return nil;
}

/// Re-reads the entitlements actually signed into a bundle
/// and checks them against the entitlements it was supposed
/// to be signed with (the profile's effective entitlements,
/// see EffectiveEntitlements). A bundle whose signed
/// entitlements escape its profile installs fine but cannot
/// launch, so a mismatch stops here — before packaging and
/// install — with a concrete reason. 9.5.8 checked the
/// application-identifier and team only; 9.6.1 extends this
/// to full coverage of every signed key, and also decodes
/// the DER entitlements slot (the copy the kernel actually
/// validates) and compares it with the XML dictionary.
NSError *VerifySignedEntitlements(NSURL *bundleURL, ALTProvisioningProfile *profile, NSDictionary *effectiveEntitlements, NSString *bundleID)
{
    ALTApplication *signedApp = [[ALTApplication alloc] initWithFileURL:bundleURL];
    if (signedApp == nil)
    {
        return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」を読み戻せませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
    }

    NSDictionary *signedEntitlements = signedApp.entitlements ?: @{};

    id expectedAppIDObject = [effectiveEntitlements objectForKey:@"application-identifier"];
    NSString *expectedAppID = [expectedAppIDObject isKindOfClass:[NSString class]] ? expectedAppIDObject : nil;
    id signedAppIDObject = [signedEntitlements objectForKey:@"application-identifier"];
    NSString *signedAppID = [signedAppIDObject isKindOfClass:[NSString class]] ? signedAppIDObject : nil;
    if (expectedAppID.length > 0 && ![signedAppID isEqualToString:expectedAppID])
    {
        return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」の application-identifier がプロファイルと一致しません（署名済み：%@／プロファイル：%@）。壊れたパッケージをインストールしないよう中止しました。", bundleID, signedAppID ?: @"（なし）", expectedAppID]);
    }

    id expectedTeamObject = [effectiveEntitlements objectForKey:@"com.apple.developer.team-identifier"];
    NSString *expectedTeam = [expectedTeamObject isKindOfClass:[NSString class]] ? expectedTeamObject : profile.teamIdentifier;
    id signedTeamObject = [signedEntitlements objectForKey:@"com.apple.developer.team-identifier"];
    NSString *signedTeam = [signedTeamObject isKindOfClass:[NSString class]] ? signedTeamObject : nil;
    if (expectedTeam.length > 0 && ![signedTeam isEqualToString:expectedTeam])
    {
        return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」のチームIDがプロファイルと一致しません（署名済み：%@／プロファイル：%@）。壊れたパッケージをインストールしないよう中止しました。", bundleID, signedTeam ?: @"（なし）", expectedTeam]);
    }

    // Full coverage (9.6.1): every signed key must be
    // granted by the effective profile entitlements.
    for (NSString *key in signedEntitlements)
    {
        id profileValue = [effectiveEntitlements objectForKey:key];
        if (profileValue == nil)
        {
            return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」のエンタイトルメント「%@」がプロファイルに含まれていません（署名済み：%@）。壊れたパッケージをインストールしないよう中止しました。", bundleID, key, signedEntitlements[key]]);
        }
        if (!EntitlementValueCovers(profileValue, signedEntitlements[key]))
        {
            return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」のエンタイトルメント「%@」がプロファイルの範囲を超えています（署名済み：%@／プロファイル：%@）。壊れたパッケージをインストールしないよう中止しました。", bundleID, key, signedEntitlements[key], profileValue]);
        }
    }

    // DER vs XML (9.6.1): the kernel validates the DER
    // copy, so it must decode to the same dictionary as
    // the XML copy.
    NSError *derError = nil;
    NSData *derData = DEREntitlementsData(bundleURL, bundleID, &derError);
    if (derError != nil)
    {
        return derError;
    }
    if (derData != nil)
    {
        NSDictionary *derEntitlements = DERDecodeEntitlements(derData);
        if (derEntitlements == nil)
        {
            return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」のDERエンタイトルメントを読み取れませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
        }
        if (![derEntitlements isEqualToDictionary:signedEntitlements])
        {
            NSString *differingKey = nil;
            for (NSString *key in signedEntitlements)
            {
                if (![derEntitlements[key] isEqual:signedEntitlements[key]])
                {
                    differingKey = key;
                    break;
                }
            }
            if (differingKey == nil)
            {
                for (NSString *key in derEntitlements)
                {
                    if (signedEntitlements[key] == nil)
                    {
                        differingKey = key;
                        break;
                    }
                }
            }
            return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」のDERエンタイトルメントがXMLエンタイトルメントと一致しません（キー：%@）。壊れたパッケージをインストールしないよう中止しました。", bundleID, differingKey ?: @"（不明）"]);
        }
    }
    else if (signedEntitlements.count > 0)
    {
        return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」にDERエンタイトルメントがありません。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
    }

    return nil;
}

} // namespace

@implementation LdidSigner

+ (BOOL)signAppAtURL:(NSURL *)appURL
         certificate:(ALTCertificate *)certificate
provisioningProfiles:(NSArray<ALTProvisioningProfile *> *)profiles
               error:(NSError **)error
{
    NSBundle *appBundle = [NSBundle bundleWithURL:appURL];
    ALTApplication *application = [[ALTApplication alloc] initWithFileURL:appURL];
    if (appBundle == nil || application == nil)
    {
        if (error) *error = LdidError(@"署名対象のアプリを読み取れませんでした。");
        return NO;
    }

    // Keyed by standardized path (no trailing slash, see
    // StandardizedBundlePath): the store side below used to
    // key by the raw fileURL path while ldid's callback
    // looks up "PlugIns/X.appex/" with a trailing slash, so
    // extensions could miss their profile entitlements
    // entirely (9.5.8).
    NSMutableDictionary<NSString *, NSString *> *entitlementsByPath = [NSMutableDictionary dictionary];

    // Bundles to re-verify after signing (9.5.8): the app
    // and each extension, with the profile each must match.
    NSMutableArray<NSDictionary *> *bundlesToVerify = [NSMutableArray array];

    ALTProvisioningProfile *(^profileForApp)(ALTApplication *) = ^ALTProvisioningProfile *(ALTApplication *app) {
        for (ALTProvisioningProfile *profile in profiles)
        {
            if ([profile.bundleIdentifier isEqualToString:app.bundleIdentifier])
            {
                return profile;
            }
        }
        // Wildcard fallback (9.6.1): E-Sign certificate pairs
        // commonly ship a single profile whose
        // application-identifier is "TEAM.*" (bundleIdentifier
        // "*"), which the exact match above can never hit —
        // every bundle, extensions included, failed with
        // "no profile". A wildcard profile covers each bundle
        // its pattern matches; prefer the longest (most
        // specific) pattern when several match.
        ALTProvisioningProfile *bestMatch = nil;
        NSUInteger bestSpecificity = 0;
        for (ALTProvisioningProfile *profile in profiles)
        {
            NSString *pattern = profile.bundleIdentifier;
            if (![pattern containsString:@"*"] || !WildcardStringMatches(pattern, app.bundleIdentifier))
            {
                continue;
            }
            NSUInteger specificity = [pattern stringByReplacingOccurrencesOfString:@"*" withString:@""].length;
            if (bestMatch == nil || specificity > bestSpecificity)
            {
                bestMatch = profile;
                bestSpecificity = specificity;
            }
        }
        if (bestMatch != nil)
        {
            return bestMatch;
        }
        // Single-profile fallback (9.6.1): an imported pair
        // carries exactly one profile, granted for the main
        // app only, so extensions have nothing to match.
        // Apply that one profile to every bundle; the
        // application-identifier is concretized per bundle
        // in EffectiveEntitlements.
        if (profiles.count == 1)
        {
            return profiles.firstObject;
        }
        return nil;
    };

    // Mirrors ALTSigner's prepareApp: embed the profile and
    // record the entitlements to sign with (the profile's,
    // plus any commented-out private entitlements the app
    // carries for Psychic Paper).
    NSError *(^prepareApp)(ALTApplication *) = ^NSError *(ALTApplication *app) {
        ALTProvisioningProfile *profile = profileForApp(app);
        if (profile == nil)
        {
            return LdidError([NSString stringWithFormat:@"「%@」用のプロビジョニングプロファイルがありません。", app.bundleIdentifier]);
        }

        NSURL *profileURL = [app.fileURL URLByAppendingPathComponent:@"embedded.mobileprovision"];
        [profile.data writeToURL:profileURL atomically:YES];

        // The entitlements this bundle is actually signed
        // with (9.6.1): the profile's own, with the
        // application-identifier concretized for wildcard /
        // single-profile grants (see EffectiveEntitlements).
        NSDictionary *effectiveEntitlements = EffectiveEntitlements(profile, app.bundleIdentifier);

        NSString *additionalEntitlements = nil;
        NSRange commentStartRange = [app.entitlementsString rangeOfString:@"<!---><!-->"];
        NSRange commentEndRange = [app.entitlementsString rangeOfString:@"<!-- -->"];
        if (commentStartRange.location != NSNotFound && commentEndRange.location != NSNotFound && commentEndRange.location > commentStartRange.location)
        {
            NSRange commentRange = NSMakeRange(commentStartRange.location, (commentEndRange.location + commentEndRange.length) - commentStartRange.location);
            additionalEntitlements = [app.entitlementsString substringWithRange:commentRange];
        }

        NSError *serializationError = nil;
        NSData *entitlementsData = [NSPropertyListSerialization dataWithPropertyList:effectiveEntitlements
                                                                              format:NSPropertyListXMLFormat_v1_0
                                                                             options:0
                                                                               error:&serializationError];
        if (entitlementsData == nil)
        {
            return serializationError ?: LdidError(@"エンタイトルメントを作成できませんでした。");
        }

        NSMutableString *entitlements = [[NSMutableString alloc] initWithData:entitlementsData encoding:NSUTF8StringEncoding];
        if (additionalEntitlements != nil)
        {
            // Range-check before inserting (9.4.9): a profile
            // whose entitlements serialize without a literal
            // <dict> (e.g. empty entitlements) made this insert
            // at NSNotFound and crash.
            NSRange entitlementsStartRange = [entitlements rangeOfString:@"<dict>"];
            if (entitlementsStartRange.location != NSNotFound)
            {
                [entitlements insertString:additionalEntitlements atIndex:entitlementsStartRange.location + entitlementsStartRange.length];
            }
        }

        entitlementsByPath[StandardizedBundlePath(app.fileURL.path)] = entitlements;
        [bundlesToVerify addObject:@{@"url": app.fileURL, @"profile": profile, @"entitlements": effectiveEntitlements, @"bundleID": app.bundleIdentifier}];
        return nil;
    };

    NSError *prepareError = prepareApp(application);
    if (prepareError != nil)
    {
        if (error) *error = prepareError;
        return NO;
    }

    NSURL *pluginsURL = [appBundle builtInPlugInsURL];
    NSDirectoryEnumerator *enumerator = [[NSFileManager defaultManager] enumeratorAtURL:pluginsURL
                                                             includingPropertiesForKeys:nil
                                                                                options:NSDirectoryEnumerationSkipsSubdirectoryDescendants
                                                                           errorHandler:nil];
    for (NSURL *extensionURL in enumerator)
    {
        ALTApplication *appExtension = [[ALTApplication alloc] initWithFileURL:extensionURL];
        if (appExtension == nil)
        {
            if (error) *error = LdidError(@"アプリ拡張を読み取れませんでした。");
            return NO;
        }
        prepareError = prepareApp(appExtension);
        if (prepareError != nil)
        {
            if (error) *error = prepareError;
            return NO;
        }
    }

    NSError *contentError = nil;
    std::string key = CertificatesContent(certificate, &contentError);
    if (key.empty())
    {
        if (error) *error = contentError ?: LdidError(@"署名用証明書を用意できませんでした。");
        return NO;
    }

    // SHA-256-only CodeDirectory (9.4.8): ldid defaults to a
    // SHA-1 primary CodeDirectory with a SHA-256 alternate.
    // iOS 27.3 rejects SHA-1-primary signatures at install
    // (0xe8008029) and in library validation, while codesign /
    // isideload output (SHA-256 primary, DER entitlements) is
    // accepted on the same device. do_sha1/do_sha256 are
    // file-static switches in ldid.cpp, compiled into this
    // translation unit; flip before the first Sign call so
    // GetAlgorithms() caches SHA-256 only.
    do_sha1 = false;
    do_sha256 = true;

    NSString *appPath = application.fileURL.path;
    if (![appPath hasSuffix:@"/"])
    {
        appPath = [appPath stringByAppendingString:@"/"];
    }

    try
    {
        ldid::DiskFolder appFolder(appPath.fileSystemRepresentation);
        ProgressAdapter progress;
        ldid::Sign("", appFolder, key, "",
                   ldid::fun([&](const std::string &path, const std::string &binaryEntitlements) -> std::string {
                       // ldid calls this for the app and its
                       // extensions; nested frameworks keep
                       // their existing entitlements (ldid's
                       // own passthrough handles those).
                       NSString *filename = [NSString stringWithCString:path.c_str() encoding:NSUTF8StringEncoding];
                       NSString *bundlePath = filename.length == 0
                           ? application.fileURL.path
                           : [application.fileURL.path stringByAppendingPathComponent:filename];
                       NSString *entitlements = entitlementsByPath[StandardizedBundlePath(bundlePath)];
                       if (entitlements != nil)
                       {
                           return std::string(entitlements.UTF8String);
                       }
                       return binaryEntitlements;
                   }),
                   progress);
    }
    catch (const std::exception &exception)
    {
        if (error)
        {
            *error = LdidError([NSString stringWithFormat:@"署名に失敗しました: %s", exception.what()]);
        }
        return NO;
    }
    catch (...)
    {
        if (error) *error = LdidError(@"署名に失敗しました。");
        return NO;
    }

    // Verify what was actually signed before the pipeline
    // packages or installs anything (9.5.8): a bundle whose
    // signed entitlements do not match its profile installs
    // but cannot launch, and until now nothing noticed.
    for (NSDictionary *entry in bundlesToVerify)
    {
        NSError *verifyError = VerifySignedEntitlements(entry[@"url"], entry[@"profile"], entry[@"entitlements"], entry[@"bundleID"]);
        if (verifyError != nil)
        {
            if (error) *error = verifyError;
            return NO;
        }
    }

    return YES;
}

@end
