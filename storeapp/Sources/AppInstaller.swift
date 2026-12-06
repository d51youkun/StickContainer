//
//  AppInstaller.swift
//  StickContainer integrated store
//
//  The install / refresh engine (9.7.0, rebuilt from
//  scratch). The layered machinery that grew up through
//  9.6.x — SigningPipeline, the InstallCoordinator state
//  machine with its certificate-takeover healing layer,
//  the transfer/install split with its watchdog race box,
//  and the separate host-recovery coordinator — is gone.
//  What remains is one straight-line flow modeled on
//  SideStore's install path (itself AltStore's):
//
//    session -> team -> certificate -> device registration
//    -> App IDs (+ features, + app groups) -> profiles
//    -> sign (modern ldid, profile entitlements)
//    -> zip -> AFC stage + installation_proxy install
//
//  Every flow — fresh install, refresh, adoption refresh,
//  host reinstall / migration — is this one function with
//  different inputs. Refresh is not a separate mechanism:
//  like SideStore, it is the same install run again on the
//  cached IPA, which renews the profiles. Signing with an
//  imported certificate pair (E-Sign etc.) skips the
//  portal steps and signs directly.
//
//  9.8.0 additions, inside the same flow: (1) when the team
//  already owns the target's team-suffixed App ID (the
//  StickContainer / StickStore IDs another installer
//  registered), the install reuses that ID instead of
//  registering a new one; (2) imported signing picks the
//  pair whose profile covers the app, so apps installed
//  with an external certificate package refresh with that
//  same certificate.
//
//  Kept from before, because they are not the install
//  mechanism: AccountStore (account / certificate custody),
//  PairingStore + DeviceLink tunnel establishment,
//  LdidSigner (the modern-ldid signing engine — the same
//  signer family SideStore ships), CrashRecorder and the
//  diagnostics breadcrumbs.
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
    /// Replaced after a bundle-ID rewrite. ALTApplication
    /// reads CFBundleIdentifier once in its initializer and
    /// caches it, so the object is reloaded from disk after
    /// a rewrite (otherwise later steps keep the IPA's
    /// original ID instead of the on-device ID).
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

enum InstallerError: LocalizedError {
    case noAppBundle
    case profileBundleIDMismatch(profile: String, app: String)
    case appIDOwnedByAnotherTeam(bundleID: String)

    var errorDescription: String? {
        switch self {
        case .noAppBundle:
            return "IPAの中にアプリが見つかりませんでした。"
        case .profileBundleIDMismatch(let profile, let app):
            return "プロファイルのバンドルID（\(profile)）がアプリ（\(app)）と一致しません。メタデータ画面でバンドルIDを合わせてください。"
        case .appIDOwnedByAnotherTeam(let bundleID):
            return "バンドルID「\(bundleID)」は別のチームで登録済みのため、このApple IDでは使えません。アカウントタブでApp ID一覧を確認するか、インストール時と同じApple IDに切り替えてください。"
        }
    }
}

