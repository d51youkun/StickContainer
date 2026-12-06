//
//  SigningPipeline.swift
//  AltContainer integrated store
//
//  The install pipeline:
//    IPA -> unzip -> (optional bundle ID rewrite) -> sign -> re-zip
//    -> AFC staging -> installation_proxy install.
//
//  Signing methods:
//   - Apple ID: AltSign talks to Apple (team, device registration,
//     certificate, App IDs + groups, provisioning profiles), then
//     LdidSigner (current ldid) signs the .app in place.
//   - Imported certificate: the user's .p12 + .mobileprovision pair
//     signs directly, no Apple ID involved.
//
//  Original IPAs are cached per bundle ID so "refresh" is simply the
//  same pipeline run again (which renews the profiles).
//

import Foundation
import ZIPFoundation

enum SigningMethod: String {
    case appleID
    case importedCertificate
}

struct PreparedApp {
    let workDirectory: URL
    let appURL: URL
    /// Replaced after a bundle-ID rewrite. ALTApplication reads
    /// CFBundleIdentifier once in its initializer and caches it,
    /// so keeping the pre-rewrite object made the Apple ID flow
    /// register the IPA's original ID (for the host:
    /// com.kdt.livecontainer) instead of the on-device ID
    /// (com.kdt.livecontainer.<team>) — the exact failure in the
    /// 9.3.3 device video.
    var application: ALTApplication

    var bundleID: String { application.bundleIdentifier }
    var name: String { application.name }
    var version: String { application.version }

    /// All bundles that need signing: the app plus its extensions.
    var allApplications: [ALTApplication] {
        [application] + Array(application.appExtensions)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: workDirectory)
    }
}

enum PipelineError: LocalizedError {
    case noAppBundle
    case profileBundleIDMismatch(profile: String, app: String)

    var errorDescription: String? {
        switch self {
        case .noAppBundle:
            return "IPAの中にアプリが見つかりませんでした。"
        case .profileBundleIDMismatch(let profile, let app):
            return "プロファイルのバンドルID（\(profile)）がアプリ（\(app)）と一致しません。メタデータ画面でバンドルIDを合わせてください。"
        }
    }
}

/// The requested explicit App ID is registered, but not to the
/// signed-in team (another Apple ID / team owns that bundle ID).
/// The pipeline recovers by deriving the current team's variant
/// (base.<teamID>, the AltStore/iLoader convention) and signing
/// under that ID instead. That installs a separate copy when the
/// on-device app belongs to the other team; it cannot overwrite
/// an app whose explicit App ID another team owns.
private struct AppIDRegistrationConflict: Error {
    let bundleID: String
    let teamID: String
}

final class SigningPipeline {
    // MARK: Prepare

    func prepare(ipaURL: URL) throws -> PreparedApp {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("acp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        do {
            try fm.unzipItem(at: ipaURL, to: work)
            let payload = work.appendingPathComponent("Payload", isDirectory: true)
            let contents = try fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
            guard let appURL = contents.first(where: { $0.pathExtension == "app" }),
                  let application = ALTApplication(fileURL: appURL) else {
                throw PipelineError.noAppBundle
            }
            return PreparedApp(workDirectory: work, appURL: appURL, application: application)
        } catch {
            try? fm.removeItem(at: work)
            throw error
        }
    }

    // MARK: Bundle ID rewrite (Metadata editor)

    /// Rewrites the app's bundle ID (and extension IDs that are
    /// prefixed by it) inside the extracted bundles' Info.plists.
    func rewriteBundleID(prepared: inout PreparedApp, newBundleID: String) throws {
        let oldBundleID = prepared.bundleID
        guard newBundleID != oldBundleID else { return }
        for app in prepared.allApplications {
            let infoURL = app.fileURL.appendingPathComponent("Info.plist")
            guard var info = NSDictionary(contentsOf: infoURL) as? [String: Any],
                  let current = info["CFBundleIdentifier"] as? String else { continue }
            let rewritten: String
            if current == oldBundleID {
                rewritten = newBundleID
            } else if current.hasPrefix(oldBundleID + ".") {
                rewritten = newBundleID + String(current.dropFirst(oldBundleID.count))
            } else {
                continue
            }
            info["CFBundleIdentifier"] = rewritten
            try (info as NSDictionary).write(to: infoURL)
        }
        // ALTApplication caches the bundle ID (and each extension
        // object is recreated from disk on access), so reload the
        // main application from the rewritten Info.plist. Without
        // this, every later step — App ID registration, profile
        // matching in the signer, the refresh registry — kept
        // using the IPA's original bundle ID.
        guard let reloaded = ALTApplication(fileURL: prepared.appURL) else {
            throw PipelineError.noAppBundle
        }
        prepared.application = reloaded
    }

    // MARK: Sign

