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

/// Re-reads the entitlements actually signed into a bundle
/// and checks them against its provisioning profile
/// (9.5.8). A bundle whose application-identifier or team
/// does not match its profile installs fine but cannot
/// launch, so a mismatch stops here — before packaging
/// and install — with a concrete reason.
NSError *VerifySignedEntitlements(NSURL *bundleURL, ALTProvisioningProfile *profile, NSString *bundleID)
{
    ALTApplication *signedApp = [[ALTApplication alloc] initWithFileURL:bundleURL];
    if (signedApp == nil)
    {
        return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」を読み戻せませんでした。壊れたパッケージをインストールしないよう中止しました。", bundleID]);
    }

    NSDictionary *signedEntitlements = signedApp.entitlements;

    id expectedAppIDObject = [profile.entitlements objectForKey:@"application-identifier"];
    NSString *expectedAppID = [expectedAppIDObject isKindOfClass:[NSString class]] ? expectedAppIDObject : nil;
    id signedAppIDObject = [signedEntitlements objectForKey:@"application-identifier"];
    NSString *signedAppID = [signedAppIDObject isKindOfClass:[NSString class]] ? signedAppIDObject : nil;
    if (expectedAppID.length > 0 && ![signedAppID isEqualToString:expectedAppID])
    {
        return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」の application-identifier がプロファイルと一致しません（署名済み：%@／プロファイル：%@）。壊れたパッケージをインストールしないよう中止しました。", bundleID, signedAppID ?: @"（なし）", expectedAppID]);
    }

    id expectedTeamObject = [profile.entitlements objectForKey:@"com.apple.developer.team-identifier"];
    NSString *expectedTeam = [expectedTeamObject isKindOfClass:[NSString class]] ? expectedTeamObject : profile.teamIdentifier;
    id signedTeamObject = [signedEntitlements objectForKey:@"com.apple.developer.team-identifier"];
    NSString *signedTeam = [signedTeamObject isKindOfClass:[NSString class]] ? signedTeamObject : nil;
    if (expectedTeam.length > 0 && ![signedTeam isEqualToString:expectedTeam])
    {
        return LdidError([NSString stringWithFormat:@"署名後の検証に失敗しました：「%@」のチームIDがプロファイルと一致しません（署名済み：%@／プロファイル：%@）。壊れたパッケージをインストールしないよう中止しました。", bundleID, signedTeam ?: @"（なし）", expectedTeam]);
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

        NSString *additionalEntitlements = nil;
        NSRange commentStartRange = [app.entitlementsString rangeOfString:@"<!---><!-->"];
        NSRange commentEndRange = [app.entitlementsString rangeOfString:@"<!-- -->"];
        if (commentStartRange.location != NSNotFound && commentEndRange.location != NSNotFound && commentEndRange.location > commentStartRange.location)
        {
            NSRange commentRange = NSMakeRange(commentStartRange.location, (commentEndRange.location + commentEndRange.length) - commentStartRange.location);
            additionalEntitlements = [app.entitlementsString substringWithRange:commentRange];
        }

        NSError *serializationError = nil;
        NSData *entitlementsData = [NSPropertyListSerialization dataWithPropertyList:profile.entitlements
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
        [bundlesToVerify addObject:@{@"url": app.fileURL, @"profile": profile, @"bundleID": app.bundleIdentifier}];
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
        NSError *verifyError = VerifySignedEntitlements(entry[@"url"], entry[@"profile"], entry[@"bundleID"]);
        if (verifyError != nil)
        {
            if (error) *error = verifyError;
            return NO;
        }
    }

    return YES;
}

@end