/// Thread-safe cancellation flag shared by the UI layer
/// and the engine's connection wait.
final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    func reset() {
        lock.lock()
        flag = false
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

final class AppInstaller {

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
                throw InstallerError.noAppBundle
            }
            return PreparedApp(workDirectory: work, appURL: appURL, application: application)
        } catch {
            try? fm.removeItem(at: work)
            throw error
        }
    }

    /// Rewrites the app's bundle ID (and extension IDs
    /// prefixed by it) in the extracted bundles' Info.plists,
    /// then reloads the application object so nothing keeps
    /// the cached pre-rewrite ID.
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
        guard let reloaded = ALTApplication(fileURL: prepared.appURL) else {
            throw InstallerError.noAppBundle
        }
        prepared.application = reloaded
    }

    // MARK: The one install flow

    /// Signs the IPA and installs it on the device.
    /// `targetBundleID` rewrites the bundle ID before
    /// signing (adoption refresh and host reinstall install
    /// over the on-device ID; nil keeps the IPA's own ID).
    /// Returns the bundle ID actually installed, which can
    /// differ from the target when that explicit App ID
    /// belongs to another team (the current team's variant
    /// is used instead, AltStore/iLoader convention).
    func install(
        ipaURL: URL,
        targetBundleID: String?,
        method: SigningMethod,
        accountStore: AccountStore,
        importedStore: ImportedCertificateStore,
        progress: @escaping (String, Double) -> Void
    ) async throws -> String {
        var prepared = try prepare(ipaURL: ipaURL)
        defer { prepared.cleanup() }
        if let targetBundleID, targetBundleID != prepared.bundleID {
            progress("バンドルIDを変更しています…", 0)
            try rewriteBundleID(prepared: &prepared, newBundleID: targetBundleID)
        }
        return try await signAndInstall(
            prepared: &prepared,
            method: method,
            accountStore: accountStore,
            importedStore: importedStore,
            progress: progress
        )
    }

    /// Sign + package + install for an already-prepared app
    /// (the metadata screen's install button works on the
    /// prepared bundle the user just reviewed).
    func signAndInstall(
        prepared: inout PreparedApp,
        method: SigningMethod,
        accountStore: AccountStore,
        importedStore: ImportedCertificateStore,
        progress: @escaping (String, Double) -> Void
    ) async throws -> String {
        let finalBundleID: String
        switch method {
        case .appleID:
            finalBundleID = try await signWithAppleID(prepared: &prepared, accountStore: accountStore, progress: progress)
        case .importedCertificate:
            try signWithImportedCertificate(prepared: prepared, importedStore: importedStore, progress: progress)
            finalBundleID = prepared.bundleID
        }
        try await install(prepared: prepared, progress: progress)
        return finalBundleID
    }

    // MARK: Sign (Apple ID)

    /// Straight-line portal flow, with the two one-shot
    /// recoveries AltStore-style flows need in practice:
    /// session expiry (portal 1100) re-authenticates once,
    /// and an explicit App ID owned by another team falls
    /// back to the current team's variant ID once. Portal
    /// writes are fetch-then-create throughout, so a retry
    /// is safe.
    private func signWithAppleID(prepared: inout PreparedApp, accountStore: AccountStore, progress: @escaping (String, Double) -> Void) async throws -> String {
        var didReauthenticate = false
        var didBundleIDFallback = false
        while true {
            do {
                return try await signWithAppleIDOnce(prepared: &prepared, accountStore: accountStore, progress: progress)
            } catch let error as AppIDConflict {
                guard !didBundleIDFallback,
                      let alternate = Self.alternateBundleID(mainBundleID: prepared.bundleID, teamID: error.teamID),
                      alternate != prepared.bundleID else {
                    throw InstallerError.appIDOwnedByAnotherTeam(bundleID: error.bundleID)
                }
                didBundleIDFallback = true
                progress("別チームのApp IDのため、現在のアカウント用IDで入れ直します…", 0)
                try rewriteBundleID(prepared: &prepared, newBundleID: alternate)
            } catch {
                guard AccountStore.isSessionExpiredError(error) else {
                    throw error
                }
                guard !didReauthenticate else {
                    throw NSError(domain: "StickContainer", code: -23, userInfo: [NSLocalizedDescriptionKey: "Apple IDのセッションが切れました。アカウントタブからサインインし直してから、もう一度お試しください。"])
                }
                didReauthenticate = true
                progress("セッションを更新しています…", 0)
                try await accountStore.reauthenticate()
            }
        }
    }

    /// An App ID that is registered, but not to the
    /// signed-in team. Recovered by the caller deriving the
    /// current team's variant of the bundle ID.
    private struct AppIDConflict: Error {
        let bundleID: String
        let teamID: String
    }

    private func signWithAppleIDOnce(prepared: inout PreparedApp, accountStore: AccountStore, progress: @escaping (String, Double) -> Void) async throws -> String {
        progress("Apple IDでサインインしています…", 0.05)
        let (_, session, team) = try await accountStore.ensureSession()

        // Certificate: reuse the registered one, or create
        // it — taking over from an external installer's
        // certificate when that is all the team has
        // (SideStore treats certificate preparation as one
        // step of the refresh itself). AccountStore owns
        // the custody rules; the engine just asks.
        progress("証明書を準備しています…", 0.1)
        RefreshDiagnostics.step("証明書準備")
        let certificate = try await accountStore.developerCertificate(session: session, team: team, allowInstallCertificateTakeover: true)

        progress("デバイスを登録しています…", 0.15)
        try await registerDeviceIfNeeded(session: session, team: team)

        progress("App IDとプロファイルを準備しています…", 0.2)
        let profiles = try await fetchProfiles(prepared: &prepared, session: session, team: team)

        progress("署名しています…", 0.4)
        RefreshDiagnostics.step("署名")
        try await sign(prepared: prepared, certificate: certificate, profiles: profiles)
        Self.recordSigningSnapshotIfSelfReinstall(prepared: prepared, certificate: certificate, profiles: profiles)
        return prepared.bundleID
    }

    /// Device registration without lockdownd on the happy
    /// path: the host's embedded profile lists this
    /// device's UDID (it is running on it), and the team's
    /// registered-device list says whether anything is
    /// needed at all. Only a profile with no provisioned
    /// devices falls back to the FFI UDID lookup.
    private func registerDeviceIfNeeded(session: ALTAppleAPISession, team: ALTTeam) async throws {
        RefreshDiagnostics.step("登録済みデバイス一覧の取得")
        let devices = try await AltAPI.fetchDevices(team: team, session: session)
        let provisionedIDs = InstallIdentity.current()?.provisionedDeviceIDs ?? []
        if provisionedIDs.contains(where: { id in
            devices.contains { $0.identifier.caseInsensitiveCompare(id) == .orderedSame }
        }) {
            RefreshDiagnostics.step("デバイス登録済み（UDID取得を省略）")
            return
        }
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
                // previous partial run) but missing from the
                // fetched list: success for our purposes.
                guard Self.isAlreadyRegisteredError(error) else {
                    throw error
                }
            }
        }
    }

    /// One profile per bundle (app + extensions), in
    /// order. App IDs are fetched-or-registered; features
    /// derived from the bundle's entitlements are pushed
    /// BEFORE any app-group assignment (the portal rejects
    /// the assignment with result code 1200 otherwise);
    /// app groups are registered under the team-suffixed
    /// identifier (group IDs are globally unique, so the
    /// original app's groups cannot be registered verbatim
    /// under the user's team — result code 35).
    private func fetchProfiles(prepared: inout PreparedApp, session: ALTAppleAPISession, team: ALTTeam) async throws -> [ALTProvisioningProfile] {
        RefreshDiagnostics.step("App ID一覧の取得")
        var existingAppIDs = try await AltAPI.fetchAppIDs(team: team, session: session)

        // Registered-variant reuse (9.8.0): when this team
        // already has the target's team-suffixed App ID —
        // the "<bundleID>.<TEAMID>" form iLoader / AltStore
        // register, which is how the StickContainer /
        // StickStore App IDs exist in the user's account —
        // install under THAT ID instead of registering the
        // base ID as a new App ID. App ID slots are scarce
        // (10 per 7 days on free accounts), and installing
        // under the registered Stick ID is also what makes
        // the install land on the existing on-device app
        // rather than as a separate copy. The rewrite moves
        // the whole family (extensions follow by prefix), so
        // the per-app lookup below then matches each
        // registered ID exactly. Only the exact team-ID
        // suffix counts: an unrelated registered ID that
        // merely extends the base ID ("com.foo.bar.free")
        // must never capture an install of "com.foo.bar".
        if !existingAppIDs.contains(where: { Self.identifier($0.bundleIdentifier, matches: prepared.bundleID, teamID: team.identifier) }) {
            let variant = prepared.bundleID + "." + team.identifier
            if existingAppIDs.contains(where: { $0.bundleIdentifier.caseInsensitiveCompare(variant) == .orderedSame }) {
                RefreshDiagnostics.step("登録済みApp IDを再利用: \(variant)")
                try rewriteBundleID(prepared: &prepared, newBundleID: variant)
            }
        }

        var appGroupsCache: [ALTAppGroup]?
        var profiles: [ALTProvisioningProfile] = []

        for app in prepared.allApplications {
            let bundleID = app.bundleIdentifier
            RefreshDiagnostics.step("App ID準備: \(bundleID)")
            let appID = try await fetchOrRegisterAppID(
                bundleID: bundleID,
                name: app.name.isEmpty ? bundleID : app.name,
                existingAppIDs: &existingAppIDs,
                team: team,
                session: session
            )

            // Features from the bundle's entitlements.
            var features: [ALTFeature: Any] = [:]
            for entitlement in app.entitlements.keys {
                if let feature = ALTFeature(entitlement: entitlement) {
                    features[feature] = NSNumber(value: true)
                }
            }
            var featuresChanged = false
            for (feature, value) in features {
                let current = appID.features[feature] as AnyObject?
                if current == nil || !(value as AnyObject).isEqual(current) {
                    featuresChanged = true
                    break
                }
            }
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
                        // Periods become spaces in group names
                        // (the same sanitization SideStore
                        // applies).
                        let name = "StickStore " + groupID.replacingOccurrences(of: ".", with: " ")
                        RefreshDiagnostics.step("Appグループ登録: \(adjustedID)")
                        let created = try await AltAPI.addAppGroup(name: name, groupIdentifier: adjustedID, team: team, session: session)
                        appGroupsCache?.append(created)
                        assign.append(created)
                    } catch {
                        // Already-registered race: re-fetch
                        // and reuse instead of dying.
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
                        // Insurance for the 1200 ordering
                        // error: the feature update above is
                        // skipped when the local App ID copy
                        // already looks enabled, but the
                        // portal's state can lag. Force the
                        // feature on and retry once.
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
        return profiles
    }

    private func fetchOrRegisterAppID(bundleID: String, name: String, existingAppIDs: inout [ALTAppID], team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTAppID {
        if let existing = existingAppIDs.first(where: { Self.identifier($0.bundleIdentifier, matches: bundleID, teamID: team.identifier) }) {
            return existing
        }
        do {
            RefreshDiagnostics.step("App ID登録: \(bundleID)")
            let created = try await AltAPI.addAppID(name: name, bundleIdentifier: bundleID, team: team, session: session)
            existingAppIDs.append(created)
            return created
        } catch {
            // "The bundle identifier for this app has already
            // been registered." — the ID exists (registered
            // by iLoader when it installed the host, or by a
            // previous partial run) but the fetched list did
            // not match it. Re-fetch once and reuse; if it is
            // still not found, another team owns it.
            guard Self.isAlreadyRegisteredError(error) else {
                throw error
            }
            let refreshed = try await AltAPI.fetchAppIDs(team: team, session: session)
            existingAppIDs = refreshed
            if let found = refreshed.first(where: { Self.identifier($0.bundleIdentifier, matches: bundleID, teamID: team.identifier) }) {
                return found
            }
            throw AppIDConflict(bundleID: bundleID, teamID: team.identifier)
        }
    }

    // MARK: Sign (imported certificate)

    private func signWithImportedCertificate(prepared: PreparedApp, importedStore: ImportedCertificateStore, progress: @escaping (String, Double) -> Void) throws {
        // Per-app pair selection (9.8.0): with several
        // imported pairs (e.g. from certificate packages),
        // the pair whose profile covers this app is chosen
        // automatically — that is what lets an app installed
        // with an external certificate be refreshed with the
        // same certificate, no portal involved.
        guard let pair = importedStore.signingPair(for: prepared.bundleID) else {
            throw NSError(domain: "StickContainer", code: -21, userInfo: [NSLocalizedDescriptionKey: "このアプリに対応する証明書が読み込まれていません。設定から証明書パッケージ（.zip）または.p12と.mobileprovisionを取り込んでください。"])
        }
        guard Self.profile(pair.profile.bundleIdentifier, matches: prepared.bundleID) else {
            throw InstallerError.profileBundleIDMismatch(profile: pair.profile.bundleIdentifier, app: prepared.bundleID)
        }
        progress("インポートした証明書で署名しています…", 0.4)
        RefreshDiagnostics.step("署名")
        try LdidSigner.signApp(at: prepared.appURL, certificate: pair.certificate, provisioningProfiles: [pair.profile])
        Self.recordSigningSnapshotIfSelfReinstall(prepared: prepared, certificate: pair.certificate, profiles: [pair.profile])
    }

    /// Signs with the modern-ldid engine (LdidSigner),
    /// off the cooperative pool (it is synchronous).
    private func sign(prepared: PreparedApp, certificate: ALTCertificate, profiles: [ALTProvisioningProfile]) async throws {
        let appURL = prepared.appURL
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try LdidSigner.signApp(at: appURL, certificate: certificate, provisioningProfiles: profiles)
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: Package + install

    /// Zips the signed bundle and installs it through
    /// DeviceLink's single install call (AFC staging +
    /// installation_proxy), the way SideStore hands the
    /// signed app to minimuxer in one operation. There is
    /// no transfer/install split and no watchdog: for a
    /// self-reinstall the process is expected to be
    /// terminated by iOS while installd replaces the
    /// bundle, exactly as with AltStore / SideStore, and
    /// that expected ending is recorded (plus the
    /// diagnostics bundle written) before the call.
    private func install(prepared: PreparedApp, progress: @escaping (String, Double) -> Void) async throws {
        progress("パッケージを作成しています…", 0.55)
        let fm = FileManager.default
        let outURL = fm.temporaryDirectory.appendingPathComponent("acp-signed-\(UUID().uuidString).ipa")
        try fm.zipItem(at: prepared.workDirectory, to: outURL, shouldKeepParent: false)
        defer { try? fm.removeItem(at: outURL) }

        if Self.isSelfReinstall(bundleID: prepared.bundleID) {
            RefreshDiagnostics.markExpectedSelfTermination(bundleID: prepared.bundleID)
            RefreshDiagnostics.step("自己再インストール開始（自動終了）")
            CrashRecorder.writeDiagnosticsBundle(reason: "自己再インストール直前")
            progress("インストールを開始します。このアプリは自動的に終了します。終了後、もう一度開いてください。", 0.6)
        }

        RefreshDiagnostics.step("デバイスへ転送・インストール")
        try await Task.detached(priority: .userInitiated) {
            try DeviceLink.shared.installIPA(at: outURL) { fraction in
                progress("デバイスへインストールしています…", 0.6 + 0.4 * fraction)
            }
        }.value
        RefreshDiagnostics.step("インストール完了")
        progress("完了", 1)
    }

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

    // MARK: Connection wait

    /// Waits (bounded, wall-clock) for the device tunnel.
    /// Checks the pairing file first: without a usable one
    /// the tunnel can never come up. Returns a Japanese
    /// explanation on failure, nil on success.
    static func waitForConnection(token: CancellationToken, timeoutSeconds: TimeInterval = 60) async -> String? {
        if DeviceLink.shared.isConnected { return nil }
        guard PairingStore.usablePairingFileURL() != nil else {
            return "ペアリングファイルが未設定のため、デバイスに接続できません。設定の「ペアリング」から「このデバイスとペアリングする」で作成するか、LL Pairなどで書き出したファイルを読み込んでください。"
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !DeviceLink.shared.isConnected && Date() < deadline {
            if token.isCancelled { return "キャンセルしました。" }
            let probe = Task.detached { try? DeviceLink.shared.probeConnection() }
            _ = await probe.value
            if DeviceLink.shared.isConnected { break }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        if token.isCancelled { return "キャンセルしました。" }
        guard DeviceLink.shared.isConnected else {
            return "デバイスに接続できませんでした。LocalDevVPNがオンになっているか確認してください。繰り返し失敗する場合は、設定の「ペアリング」からペアリングを作り直してください。"
        }
        return nil
    }

    // MARK: Helpers

    /// Whether an identifier from Apple's list endpoints
    /// refers to the bundle/group identifier we want.
    /// AltStore matches App IDs case-insensitively, and the
    /// list can carry the team prefix; exact matching here
    /// missed IDs another installer (iLoader) had registered
    /// and the follow-up registration then died with
    /// "already been registered".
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

    /// The current team's variant of a bundle ID whose
    /// explicit App ID another team owns: strip a trailing
    /// team-like suffix (10 uppercase alphanumerics, the
    /// iLoader / AltStore ".<TEAMID>" convention) if
    /// present, then append the current team ID. Returns
    /// nil when the ID already ends with the current team
    /// ID (nothing better to try).
    static func alternateBundleID(mainBundleID: String, teamID: String) -> String? {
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

    /// The app group identifier to register for this team:
    /// the bundle's original group ID with the team ID
    /// appended (the AltStore/SideStore/iLoader convention),
    /// unless it already ends with this team's ID.
    static func adjustedGroupIdentifier(_ groupID: String, teamID: String) -> String {
        let suffix = "." + teamID
        if groupID.lowercased().hasSuffix(suffix.lowercased()) {
            return groupID
        }
        return groupID + suffix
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

    /// Portal errors the pinned AltSign surfaces as code 0
    /// with the message only inside the description text;
    /// detected by content, like 7460 / 1100.
    static func isAlreadyRegisteredError(_ error: Error) -> Bool {
        (error as NSError).localizedDescription.localizedCaseInsensitiveContains("already been registered")
    }

    static func isInvalidAppGroupError(_ error: Error) -> Bool {
        (error as NSError).localizedDescription.localizedCaseInsensitiveContains("app group is invalid")
    }

    static func isAppGroupFeatureNotEnabledError(_ error: Error) -> Bool {
        (error as NSError).localizedDescription.localizedCaseInsensitiveContains("should be enabled before associating")
    }

    /// Signing snapshot for the in-app crash record. When
    /// the app being signed is StickContainer itself, the
    /// package produced here is about to replace the
    /// running app; if the reinstalled build then fails to
    /// launch with no system crash log, this snapshot —
    /// left in the preserved data container — is what lets
    /// the next working launch compare what was signed
    /// against what the launch markers say ran.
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
            let entitlements: [String: Any] = Dictionary(
                uniqueKeysWithValues: app.entitlements.map { ($0.key.rawValue, $0.value) }
            )
            var parts: [String] = []
            for key in ["application-identifier", "com.apple.developer.team-identifier", "get-task-allow"] {
                if let value = entitlements[key] {
                    parts.append("\(key)=\(String(describing: value))")
                }
            }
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

    /// Registry file inside the store home. Records used to
    /// live in UserDefaults.standard, which is the guest's
    /// defaults only while running as the guest: the
    /// host-side recovery runs the engine from the host
    /// process, where UserDefaults is the host's and the
    /// store would never see the record (or the cached IPA,
    /// which also lives under the store home). The store
    /// home is the same physical directory from both sides.
    /// Legacy UserDefaults records are merged in (visible
    /// when running as the guest) so existing refresh
    /// targets survive.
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
        // Dedupe by bundleID at the source, newest refresh
        // wins: every consumer keys records by bundleID.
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