    /// Signs the prepared app and returns the bundle ID it was
    /// actually signed under. This can differ from the requested
    /// ID when that explicit App ID belongs to another team: the
    /// Apple ID flow then falls back to the current team's
    /// variant (see AppIDRegistrationConflict).
    @discardableResult
    func sign(prepared: inout PreparedApp, method: SigningMethod, accountStore: AccountStore, importedStore: ImportedCertificateStore, progress: @escaping (String) -> Void) async throws -> String {
        switch method {
        case .appleID:
            return try await signWithAppleID(prepared: &prepared, accountStore: accountStore, progress: progress)
        case .importedCertificate:
            try signWithImportedCertificate(prepared: prepared, importedStore: importedStore, progress: progress)
            return prepared.bundleID
        }
    }

    private func signWithAppleID(prepared: inout PreparedApp, accountStore: AccountStore, progress: @escaping (String) -> Void) async throws -> String {
        // Two one-shot recoveries can apply, in either order:
        //  - App ID owned by another team -> derive the current
        //    team's bundle-ID variant and sign under that.
        //  - Portal error 1100 (session expired; the anisette
        //    one-time password is time-bound) -> re-authenticate
        //    with the stored credentials and retry. Partial side
        //    effects (device / App ID / group registration,
        //    certificate creation) are fetch-then-create, so
        //    re-running is safe.
        var didBundleIDFallback = false
        var didReauthenticate = false
        while true {
            do {
                return try await signWithAppleIDOnce(prepared: &prepared, accountStore: accountStore, progress: progress)
            } catch let conflict as AppIDRegistrationConflict {
                guard !didBundleIDFallback,
                      let alternate = Self.alternateBundleID(mainBundleID: prepared.bundleID, conflictBundleID: conflict.bundleID, teamID: conflict.teamID),
                      alternate != prepared.bundleID else {
                    throw NSError(domain: "StickContainer", code: -24, userInfo: [NSLocalizedDescriptionKey: "バンドルID「\(conflict.bundleID)」は別のチームで登録済みのため、このApple IDでは使えません。アカウントタブでApp ID一覧を確認するか、インストール時と同じApple IDに切り替えてください。"])
                }
                didBundleIDFallback = true
                progress("別チームのApp IDのため、現在のアカウント用IDで入れ直します…")
                try rewriteBundleID(prepared: &prepared, newBundleID: alternate)
            } catch {
                guard AccountStore.isSessionExpiredError(error) else {
                    throw error
                }
                guard !didReauthenticate else {
                    throw NSError(domain: "StickContainer", code: -23, userInfo: [NSLocalizedDescriptionKey: "Apple IDのセッションが切れました。アカウントタブからサインインし直してから、もう一度お試しください。"])
                }
                didReauthenticate = true
                progress("セッションを更新しています…")
                try await accountStore.reauthenticate()
            }
        }
    }

