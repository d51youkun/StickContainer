//
//  LdidSigner.h
//  StickStore (integrated store)
//
//  Modern code signing for refresh / install (9.4.8).
//
//  Until 9.4.7 the store signed with ALTSigner from the pinned
//  AltSign (rileytestut/AltSign @1c44cfd, 2020-07-24). That
//  AltSign bundles an equally old ldid whose signatures are
//  pre-iOS-15 format: SHA-1 primary CodeDirectory and XML
//  entitlements only, with no DER entitlements slot. On the
//  user's iPad (iOS 27.3) installd rejects those signatures
//  with 0xe8008029 "The code signature version is no longer
//  supported", so refresh could never complete.
//
//  LdidSigner keeps AltSign for the Apple API / model classes
//  but signs with a current ldid (SideStore/ldid, the same
//  signer SideStore ships), configured SHA-256-only so the
//  primary CodeDirectory is SHA-256 like codesign / isideload
//  output, with DER entitlements. The prepare logic (profile
//  matching, embedded.mobileprovision, entitlements from the
//  profile, framework entitlements passthrough) mirrors
//  ALTSigner so nothing else about the pipeline changes.
//

#import <Foundation/Foundation.h>

@class ALTCertificate;
@class ALTProvisioningProfile;

NS_ASSUME_NONNULL_BEGIN

@interface LdidSigner : NSObject

/// Signs the .app bundle at `appURL` in place with
/// `certificate`, embedding the matching provisioning profile
/// for the app and each app extension. Entitlement lookup
/// keys are path-standardized so extensions cannot miss
/// their profile's entitlements, and the signed result is
/// verified against each profile before returning
/// (9.5.8). Synchronous; call from a background queue.
/// Returns NO and sets `error` on failure.
+ (BOOL)signAppAtURL:(NSURL *)appURL
         certificate:(ALTCertificate *)certificate
provisioningProfiles:(NSArray<ALTProvisioningProfile *> *)profiles
               error:(NSError *_Nullable *_Nullable)error;

@end

NS_ASSUME_NONNULL_END