    private func signWithAppleIDOnce(prepared: inout PreparedApp, accountStore: AccountStore, progress: @escaping (String) -> Void) async throws -> String {
        progress("Apple IDでサインインしています…")
        let (_, session, team) = try await accountStore.ensureSession()

        // Certificate before device registration.
        // SideStore-style takeover is allowed here (9.6.0):
        // pipeline signing is always followed by installing
        // the signed app, and InstallCoordinator completes
        // a takeover by reinstalling the host with the new
        // certificate in the same run when the operation
        // itself did not. Until 9.5.9 this call threw
        // installCertificateOnly whenever an external
        // installer had replaced the store's certificate
        // with its own, so store-side refresh stopped dead
        // even though signing in again could have fixed it.
        progress("証明書を準備しています…")
        let certificate = try await accountStore.developerCertificate(session: session, team: team, allowInstallCertificateTakeover: true)

        progress("デバイスを登録しています…")
        // UDID without lockdownd (9.5.6): on device
        // (9.5.5) recovery exited inside
        // lockdownd_get_value (breadcrumb 「UDID取得」),
        // after tunnel creation and lockdownd_connect_rsd
        // had succeeded. StikDebug never calls lockdownd
        // in its known-good flow, so that call leaves
        // the required path entirely. The embedded
        // profile's ProvisionedDevices lists this
        // device's UDID (the host is running on it), and
        // the team's registered-device list says whether
        // registration is even needed:
        //  - a provisioned UDID already registered for
        //    this team -> nothing to do, no FFI at all;
        //  - a provisioned UDID not yet registered for
        //    this team (signed in with a different
        //    account than the installer) -> register
        //    that UDID directly, still no FFI;
        //  - no provisioned UDIDs in the profile
        //    (wildcard/enterprise-style profile) -> only
        //    then fall back to the lockdownd lookup.
        RefreshDiagnostics.step("登録済みデバイス一覧の取得")
        let devices = try await AltAPI.fetchDevices(team: team, session: session)
        let provisionedIDs = InstallIdentity.current()?.provisionedDeviceIDs ?? []
        if provisionedIDs.contains(where: { id in
            devices.contains { $0.identifier.caseInsensitiveCompare(id) == .orderedSame }
        }) {
            RefreshDiagnostics.step("デバイス登録済み（UDID取得を省略）")
        } else {
            let udid: String
            if let provisioned = provisionedIDs.first {
                RefreshDiagnostics.step("プロファイルのUDIDでデバイス登録")
                udid = provisioned
            } else {
                RefreshDiagnostics.step("UDID取得（フォールバック）")
                udid = try await Task.detached(priority: .userInitiated) {
                    try DeviceLink.shared.deviceUDID()
                }.value
            }
            if !devices.contains(where: { $0.identifier.caseInsensitiveCompare(udid) == .orderedSame }) {
                do {
                    _ = try await AltAPI.registerDevice(name: "iPad", identifier: udid, team: team, session: session)
                } catch {
                    // Registered by another installer (or a
                    // previous partial run) but missing from
                    // the list we fetched: that is success for
                    // our purposes, not a failure.
                    guard Self.isAlreadyRegisteredError(error) else {
                        throw error
                    }
                }
            }
        }

        progress("App IDとプロファイルを準備しています…")
        var profiles: [ALTProvisioningProfile] = []
        RefreshDiagnostics.step("App ID一覧の取得")
        var existingAppIDs = try await AltAPI.fetchAppIDs(team: team, session: session)
        var appGroupsCache: [ALTAppGroup]?

        for app in prepared.allApplications {
            let bundleID = app.bundleIdentifier
            RefreshDiagnostics.step("App ID準備: \(bundleID)")
            let appID: ALTAppID
            if let existing = existingAppIDs.first(where: { Self.identifier($0.bundleIdentifier, matches: bundleID, teamID: team.identifier) }) {
                appID = existing
            } else {
                let appName = app.name.isEmpty ? bundleID : app.name
                do {
                    RefreshDiagnostics.step("App ID登録: \(bundleID)")
                    appID = try await AltAPI.addAppID(name: appName, bundleIdentifier: bundleID, team: team, session: session)
                    existingAppIDs.append(appID)
                } catch {
                    // "The bundle identifier for this app has
                    // already been registered." (observed on
                    // 9.3.2): the ID exists — registered by
                    // iLoader when it installed the host, or
                    // by a previous partial run — but the
                    // list we fetched did not match it.
                    // Re-fetch and reuse the existing App ID
                    // instead of dying; the list can also lag
                    // a just-completed registration, so look
                    // twice.
                    guard Self.isAlreadyRegisteredError(error) else {
                        throw error
                    }
                    var found: ALTAppID?
                    for attempt in 0..<2 {
                        if attempt > 0 {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                        }
                        let refreshed = try await AltAPI.fetchAppIDs(team: team, session: session)
                        existingAppIDs = refreshed
                        found = refreshed.first(where: { Self.identifier($0.bundleIdentifier, matches: bundleID, teamID: team.identifier) })
                        if found != nil {
                            break
                        }
                    }
                    guard let found else {
                        // Registered, but not to this team: another
                        // Apple ID owns this explicit App ID. The
                        // caller derives the current team's variant
                        // and retries under that ID.
                        throw AppIDRegistrationConflict(bundleID: bundleID, teamID: team.identifier)
                    }
                    appID = found
                }
            }

            // Features from the bundle's entitlements (best effort).
            var features: [ALTFeature: Any] = [:]
            for entitlement in app.entitlements.keys {
                if let feature = ALTFeature(entitlement: entitlement) {
                    features[feature] = NSNumber(value: true)
                }
            }
            // Only push a feature update when something
            // actually differs (AltStore's updateFeatures):
            // re-applying identical features on every refresh
            // is an extra portal round trip in the exact phase
            // the 9.4.1 crash was reported in, for no effect.
            var featuresChanged = false
            for (feature, value) in features {
                let current = appID.features[feature] as AnyObject?
                if current == nil || !(value as AnyObject).isEqual(current) {
                    featuresChanged = true
                    break
                }
            }

            // Features must be pushed BEFORE any app group
            // association: the portal rejects assigning groups
            // to an App ID whose Application Groups feature is
            // not enabled yet with result code 1200 —
            // "Application Group feature should be enabled
            // before associating the Application Groups for
            // bundle." (observed on device, 9.6.1, with a fresh
            // App ID under a different account, where the
            // feature had never been enabled). Up to 9.6.1 the
            // update ran after the assignment, so it only ever
            // worked when the feature was already on.
            if featuresChanged {
                RefreshDiagnostics.step("App ID機能の更新: \(bundleID)")
                let updatedAppID = appID.copy() as! ALTAppID
                var mergedFeatures = appID.features
                for (feature, value) in features {
                    mergedFeatures[feature] = value
                }
                updatedAppID.features = mergedFeatures
                _ = try await AltAPI.updateAppID(updatedAppID, team: team, session: session)
            }

            // App groups the bundle asks for.
            //
            // The identifiers in the bundle's entitlements are
            // the original app's groups (for the host:
            // group.com.SideStore.SideStore and
            // group.com.rileytestut.AltStore). App group IDs are
            // globally unique, so registering those verbatim
            // under the user's team is rejected by Apple with
            // result code 35 — "The provided app group is
            // invalid." (observed on device, 9.4.0 host
            // refresh). AltStore/SideStore (and iLoader)
            // register "<groupID>.<teamID>" instead: unique to
            // the team, and the same app-group container across
            // refreshes. The signer rewrites the signed
            // entitlements to the profile's groups.
            if let groups = app.entitlements[ALTEntitlement.appGroups] as? [String], !groups.isEmpty {
                if appGroupsCache == nil {
                    RefreshDiagnostics.step("Appグループ一覧の取得")
                    appGroupsCache = try await AltAPI.fetchAppGroups(team: team, session: session)
                }
                var assign: [ALTAppGroup] = []
                var seenAdjustedIDs = Set<String>()
                for groupID in groups {
                    let adjustedID = Self.adjustedGroupIdentifier(groupID, teamID: team.identifier)
                    guard seenAdjustedIDs.insert(adjustedID.lowercased()).inserted else { continue }
                    if let existing = appGroupsCache?.first(where: { $0.groupIdentifier.caseInsensitiveCompare(adjustedID) == .orderedSame }) {
                        assign.append(existing)
                        continue
                    }
                    do {
                        // Not all characters are allowed in group
                        // names; periods become spaces (the same
                        // sanitization SideStore applies).
                        let name = "StickStore " + groupID.replacingOccurrences(of: ".", with: " ")
                        RefreshDiagnostics.step("Appグループ登録: \(adjustedID)")
                        let created = try await AltAPI.addAppGroup(name: name, groupIdentifier: adjustedID, team: team, session: session)
                        appGroupsCache?.append(created)
                        assign.append(created)
                    } catch {
                        // Already-registered race: re-fetch and
                        // reuse instead of dying.
                        let refreshed = try await AltAPI.fetchAppGroups(team: team, session: session)
                        appGroupsCache = refreshed
                        if let existing = refreshed.first(where: { $0.groupIdentifier.caseInsensitiveCompare(adjustedID) == .orderedSame }) {
                            assign.append(existing)
                        } else if Self.isAlreadyRegisteredError(error) || Self.isInvalidAppGroupError(error) {
                            throw NSError(domain: "StickContainer", code: -25, userInfo: [NSLocalizedDescriptionKey: "Appグループ「\(adjustedID)」を登録できませんでした。アカウントタブでApp ID一覧を確認するか、インストール時と同じApple IDに切り替えてください。"])
                        } else {
                            throw error
                        }
                    }
                }
                if !assign.isEmpty {
                    RefreshDiagnostics.step("Appグループ割り当て: \(bundleID)")
                    do {
                        try await AltAPI.assignAppID(appID, toGroups: assign, team: team, session: session)
                    } catch {
                        // Belt and braces for the 1200 ordering
                        // error: the feature update above is
                        // skipped when the local copy of the App
                        // ID already looks enabled, but the
                        // portal's state can lag or differ.
                        // Force the Application Groups feature
                        // on and retry the assignment once.
                        guard Self.isAppGroupFeatureNotEnabledError(error) else {
                            throw error
                        }
                        RefreshDiagnostics.step("Appグループ機能を有効化して再割り当て: \(bundleID)")
                        let updatedAppID = appID.copy() as! ALTAppID
                        var mergedFeatures = appID.features
                        mergedFeatures[ALTFeature.appGroups] = NSNumber(value: true)
                        updatedAppID.features = mergedFeatures
                        _ = try await AltAPI.updateAppID(updatedAppID, team: team, session: session)
                        try await AltAPI.assignAppID(appID, toGroups: assign, team: team, session: session)
                    }
                }
            }

            RefreshDiagnostics.step("プロファイル取得: \(bundleID)")
            let profile = try await AltAPI.fetchProvisioningProfile(for: appID, team: team, session: session)
            profiles.append(profile)
        }

        progress("署名しています…")
        RefreshDiagnostics.step("署名")
        // 9.4.8: sign with current ldid (LdidSigner), not
        // ALTSigner. The pinned AltSign's 2020-era ldid emits
        // pre-iOS-15 signatures (SHA-1 primary CodeDirectory,
        // no DER entitlements) that installd on iOS 27.3
        // rejects with 0xe8008029 "The code signature version
        // is no longer supported" — refresh could never
        // complete. LdidSigner is synchronous; keep it off
        // the cooperative pool.
        let appURL = prepared.appURL
        let signingCertificate = certificate
        let signingProfiles = profiles
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try LdidSigner.signApp(at: appURL, certificate: signingCertificate, provisioningProfiles: signingProfiles)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        Self.recordSigningSnapshotIfSelfReinstall(prepared: prepared, certificate: certificate, profiles: profiles)
        return prepared.bundleID
    }

    private func signWithImportedCertificate(prepared: PreparedApp, importedStore: ImportedCertificateStore, progress: @escaping (String) -> Void) throws {
        guard let pair = importedStore.signingPair() else {
            throw NSError(domain: "StickContainer", code: -21, userInfo: [NSLocalizedDescriptionKey: "証明書が読み込まれていません。設定から.p12と.mobileprovisionを取り込んでください。"])
        }
        let profileID = pair.profile.bundleIdentifier
        let appID = prepared.bundleID
        if !Self.profile(profileID, matches: appID) {
            throw PipelineError.profileBundleIDMismatch(profile: profileID, app: appID)
        }
        progress("インポートした証明書で署名しています…")
        // 9.4.8: current ldid via LdidSigner (see the Apple ID
        // path above); ALTSigner's 2020-era signatures are
        // rejected by installd on iOS 27.3 (0xe8008029).
        try LdidSigner.signApp(at: prepared.appURL, certificate: pair.certificate, provisioningProfiles: [pair.profile])
        Self.recordSigningSnapshotIfSelfReinstall(prepared: prepared, certificate: pair.certificate, profiles: [pair.profile])
    }

    /// Signing snapshot for the in-app crash record
    /// (9.6.3). When the app being signed is
    /// StickContainer itself, the package produced here is
    /// about to replace the running app; if the reinstalled
    /// build then fails to launch with no system crash log
    /// (the 9.6.2 state), this snapshot — left in the
    /// preserved data container — is what lets the next
    /// working launch (e.g. after an iloader reinstall)
    /// compare what was signed against what the launch
    /// markers say ran. Records the certificate serial
    /// used, each profile's application-identifier / team
    /// / expiry, and the entitlements actually signed into
    /// the app and every appex (re-read fresh, like
    /// LdidSigner's own post-signing verification).
    private static func recordSigningSnapshotIfSelfReinstall(prepared: PreparedApp, certificate: ALTCertificate, profiles: [ALTProvisioningProfile]) {
        guard isSelfReinstall(bundleID: prepared.bundleID) else { return }
        var lines: [String] = []
        lines.append("対象: \(prepared.bundleID)")
        lines.append("使用証明書シリアル: \(certificate.serialNumber)")
        if let identity = InstallIdentity.current(), !identity.certificateSerials.isEmpty {
            lines.append("現在の埋め込み証明書シリアル: \(identity.certificateSerials.joined(separator: ", "))")
        }
        let expiryFormatter = DateFormatter()
        expiryFormatter.locale = Locale(identifier: "en_US_POSIX")
        expiryFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        for profile in profiles {
            let expiry = expiryFormatter.string(from: profile.expirationDate)
            // The profile's own application-groups values
            // (9.6.5), printed next to its identifiers so
            // the snapshot can be checked against the
            // signed values below: a mismatch here is a
            // launch-rejection / container-access suspect
            // that the 9.6.4 summary could not settle
            // because it never printed either side's
            // group values.
            let profileEntitlements: [String: Any] = Dictionary(
                uniqueKeysWithValues: profile.entitlements.map { ($0.key.rawValue, $0.value) }
            )
            let profileGroups = (profileEntitlements["com.apple.security.application-groups"] as? [String]) ?? []
            lines.append("プロファイル: application-identifier=\(profile.bundleIdentifier) / チーム=\(profile.teamIdentifier) / 有効期限=\(expiry) / application-groups=[\(profileGroups.joined(separator: ", "))]")
        }
        lines.append("署名済みエンタイトルメント:")
        var bundleURLs: [URL] = [prepared.appURL]
        let plugIns = prepared.appURL.appendingPathComponent("PlugIns", isDirectory: true)
        if let appexURLs = try? FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil) {
            bundleURLs += appexURLs
                .filter { $0.pathExtension == "appex" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        for bundleURL in bundleURLs {
            guard let app = ALTApplication(fileURL: bundleURL) else {
                lines.append("- \(bundleURL.lastPathComponent): 読み取り不可")
                continue
            }
            // ALTApplication.entitlements is keyed by
            // ALTEntitlement (a string typedef); flatten to
            // plain string keys for the summary.
            let entitlements: [String: Any] = Dictionary(
                uniqueKeysWithValues: app.entitlements.map { ($0.key.rawValue, $0.value) }
            )
            var parts: [String] = []
            for key in ["application-identifier", "com.apple.developer.team-identifier", "get-task-allow"] {
                if let value = entitlements[key] {
                    parts.append("\(key)=\(String(describing: value))")
                }
            }
            // The app-groups entitlement's real key is
            // com.apple.security.application-groups
            // (ALTEntitlementAppGroups). The 9.6.3 summary
            // looked up "application-groups", never
            // matched, and the values fell into "other
            // keys" — so no snapshot ever showed the
            // signed group values (9.6.5 fix).
            for (label, key) in [("application-groups", "com.apple.security.application-groups"), ("keychain-access-groups", "keychain-access-groups")] {
                if let value = entitlements[key] as? [String] {
                    parts.append("\(label)=[\(value.joined(separator: ", "))]")
                }
            }
            let highlighted = ["application-identifier", "com.apple.developer.team-identifier", "get-task-allow", "com.apple.security.application-groups", "keychain-access-groups"]
            let otherKeys = entitlements.keys.filter { !highlighted.contains($0) }.sorted()
            if !otherKeys.isEmpty {
                parts.append("その他キー: \(otherKeys.joined(separator: ", "))")
            }
            lines.append("- \(app.bundleIdentifier): \(parts.joined(separator: " / "))")
        }
        CrashRecorder.recordSigningSnapshot(lines.joined(separator: "\n"))
    }

    /// Whether an identifier from Apple's list endpoints
    /// refers to the bundle/group identifier we want.
    /// AltStore matches App IDs case-insensitively, and the
    /// list can carry the team prefix; exact matching here
    /// missed IDs another installer (iLoader) had registered
    /// — the installed host's ID ends in an uppercase team
    /// suffix — and the follow-up registration then died
    /// with "already been registered" (observed on 9.3.2).
    static func identifier(_ registered: String, matches wanted: String, teamID: String) -> Bool {
        if registered.caseInsensitiveCompare(wanted) == .orderedSame {
            return true
        }
        let prefix = teamID + "."
        if registered.lowercased().hasPrefix(prefix.lowercased()) {
            return String(registered.dropFirst(prefix.count)).caseInsensitiveCompare(wanted) == .orderedSame
        }
        return false
    }

    /// The current team's variant of a bundle ID whose explicit
    /// App ID another team owns: strip a trailing team-like
    /// suffix (10 uppercase alphanumerics, e.g. the iLoader /
    /// AltStore ".<TEAMID>" convention) if present, then append
    /// the current team ID. Returns nil when the ID already ends
    /// with the current team ID (nothing better to try).
    /// `conflictBundleID` may name an extension; the derivation
    /// always applies to the main bundle ID, and the rewrite
    /// carries the extensions along by prefix.
    static func alternateBundleID(mainBundleID: String, conflictBundleID: String, teamID: String) -> String? {
        _ = conflictBundleID
        let components = mainBundleID.split(separator: ".").map(String.init)
        guard components.count >= 2 else { return nil }
        if let last = components.last, last.caseInsensitiveCompare(teamID) == .orderedSame {
            return nil
        }
        var base = components
        if let last = components.last,
           components.count >= 3,
           last.count == 10,
           last.allSatisfy({ $0.isUppercase || $0.isNumber }) {
            base.removeLast()
        }
        return (base + [teamID]).joined(separator: ".")
    }

    /// Portal "already registered" failures, detected by
    /// content: like 7460 and 1100, the pinned AltSign
    /// surfaces them as code 0 with the message only inside
    /// the description text.
    static func isAlreadyRegisteredError(_ error: Error) -> Bool {
        (error as NSError).localizedDescription.localizedCaseInsensitiveContains("already been registered")
    }

    /// The app group identifier to register for this team:
    /// the bundle's original group ID with the team ID
    /// appended (the AltStore/SideStore/iLoader convention),
    /// unless it already ends with this team's ID — re-signing
    /// an already-adjusted bundle must not stack suffixes.
    static func adjustedGroupIdentifier(_ groupID: String, teamID: String) -> String {
        let suffix = "." + teamID
        if groupID.lowercased().hasSuffix(suffix.lowercased()) {
            return groupID
        }
        return groupID + suffix
    }

    /// Portal result code 35 on addApplicationGroup, surfaced
    /// by the pinned AltSign as ALTAppleAPIErrorInvalidAppGroup
    /// ("The provided app group is invalid."). Detected by
    /// content like the other portal errors.
    static func isInvalidAppGroupError(_ error: Error) -> Bool {
        (error as NSError).localizedDescription.localizedCaseInsensitiveContains("app group is invalid")
    }

    /// Portal result code 1200 on assignAppGroupsToAppID:
    /// "Application Group feature should be enabled before
    /// associating the Application Groups for bundle." The
    /// App ID's Application Groups feature must be enabled
    /// (via updateAppID) before groups can be associated.
    static func isAppGroupFeatureNotEnabledError(_ error: Error) -> Bool {
        (error as NSError).localizedDescription.localizedCaseInsensitiveContains("should be enabled before associating")
    }

    static func profile(_ profileBundleID: String, matches appBundleID: String) -> Bool {
        if profileBundleID == appBundleID || profileBundleID == "*" {
            return true
        }
        if profileBundleID.hasSuffix(".*") {
            let prefix = String(profileBundleID.dropLast(1)) // keeps the dot
            return appBundleID.hasPrefix(prefix)
        }
        return false
    }

    // MARK: Package + install

    /// Whether installing this bundle replaces the running
    /// StickContainer itself (exact on-device bundle ID
    /// match). Installing the base ID while the host runs
    /// under a team-suffixed ID is a separate copy and does
    /// not terminate this process.
    static func isSelfReinstall(bundleID: String) -> Bool {
        guard let hostBundleID = InstallIdentity.current()?.hostBundleIdentifier else {
            return false
        }
        return bundleID.caseInsensitiveCompare(hostBundleID) == .orderedSame
    }

    /// Re-zips the (signed) Payload into an IPA and installs it on the
    /// device through AFC + installation_proxy.
    ///
    /// Self-reinstall (9.5.7): when the target is
    /// StickContainer itself, iOS terminates this process
    /// while the bundle is replaced — on device the app
    /// simply vanished mid-install and the next launch
    /// reported it as a crash in 「インストール実行
    /// （FFI）」. The transfer and the install are now
    /// separate steps: after the transfer completes,
    /// the expected termination is recorded before the
    /// install FFI runs so the next launch treats it as
    /// the normal ending it is. Since 9.6.4 the final
    /// install no longer waits for a user confirmation
    /// (the 9.5.7 prompt): like AltStore / SideStore,
    /// it starts automatically and the app closes as
    /// iOS replaces its bundle.
    func packageAndInstall(
        prepared: PreparedApp,
        progress: @escaping (String, Double) -> Void
    ) async throws {
        progress("パッケージを作成しています…", 0)
        let fm = FileManager.default
        let outURL = fm.temporaryDirectory.appendingPathComponent("acp-signed-\(UUID().uuidString).ipa")
        try fm.zipItem(at: prepared.workDirectory, to: outURL, shouldKeepParent: false)
        defer { try? fm.removeItem(at: outURL) }

        RefreshDiagnostics.step("デバイスへ転送")
        progress("デバイスへ転送しています…", 0)
        let remotePath = try await Task.detached(priority: .userInitiated) {
            try DeviceLink.shared.stageIPA(at: outURL) { fraction in
                progress("デバイスへ転送しています…", 0.5 * fraction)
            }
        }.value

        if Self.isSelfReinstall(bundleID: prepared.bundleID) {
            // AltStore / SideStore style (9.6.4, user
            // request): no confirmation stop after the
            // transfer. The final install starts right
            // away and the app closes automatically while
            // iOS replaces its bundle. The expected
            // termination is recorded first, and the
            // diagnostics bundle is written out BEFORE
            // the install FFI runs — after this process
            // dies, that file (in the app folder, latest
            // one only) is the guaranteed record of the
            // signing state that produced the new install,
            // whether or not the new copy ever launches.
            RefreshDiagnostics.markExpectedSelfTermination(bundleID: prepared.bundleID)
            RefreshDiagnostics.step("自己再インストール開始（自動終了）")
            CrashRecorder.writeDiagnosticsBundle(reason: "自己再インストール直前")
            progress("転送が完了しました。インストールを開始します。このアプリは自動的に終了します。終了後、もう一度開いてください。", 0.5)
            // Every sub-stage from here to the install
            // call is breadcrumbed synchronously (9.6.5):
            // on 9.6.4 the flow sat at the message above
            // and did not move until the user intervened,
            // and nothing after the message was recorded
            // anywhere the user could retrieve — so it
            // stayed unknown whether the install call was
            // ever reached. The beat is shortened to 1s
            // and bracketed by steps.
            RefreshDiagnostics.step("自動終了表示")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            RefreshDiagnostics.step("最終インストールへ進行")
        }

        RefreshDiagnostics.step("デバイスへインストール")
        progress("デバイスへインストールしています…", 0.5)
        do {
            try await Self.runFinalInstallWithWatchdog(remotePath: remotePath) { fraction in
                progress("デバイスへインストールしています…", 0.5 + 0.5 * fraction)
            }
        } catch {
            // Persist the failure (or the watchdog
            // timeout) in the breadcrumb log before the
            // error surfaces on screen (9.6.5).
            RefreshDiagnostics.step("最終インストール失敗：\(error.localizedDescription)")
            throw error
        }
        RefreshDiagnostics.step("最終インストール完了")
        progress("完了", 1)
    }

    /// Runs the final install FFI under a watchdog
    /// (9.6.5). `installation_proxy_install_with_callback`
    /// is a blocking synchronous call: if installd never
    /// answers, the 9.6.4 flow hung forever at the
    /// "closes automatically" message with no error and
    /// no record. The watchdog races the install against
    /// a 180-second timeout; a timeout records itself in
    /// the breadcrumb log and throws a Japanese error the
    /// UI shows, instead of an indefinite stall. (The
    /// blocked FFI thread itself cannot be cancelled —
    /// it stays parked on the device lock, which is the
    /// honest state: the record and the screen both say
    /// the install never answered.)
    private static func runFinalInstallWithWatchdog(
        remotePath: String,
        progress: @escaping (Double) -> Void
    ) async throws {
        let timeoutSeconds = 180
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let box = FinalInstallWatchdogBox(continuation: continuation)
            Task.detached(priority: .userInitiated) {
                do {
                    try DeviceLink.shared.installStagedIPA(remotePath: remotePath) { fraction in
                        progress(fraction)
                    }
                    box.finish(with: nil)
                } catch {
                    box.finish(with: error)
                }
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds) * 1_000_000_000)
                if box.timeout() {
                    RefreshDiagnostics.step("最終インストール応答タイムアウト（\(timeoutSeconds)秒）")
                }
            }
        }
    }
}

/// Race box for the final-install watchdog: whichever
/// of install-completion / timeout arrives first resumes
/// the continuation exactly once.
private final class FinalInstallWatchdogBox {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    func finish(with error: Error?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        guard let pending else { return }
        if let error {
            pending.resume(throwing: error)
        } else {
            pending.resume()
        }
    }

    /// Returns true when the timeout won the race (and
    /// resumed the continuation with the timeout error).
    func timeout() -> Bool {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        guard let pending else { return false }
        pending.resume(throwing: NSError(
            domain: "StickContainer",
            code: -70,
            userInfo: [NSLocalizedDescriptionKey: "インストールの応答が3分以内にありませんでした。デバイスとの接続が止まっている可能性があります。LocalDevVPNとペアリングを確認して、もう一度お試しください。"]
        ))
        return true
    }
}

// MARK: - Refresh bookkeeping

enum RefreshRegistry {
    struct Record: Codable {
        var bundleID: String
        var name: String
        var method: String
        var cachedIPAName: String
        var lastRefreshed: Date
    }

    private static let key = "refreshRegistry"

    /// Registry file inside the store home (9.5.2). Records
    /// used to live in UserDefaults.standard, which is the
    /// guest's defaults only while running as the guest:
    /// the host-side recovery runs this pipeline from the
    /// host process, where UserDefaults is the host's and
    /// the store would never see the record (or the cached
    /// IPA, which also moved under the store home). The
    /// store home is the same physical directory from both
    /// sides. Legacy UserDefaults records are merged in
    /// (visible when running as the guest) so existing
    /// refresh targets survive the move.
    private static var recordsFileURL: URL {
        SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("RefreshRegistry.json")
    }

    static var cacheDirectory: URL {
        let dir = SharedAccountStorage.storeHome
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("IPACache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func persist(_ records: [Record]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        let dir = recordsFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: recordsFileURL, options: .atomic)
        // Keep the legacy slot in sync when running as the
        // guest, so a downgrade does not lose the registry.
        if SharedAccountStorage.isStoreGuest {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func records() -> [Record] {
        var decoded: [Record] = []
        if let data = try? Data(contentsOf: recordsFileURL),
           let fileRecords = try? JSONDecoder().decode([Record].self, from: data) {
            decoded += fileRecords
        }
        if let data = UserDefaults.standard.data(forKey: key),
           let legacyRecords = try? JSONDecoder().decode([Record].self, from: data) {
            decoded += legacyRecords
        }
        // Dedupe by bundleID at the source (9.5.0), newest
        // refresh wins: every consumer keys records by
        // bundleID, and a duplicated entry must never reach
        // them (it was a launch-time fatal in MyApps).
        var byID: [String: Record] = [:]
        for record in decoded {
            if let existing = byID[record.bundleID],
               existing.lastRefreshed >= record.lastRefreshed {
                continue
            }
            byID[record.bundleID] = record
        }
        return Array(byID.values)
    }

    static func record(for bundleID: String) -> Record? {
        records().first { $0.bundleID == bundleID }
    }

    /// Caches the original IPA and remembers how the app was signed.
    static func register(bundleID: String, name: String, method: SigningMethod, originalIPA: URL) throws {
        let dest = cacheDirectory.appendingPathComponent("\(bundleID).ipa")
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.copyItem(at: originalIPA, to: dest)
        var all = records().filter { $0.bundleID != bundleID }
        all.append(Record(bundleID: bundleID, name: name, method: method.rawValue, cachedIPAName: dest.lastPathComponent, lastRefreshed: Date()))
        persist(all)
    }

    static func touch(bundleID: String) {
        var all = records()
        guard let index = all.firstIndex(where: { $0.bundleID == bundleID }) else { return }
        all[index].lastRefreshed = Date()
        persist(all)
    }

    static func remove(bundleID: String) {
        let all = records().filter { $0.bundleID != bundleID }
        persist(all)
        try? FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent("\(bundleID).ipa"))
    }
}
