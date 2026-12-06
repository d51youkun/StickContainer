//
//  AccountStore.swift
//  AltContainer integrated store
//
//  Apple ID account state: sign-in goes through AltSign's
//  ALTAppleAPI.authenticate (GSA SRP) with anisette data from
//  AnisetteClient (the AltStore Classic recipe). The session token
//  and the developer certificate are kept in the keychain so refresh
//  works across launches without re-typing the password; the
//  password itself is also kept (like AltStore does) so an expired
//  session can be renewed silently, asking for a 2FA code only when
//  Apple demands one.
//

import Foundation


/// Resume-once guard for CheckedContinuation. AltSign's
/// completion handlers are Objective-C blocks; if one ever
/// fires twice (duplicate class registration made this a real
/// risk while AltSign was statically linked into both the
/// host framework and the store guest), resuming a checked
/// continuation a second time traps and kills the app with
/// no error UI — exactly the "refresh just exits" report.
/// Every AltAPI wrapper routes through this guard.
private final class OnceResumer<T> {
    private var continuation: CheckedContinuation<T, Error>?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}

enum AltAPI {
    static func authenticate(appleID: String, password: String, anisetteData: ALTAnisetteData, verificationHandler: @escaping (@escaping (String?) -> Void) -> Void) async throws -> (ALTAccount, ALTAppleAPISession) {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.authenticate(appleID: appleID, password: password, anisetteData: anisetteData, verificationHandler: verificationHandler) { account, session, error in
                if let account, let session {
                    once.resume(returning: (account, session))
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "サインインに失敗しました"]))
                }
            }
        }
    }

    static func fetchTeams(account: ALTAccount, session: ALTAppleAPISession) async throws -> [ALTTeam] {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                if let teams {
                    once.resume(returning: teams)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "チームの取得に失敗しました"]))
                }
            }
        }
    }

    static func fetchDevices(team: ALTTeam, session: ALTAppleAPISession) async throws -> [ALTDevice] {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.fetchDevices(for: team, session: session) { devices, error in
                if let devices {
                    once.resume(returning: devices)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "デバイス一覧の取得に失敗しました"]))
                }
            }
        }
    }

    static func registerDevice(name: String, identifier: String, team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTDevice {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.registerDevice(name: name, identifier: identifier, team: team, session: session) { device, error in
                if let device {
                    once.resume(returning: device)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "デバイスの登録に失敗しました"]))
                }
            }
        }
    }

    static func fetchCertificates(team: ALTTeam, session: ALTAppleAPISession) async throws -> [ALTCertificate] {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.fetchCertificates(for: team, session: session) { certificates, error in
                if let certificates {
                    once.resume(returning: certificates)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "証明書一覧の取得に失敗しました"]))
                }
            }
        }
    }

    static func addCertificate(machineName: String, team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTCertificate {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.addCertificate(machineName: machineName, to: team, session: session) { certificate, error in
                if let certificate {
                    once.resume(returning: certificate)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "証明書の作成に失敗しました"]))
                }
            }
        }
    }

    static func revokeCertificate(_ certificate: ALTCertificate, team: ALTTeam, session: ALTAppleAPISession) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.revoke(certificate, for: team, session: session) { _, error in
                if let error {
                    once.resume(throwing: error)
                } else {
                    once.resume(returning: ())
                }
            }
        }
    }

    static func fetchAppIDs(team: ALTTeam, session: ALTAppleAPISession) async throws -> [ALTAppID] {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.fetchAppIDs(for: team, session: session) { appIDs, error in
                if let appIDs {
                    once.resume(returning: appIDs)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "App ID一覧の取得に失敗しました"]))
                }
            }
        }
    }

    static func addAppID(name: String, bundleIdentifier: String, team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTAppID {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.addAppID(withName: name, bundleIdentifier: bundleIdentifier, team: team, session: session) { appID, error in
                if let appID {
                    once.resume(returning: appID)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "App IDの作成に失敗しました"]))
                }
            }
        }
    }

    static func updateAppID(_ appID: ALTAppID, team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTAppID {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.update(appID, team: team, session: session) { updated, error in
                if let updated {
                    once.resume(returning: updated)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "App IDの更新に失敗しました"]))
                }
            }
        }
    }

    static func deleteAppID(_ appID: ALTAppID, team: ALTTeam, session: ALTAppleAPISession) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.delete(appID, for: team, session: session) { success, error in
                if success {
                    once.resume(returning: ())
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "App IDの削除に失敗しました"]))
                }
            }
        }
    }

    static func fetchProvisioningProfile(for appID: ALTAppID, team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTProvisioningProfile {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.fetchProvisioningProfile(for: appID, team: team, session: session) { profile, error in
                if let profile {
                    once.resume(returning: profile)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "プロビジョニングプロファイルの取得に失敗しました"]))
                }
            }
        }
    }

    static func fetchAppGroups(team: ALTTeam, session: ALTAppleAPISession) async throws -> [ALTAppGroup] {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.fetchAppGroups(for: team, session: session) { groups, error in
                if let groups {
                    once.resume(returning: groups)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Appグループ一覧の取得に失敗しました"]))
                }
            }
        }
    }

    static func addAppGroup(name: String, groupIdentifier: String, team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTAppGroup {
        try await withCheckedThrowingContinuation { continuation in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.addAppGroup(withName: name, groupIdentifier: groupIdentifier, team: team, session: session) { group, error in
                if let group {
                    once.resume(returning: group)
                } else {
                    once.resume(throwing: error ?? NSError(domain: "StickContainer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Appグループの作成に失敗しました"]))
                }
            }
        }
    }

    static func assignAppID(_ appID: ALTAppID, toGroups groups: [ALTAppGroup], team: ALTTeam, session: ALTAppleAPISession) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceResumer(continuation)
            ALTAppleAPI.shared.assign(appID, to: groups, team: team, session: session) { _, error in
                if let error {
                    once.resume(throwing: error)
                } else {
                    once.resume(returning: ())
                }
            }
        }
    }
}

// MARK: - Certificate preparation state

/// Why preparing a developer certificate stopped without a
/// raw portal error being the user's problem.
enum CertificatePreparationError: LocalizedError {
    /// The only certificate registered for the team is the one
    /// this app itself was installed with (iLoader / E-Sign).
    /// It must not be revoked automatically — that would
    /// invalidate this app — so creation is blocked until the
    /// user runs the migration flow from Settings.
    case installCertificateOnly
    /// Explicit new-certificate creation was requested while
    /// certificates are still registered for the team and the
    /// caller did not confirm revoking them. Apple allows one
    /// current development certificate per team (portal error
    /// 7460), so creation cannot proceed until the existing
    /// ones are revoked — which must never happen silently,
    /// least of all for the install certificate.
    case existingCertificatesRequireRevocation
    /// Explicit new-certificate creation would have to revoke
    /// the certificate this app itself was installed with.
    /// The normal create-new route must never do that (9.5.1):
    /// on device, revoking the install certificate and then
    /// creating a replacement left the host profile pointing
    /// at the revoked certificate, JIT-less guest signing
    /// failed with F_ADDFILESIGS_RETURN EPERM, and the
    /// StickStore guest stopped launching. Only the migration
    /// flow may revoke it, because it reinstalls the host with
    /// the replacement certificate in the same run.
    case installCertificateRevocationBlocked

    var errorDescription: String? {
        switch self {
        case .installCertificateOnly:
            return "インストールに使われた証明書だけが登録済みで、その秘密鍵はこの端末にありません。本体設定 → Apple ID →「復旧」の「移行して復旧」から、証明書を作り直して本体を入れ直すまで一括で行ってください。"
        case .existingCertificatesRequireRevocation:
            return "既存の開発者証明書が登録されているため、新しい証明書を作成できません。「既存を失効して新しい証明書を作成」から、失効を承知のうえ作り直してください。"
        case .installCertificateRevocationBlocked:
            return "本体のインストールに使われた証明書が含まれているため、通常の証明書再作成では失効できません。本体設定 → Apple ID →「復旧」の「移行して復旧」で、証明書の作り直しから本体の入れ直しまで一括で行ってください。"
        }
    }
}

// MARK: - Account store

@MainActor
final class AccountStore: ObservableObject {
    @Published private(set) var account: ALTAccount?
    @Published private(set) var team: ALTTeam?
    @Published var isVerificationCodeNeeded = false
    /// Why preparing the developer certificate last failed, if it
    /// did. Surfaced in Settings: until 9.1.0 these failures were
    /// swallowed whole, so sign-in "succeeded", no .p12 was ever
    /// stored, and both refresh (error 7460) and the host-side
    /// certificate import ("no certificate") failed downstream.
    @Published private(set) var certificateError: String?
    @Published private(set) var hasDeveloperCertificate = false
    /// Single-flight guard for ensureSigningCertificate (9.5.0):
    /// launch task, settings appearance and sign-in completion
    /// can all call it; two concurrent creations would race the
    /// certificate slot (7460 / revoked-under-us).
    private var ensureCertificateInFlight = false
    /// True when certificate creation is blocked because the
    /// team's only registered certificate is the one this app
    /// was installed with. Settings shows the migration flow
    /// instead of an error in this state.
    @Published private(set) var certificateBlockedByInstallCertificate = false
    /// True when the most recent takeover-allowed certificate
    /// preparation had to revoke the certificate this app was
    /// installed with in order to create the store's own
    /// (SideStore-style single signing identity, 9.6.0).
    /// Whoever observes this MUST reinstall the host with the
    /// new certificate in the same run: the host's embedded
    /// profile still points at the revoked certificate, so
    /// leaving it would strand the host exactly like the
    /// pre-9.5.1 revocation accidents. InstallCoordinator
    /// checks (and clears) this after every signing
    /// operation; HostRecovery reinstalls the host itself.
    private(set) var certificateTakeoverOccurred = false

    func resetCertificateTakeover() {
        certificateTakeoverOccurred = false
    }

    /// In-operation memo of the prepared developer
    /// certificate (9.6.0). Refresh signs every app through
    /// developerCertificate(), whose reuse path otherwise
    /// re-fetches the portal's certificate list once per
    /// app — one network round trip, and one failure
    /// point, per app. SideStore's refresh prepares its
    /// certificate once and reuses it for the whole run;
    /// this memo does the same. It is keyed to the stored
    /// .p12's serial (checked locally, no portal call), so
    /// a flow that replaces the stored certificate
    /// invalidates it, and the clearing paths
    /// (clearStoredDeveloperCertificate, createCertificate)
    /// drop it explicitly as well.
    private var preparedCertificateMemo: (serial: String, teamID: String, certificate: ALTCertificate, preparedAt: Date)?
    /// How this app was installed (team / signing certificate),
    /// auto-detected from the host's embedded provisioning
    /// profile. Shown in Settings under インストール情報.
    @Published private(set) var installIdentity: InstallIdentity.Info?
    /// Saved accounts (host and store share them through
    /// SharedAccountStorage), for the account tab's switcher.
    @Published private(set) var savedAccountSummaries: [SavedAccountSummary] = []
    /// The signed-in team's App IDs, for the account tab.
    @Published private(set) var appIDs: [ALTAppID] = []
    @Published private(set) var isLoadingAppIDs = false
    @Published private(set) var appIDError: String?

    private var savedAccounts: [SavedAccountRecord] = []

    private(set) var session: ALTAppleAPISession?
    private var pendingCodeCompletion: ((String?) -> Void)?

    private enum Keys {
        static let appleID = "accountAppleID"
        static let password = "accountPassword"
        static let dsid = "sessionDSID"
        static let authToken = "sessionAuthToken"
        static let accountIdentifier = "accountIdentifier"
        static let teamIdentifier = "teamIdentifier"
        static let certificateP12 = "signingCertificateP12"
        static let certificateSerial = "signingCertificateSerial"
    }

    var isSignedIn: Bool { account != nil }
    var appleID: String? { account?.appleID }

    /// Serial of the stored developer certificate, if any.
    var developerCertificateSerial: String? {
        Keychain.string(forKey: Keys.certificateSerial) ?? CertMirror.developerSerial()
    }

    /// Whether the stored developer certificate is the same
    /// certificate the host's embedded provisioning profile
    /// was issued for. `nil` when either side is unknown.
    /// A mismatch is the state left behind by revoking the
    /// install certificate and creating a replacement without
    /// reinstalling the host: JIT-less signing and guest
    /// launch can then fail even though the replacement
    /// certificate itself is valid and in the same team.
    /// The recovery is to refresh/reinstall the host with the
    /// stored certificate — not to create yet another one.
    var developerCertificateMatchesInstallProfile: Bool? {
        guard let serial = developerCertificateSerial,
              let identity = installIdentity,
              !identity.certificateSerials.isEmpty else {
            return nil
        }
        // A different team's certificate is expected to differ
        // from the install profile; that is not the broken
        // same-team replacement state this check is for.
        if let teamIdentifier = team?.identifier ?? Keychain.string(forKey: Keys.teamIdentifier),
           !identity.teamIdentifiers.isEmpty,
           !identity.teamIdentifiers.contains(teamIdentifier) {
            return nil
        }
        let normalized = InstallIdentity.normalizedSerial(serial)
        return identity.certificateSerials.contains {
            InstallIdentity.normalizedSerial($0) == normalized
        }
    }

    init() {
        // In-app crash record (9.6.3): install the crash
        // handlers and mark the launch start. The C
        // constructor (CrashRecorderBootstrap.c) normally
        // does this at image load; this call is the
        // fallback for any context where the constructor
        // did not run, and is a no-op when it did.
        CrashRecorder.bootstrap()
        // Earliest store object at launch: start the launch
        // breadcrumb log here (9.5.0) so a crash in account
        // loading itself is named on the next launch. No-op
        // in the host (shared sources; LaunchDiagnostics is
        // gated on the store guest).
        LaunchDiagnostics.begin()
        LaunchDiagnostics.step("アカウント読み込み")
        installIdentity = InstallIdentity.current()
        var state = SharedAccountStorage.load()
        savedAccounts = state.accounts
        if savedAccounts.isEmpty,
           let legacyAppleID = Keychain.string(forKey: Keys.appleID),
           let legacyPassword = Keychain.string(forKey: Keys.password) {
            // Migrate the single 9.3.x account (keychain-only)
            // into the shared saved-accounts file.
            let record = SavedAccountRecord(
                appleID: legacyAppleID,
                password: legacyPassword,
                accountIdentifier: Keychain.string(forKey: Keys.accountIdentifier),
                dsid: Keychain.string(forKey: Keys.dsid),
                authToken: Keychain.string(forKey: Keys.authToken),
                teamIdentifier: Keychain.string(forKey: Keys.teamIdentifier),
                teamName: nil,
                certificateP12: Keychain.data(forKey: Keys.certificateP12) ?? CertMirror.developerP12(),
                certificateSerial: Keychain.string(forKey: Keys.certificateSerial) ?? CertMirror.developerSerial(),
                lastUsedAt: Date()
            )
            savedAccounts = [record]
            state.accounts = savedAccounts
            state.activeAppleID = legacyAppleID
            SharedAccountStorage.save(state)
        }
        if let activeAppleID = state.activeAppleID,
           let record = savedAccounts.first(where: { $0.id == activeAppleID.lowercased() }) {
            activateRecord(record)
        }
        refreshSummaries()
    }

    // MARK: Saved accounts (shared with the host)

    private func refreshSummaries() {
        let activeID = account?.appleID.lowercased()
        // Dedupe by account id (9.5.0): summary identity is the
        // lowercased Apple ID, and a duplicated record (shared
        // file written by both sides) must not produce two rows
        // with the same identity. Keep the most recently used.
        var byID: [String: SavedAccountRecord] = [:]
        for record in savedAccounts {
            if let existing = byID[record.id], existing.lastUsedAt >= record.lastUsedAt {
                continue
            }
            byID[record.id] = record
        }
        savedAccountSummaries = Array(byID.values)
            .sorted {
                if ($0.id == activeID) != ($1.id == activeID) { return $0.id == activeID }
                return $0.lastUsedAt > $1.lastUsedAt
            }
            .map {
                SavedAccountSummary(
                    appleID: $0.appleID,
                    teamName: $0.teamName,
                    teamIdentifier: $0.teamIdentifier,
                    hasCertificate: $0.certificateP12 != nil,
                    isActive: $0.id == activeID
                )
            }
    }

    /// Makes a saved account the active one: restores its
    /// credentials/session/team into the legacy keychain slots
    /// (host certificate import and older code read those) and
    /// its certificate into the keychain + file mirror. An
    /// account without a certificate clears the previous
    /// account's certificate instead of inheriting it — until
    /// 9.3.3 signing in with a second Apple ID kept the first
    /// account's .p12 around.
    private func activateRecord(_ record: SavedAccountRecord) {
        let restored = ALTAccount()
        restored.appleID = record.appleID
        restored.identifier = record.accountIdentifier ?? ""
        account = restored
        session = nil
        team = nil
        certificateError = nil
        certificateBlockedByInstallCertificate = false
        appIDs = []
        appIDError = nil
        Keychain.setString(record.appleID, forKey: Keys.appleID)
        Keychain.setString(record.password, forKey: Keys.password)
        if let identifier = record.accountIdentifier {
            Keychain.setString(identifier, forKey: Keys.accountIdentifier)
        }
        if let dsid = record.dsid {
            Keychain.setString(dsid, forKey: Keys.dsid)
        } else {
            Keychain.remove(forKey: Keys.dsid)
        }
        if let token = record.authToken {
            Keychain.setString(token, forKey: Keys.authToken)
        } else {
            Keychain.remove(forKey: Keys.authToken)
        }
        if let teamID = record.teamIdentifier {
            Keychain.setString(teamID, forKey: Keys.teamIdentifier)
        } else {
            Keychain.remove(forKey: Keys.teamIdentifier)
        }
        activateCertificate(from: record)
        refreshSummaries()
    }

    private func activateCertificate(from record: SavedAccountRecord?) {
        // Only activate a .p12 that parses with the canonical
        // password. Its own serial is authoritative: a missing
        // or differently formatted stored serial must not cause
        // a usable private key to be dropped. An unparseable
        // copy is kept in the record (9.5.5) but not activated;
        // the next preparation recreates and overwrites it.
        if let p12 = record?.certificateP12,
           let parsed = ALTCertificate(p12Data: p12, password: CertMirror.developerP12Password) {
            let serial = parsed.serialNumber
            if let recordID = record?.id,
               let index = savedAccounts.firstIndex(where: { $0.id == recordID }),
               savedAccounts[index].certificateSerial != serial {
                savedAccounts[index].certificateSerial = serial
                SharedAccountStorage.update {
                    $0.accounts = savedAccounts
                }
            }
            Keychain.set(p12, forKey: Keys.certificateP12)
            Keychain.setString(serial, forKey: Keys.certificateSerial)
            CertMirror.syncDeveloper(p12: p12, serial: serial)
            hasDeveloperCertificate = true
        } else {
            // Keep the record's .p12 bytes (9.5.5): a parse
            // failure here may be transient (framework load
            // context, a copy written by a newer build), and
            // clearing the record made "証明書なし"
            // permanent after an external reinstall even
            // though the private key was still on disk.
            // Only the keychain/mirror copies are dropped so
            // nothing signs with unusable data this session;
            // ensureSigningCertificate recreates and
            // overwrites the record when creation succeeds.
            Keychain.remove(forKey: Keys.certificateP12)
            Keychain.remove(forKey: Keys.certificateSerial)
            CertMirror.clearDeveloper()
            hasDeveloperCertificate = false
            if record?.certificateP12 != nil {
                certificateError = "保存済み証明書を読み取れませんでした。「証明書を用意」で作り直してください。"
            }
        }
    }

    /// Upserts the active account (credentials, session, team,
    /// certificate) into the shared saved-accounts file and
    /// marks it active, so the other side (host <-> store) sees
    /// the same account on its next launch / reload.
    private func persistActiveAccount() {
        guard let account,
              let password = Keychain.string(forKey: Keys.password) else {
            return
        }
        var record = savedAccounts.first(where: { $0.id == account.appleID.lowercased() })
            ?? SavedAccountRecord(appleID: account.appleID, password: password, lastUsedAt: Date())
        record.appleID = account.appleID
        record.password = password
        record.accountIdentifier = account.identifier
        record.dsid = session?.dsid ?? Keychain.string(forKey: Keys.dsid)
        record.authToken = session?.authToken ?? Keychain.string(forKey: Keys.authToken)
        if let team {
            record.teamIdentifier = team.identifier
            record.teamName = team.name
        }
        // Persist only a .p12 that parses with the canonical
        // password; a broken copy must not be carried into the
        // shared record, where it would shadow every later
        // preparation attempt on both sides. But when the
        // candidate is missing/unparseable, keep whatever the
        // record already holds (9.5.5): nil-ing it here is
        // how a transient keychain/mirror miss turned into
        // permanent "証明書なし" after an external
        // reinstall.
        let candidateP12 = Keychain.data(forKey: Keys.certificateP12) ?? CertMirror.developerP12()
        if let candidateP12,
           let parsed = ALTCertificate(p12Data: candidateP12, password: CertMirror.developerP12Password) {
            record.certificateP12 = candidateP12
            record.certificateSerial = parsed.serialNumber
        }
        record.lastUsedAt = Date()
        savedAccounts.removeAll { $0.id == record.id }
        savedAccounts.append(record)
        SharedAccountStorage.update {
            $0.accounts = savedAccounts
            $0.activeAppleID = record.appleID
        }
        refreshSummaries()
    }

    /// Re-reads the shared file (the other side may have signed
    /// in, switched or signed out since this store was created).
    func reloadSharedState() {
        let state = SharedAccountStorage.load()
        savedAccounts = state.accounts
        if let activeAppleID = state.activeAppleID,
           let record = savedAccounts.first(where: { $0.id == activeAppleID.lowercased() }) {
            if account?.appleID.lowercased() != record.id || session == nil {
                // Different account, or same account whose
                // session/certificate may have been refreshed on
                // the other side.
                activateRecord(record)
            }
        } else if state.activeAppleID == nil, !state.accounts.isEmpty, account != nil {
            // Signed out on the other side. Reflect it in
            // memory only (9.5.5): this passive reload used
            // to also wipe the keychain slots and the
            // certificate mirror, so any transient nil
            // activeAppleID (a racy read-modify-write from
            // the other process, a damaged shared file)
            // permanently destroyed the session and the
            // JIT-less certificate on this side too. The
            // explicit signOut() still clears everything.
            account = nil
            session = nil
            team = nil
            appIDs = []
            hasDeveloperCertificate = false
        }
        refreshSummaries()
    }

    /// Switches the active account to a saved one, validating
    /// the session (re-authenticating with the stored password
    /// when needed; 2FA only when Apple demands it) and making
    /// sure its developer certificate exists.
    func switchAccount(to appleID: String) async throws {
        reloadSharedState()
        guard let record = savedAccounts.first(where: { $0.id == appleID.lowercased() }) else {
            throw NSError(domain: "StickContainer", code: -5, userInfo: [NSLocalizedDescriptionKey: "保存済みアカウントが見つかりませんでした。"])
        }
        if account?.appleID.lowercased() == record.id, session != nil {
            await ensureSigningCertificate()
            return
        }
        persistActiveAccount()
        activateRecord(record)
        SharedAccountStorage.update {
            $0.accounts = savedAccounts
            $0.activeAppleID = record.appleID
        }
        do {
            _ = try await ensureSession()
            await ensureSigningCertificate()
            persistActiveAccount()
        } catch {
            persistActiveAccount()
            throw error
        }
    }

    /// Removes a saved account (credentials, session and its
    /// certificate) from this device. Signing out alone keeps
    /// the saved account for switching.
    func removeSavedAccount(appleID: String) {
        if account?.appleID.lowercased() == appleID.lowercased() {
            signOut()
        }
        savedAccounts.removeAll { $0.id == appleID.lowercased() }
        SharedAccountStorage.update {
            $0.accounts = savedAccounts
            if $0.activeAppleID?.lowercased() == appleID.lowercased() {
                $0.activeAppleID = nil
            }
        }
        refreshSummaries()
    }

    // MARK: App IDs (account tab)

    func refreshAppIDs() async {
        guard isSignedIn else {
            appIDs = []
            return
        }
        isLoadingAppIDs = true
        defer { isLoadingAppIDs = false }
        do {
            let (_, session, team) = try await ensureSession()
            let fetched = try await AltAPI.fetchAppIDs(team: team, session: session)
            appIDs = fetched.sorted {
                let lhs = $0.expirationDate ?? .distantFuture
                let rhs = $1.expirationDate ?? .distantFuture
                if lhs != rhs { return lhs < rhs }
                return $0.bundleIdentifier.localizedCaseInsensitiveCompare($1.bundleIdentifier) == .orderedAscending
            }
            appIDError = nil
            persistActiveAccount()
        } catch {
            appIDError = "App ID一覧を取得できませんでした: \(error.localizedDescription)"
        }
    }

    func deleteAppID(_ appID: ALTAppID) async throws {
        let (_, session, team) = try await ensureSession()
        try await AltAPI.deleteAppID(appID, team: team, session: session)
        appIDs.removeAll { $0.identifier == appID.identifier }
    }

    func submitVerificationCode(_ code: String?) {
        isVerificationCodeNeeded = false
        let completion = pendingCodeCompletion
        pendingCodeCompletion = nil
        completion?(code)
    }

    private func requestVerificationCode(_ completion: @escaping (String?) -> Void) {
        pendingCodeCompletion = completion
        isVerificationCodeNeeded = true
    }

    /// Full sign-in. Retries once with a fresh anisette identity if the
    /// first attempt fails (Apple occasionally rejects a stale adi.pb).
    func signIn(appleID: String, password: String) async throws {
        do {
            try await performSignIn(appleID: appleID, password: password)
        } catch {
            AnisetteClient.shared.resetIdentity()
            try await performSignIn(appleID: appleID, password: password)
        }
    }

    private func performSignIn(appleID: String, password: String) async throws {
        let anisetteData = try await AnisetteClient.shared.fetchAnisetteData()
        let (account, session) = try await AltAPI.authenticate(
            appleID: appleID,
            password: password,
            anisetteData: anisetteData,
            verificationHandler: { [weak self] completion in
                Task { @MainActor in
                    self?.requestVerificationCode(completion)
                }
            }
        )
        // Save the outgoing account before replacing it, then
        // restore this account's own certificate (or clear the
        // previous account's) so accounts never inherit each
        // other's .p12.
        if self.account?.appleID.lowercased() != appleID.lowercased() {
            persistActiveAccount()
        }
        self.account = account
        self.session = session
        team = nil
        appIDs = []
        activateCertificate(from: savedAccounts.first(where: { $0.id == appleID.lowercased() }))
        Keychain.setString(appleID, forKey: Keys.appleID)
        Keychain.setString(password, forKey: Keys.password)
        Keychain.setString(account.identifier, forKey: Keys.accountIdentifier)
        Keychain.setString(session.dsid, forKey: Keys.dsid)
        Keychain.setString(session.authToken, forKey: Keys.authToken)
        let loadedTeam = try await loadTeam(account: account, session: session)
        team = loadedTeam
        persistActiveAccount()
        // Create the signing certificate right away, not at the
        // first install: the host's "import certificate from the
        // store" and this store's certificate export both read the
        // stored .p12, and until 9.0.0 it only appeared after the
        // first signing operation, so a user who had merely signed
        // in was told (wrongly) that no certificate exists.
        // Failure here must not fail the sign-in itself; signing
        // flows retry on demand. The failure is recorded and
        // shown in Settings (until 9.1.0 it vanished silently,
        // which is how sign-in could "succeed" while no usable
        // certificate was ever stored).
        do {
            _ = try await developerCertificate(session: session, team: loadedTeam)
        } catch {
            recordCertificateError(error)
        }
        persistActiveAccount()
    }

    /// Ensures the developer certificate exists in the keychain,
    /// creating it if needed. Called at launch when the account
    /// was restored from a previous sign-in (the certificate may
    /// predate the sign-in-time creation, e.g. accounts signed in
    /// on 9.0.0 or earlier). No-ops when signed out or when the
    /// .p12 is already stored (keychain or file mirror). Failures
    /// are recorded in certificateError and shown in Settings.
    func ensureSigningCertificate() async {
        guard !ensureCertificateInFlight else { return }
        ensureCertificateInFlight = true
        defer { ensureCertificateInFlight = false }
        if let stored = Keychain.data(forKey: Keys.certificateP12) ?? CertMirror.developerP12() {
            // Presence is not enough: a .p12 left behind by an
            // older build may not parse with the canonical
            // password at all (the host import then fails with
            // "password mismatch" forever). Validate through
            // the exact read path the host uses; a broken copy
            // is discarded here so the creation below replaces
            // it with a fresh, verified one.
            if ALTCertificate(p12Data: stored, password: CertMirror.developerP12Password) != nil {
                hasDeveloperCertificate = true
                return
            }
            clearStoredDeveloperCertificate()
        }
        guard appleID != nil else { return }
        do {
            let (_, session, team) = try await ensureSession()
            _ = try await developerCertificate(session: session, team: team)
        } catch {
            // Non-fatal: install / refresh flows retry on demand.
            recordCertificateError(error)
        }
    }

    /// Prepares (validates or creates) the active account's
    /// developer certificate and returns its .p12 data. The host
    /// settings screen uses this to obtain the JIT-less
    /// certificate by signing in on the host itself, without
    /// going through StickStore first.
    ///
    /// `allowInstallCertificateTakeover` (9.6.0) is for
    /// callers that reinstall the host with the prepared
    /// certificate in the same run (HostRecovery): preparation
    /// may then take over from the install certificate
    /// SideStore-style instead of throwing
    /// `installCertificateOnly`. See developerCertificate().
    func prepareDeveloperCertificate(allowInstallCertificateTakeover: Bool = false) async throws -> Data {
        // Fine-grained breadcrumbs (9.5.6): migration
        // recovery died inside this phase on device
        // (9.5.5, 「現在の証明書を確認しています…」)
        // with no finer step recorded. Each sub-call
        // below now names itself before it runs.
        RecoveryDiagnosticsLog.step("証明書確認：セッション確保")
        let (_, session, team) = try await ensureSession()
        RecoveryDiagnosticsLog.step("証明書確認：証明書準備")
        let certificate = try await developerCertificate(session: session, team: team, allowInstallCertificateTakeover: allowInstallCertificateTakeover)
        RecoveryDiagnosticsLog.step("証明書確認：書き出し・同期")
        return try exportAndSyncDeveloperCertificate(certificate)
    }

    /// What explicit new-certificate creation would have to
    /// revoke first. The host settings screen asks this before
    /// showing its confirmation dialog, so the dialog can say
    /// exactly what is at stake — in particular whether the
    /// certificate this app itself was installed with is
    /// among them (the normal route refuses to revoke that
    /// one at all; only migration may, with a reinstall).
    struct NewCertificateRevocationRequirement {
        let certificateCount: Int
        let includesInstallCertificate: Bool
    }

    func newCertificateRevocationRequirement() async throws -> NewCertificateRevocationRequirement {
        let (_, session, team) = try await ensureSession()
        let registered = try await AltAPI.fetchCertificates(team: team, session: session)
        let installSerials = Set((InstallIdentity.current()?.certificateSerials ?? [])
            .map { InstallIdentity.normalizedSerial($0) })
        return NewCertificateRevocationRequirement(
            certificateCount: registered.count,
            includesInstallCertificate: registered.contains {
                installSerials.contains(InstallIdentity.normalizedSerial($0.serialNumber))
            })
    }

    /// Explicitly creates a brand-new developer certificate,
    /// even when a usable one is already stored (the host
    /// settings screen's 「新しい証明書を作成」). Unlike
    /// prepareDeveloperCertificate(), which reuses the stored
    /// certificate, this always goes through CSR creation.
    ///
    /// Apple allows one current development certificate per
    /// team, so any registered certificates block creation
    /// (portal error 7460). They are revoked ONLY when
    /// `revokingExisting` is true, which the caller sets
    /// after showing a confirmation dialog that spells out
    /// the impact (apps signed with the old certificate stop
    /// launching). Without that confirmation this throws
    /// existingCertificatesRequireRevocation instead of
    /// touching anything.
    ///
    /// The install certificate is never revoked here, even
    /// with confirmation (9.5.1): replacing it without
    /// reinstalling the host leaves the embedded profile
    /// pointing at a revoked certificate, which broke both
    /// JIT-less signing (F_ADDFILESIGS_RETURN EPERM) and
    /// StickStore guest launch on device. That replacement
    /// belongs to the migration flow, which reinstalls the
    /// host with the new certificate in the same run.
    ///
    /// On success the new certificate is synced to the
    /// keychain, the CertMirror and the shared account
    /// storage, so StickStore sees it too, and its .p12 is
    /// returned for installation as the host's JIT-less
    /// certificate.
    func createNewDeveloperCertificate(revokingExisting: Bool) async throws -> Data {
        let (_, session, team) = try await ensureSession()
        let registered = try await AltAPI.fetchCertificates(team: team, session: session)
        let installSerials = Set((InstallIdentity.current()?.certificateSerials ?? [])
            .map { InstallIdentity.normalizedSerial($0) })
        if registered.contains(where: {
            installSerials.contains(InstallIdentity.normalizedSerial($0.serialNumber))
        }) {
            throw CertificatePreparationError.installCertificateRevocationBlocked
        }
        if !registered.isEmpty {
            guard revokingExisting else {
                throw CertificatePreparationError.existingCertificatesRequireRevocation
            }
            for existing in registered {
                try await AltAPI.revokeCertificate(existing, team: team, session: session)
            }
        }
        // Every stored copy belongs to a certificate that is
        // now revoked (or superseded); discard them so nothing
        // can resurrect the old .p12 from the mirror or the
        // shared account record.
        clearStoredDeveloperCertificate(clearRecord: true)
        do {
            let certificate = try await createCertificate(session: session, team: team)
            return try exportAndSyncDeveloperCertificate(certificate)
        } catch {
            // A pending CSR can still block creation (7460)
            // even after revoking everything listed. There is
            // nothing left we may revoke, so say so plainly
            // instead of surfacing the raw portal error.
            if Self.isCertificateExistsError(error) {
                throw NSError(domain: "StickContainer", code: -36, userInfo: [NSLocalizedDescriptionKey: "既存の証明書を失効しましたが、新しい証明書を作成できませんでした。保留中の証明書リクエストがある可能性があります。時間をおいてもう一度お試しください。"])
            }
            throw error
        }
    }

    /// Re-exports a validated certificate object and syncs
    /// the bytes to the keychain, the CertMirror and the
    /// shared account storage, verifying the bytes parse
    /// back with the canonical password instead of re-reading
    /// whatever happens to sit in the stores. The data handed
    /// to the host is therefore exactly the data this side
    /// just proved readable through the host's own read path.
    private func exportAndSyncDeveloperCertificate(_ certificate: ALTCertificate) throws -> Data {
        guard let p12 = certificate.p12Data(),
              InstallIdentity.normalizedSerial(ALTCertificate(p12Data: p12, password: CertMirror.developerP12Password)?.serialNumber ?? "") == InstallIdentity.normalizedSerial(certificate.serialNumber) else {
            throw NSError(domain: "StickContainer", code: -32, userInfo: [NSLocalizedDescriptionKey: "証明書データを取得できませんでした。"])
        }
        Keychain.set(p12, forKey: Keys.certificateP12)
        Keychain.setString(certificate.serialNumber, forKey: Keys.certificateSerial)
        CertMirror.syncDeveloper(p12: p12, serial: certificate.serialNumber)
        markCertificateReady()
        persistActiveAccount()
        return p12
    }

    /// Discards the keychain and file-mirror copies of the
    /// developer certificate. The saved-account record's
    /// .p12 is kept unless `clearRecord` is true (9.5.5):
    /// callers that merely found an unparseable copy must
    /// not destroy the only remaining private key bytes —
    /// the next preparation overwrites the record when
    /// creation succeeds. Callers that just revoked the
    /// certificate pass true, because the record would
    /// otherwise resurrect a revoked certificate.
    private func clearStoredDeveloperCertificate(clearRecord: Bool = false) {
        Keychain.remove(forKey: Keys.certificateP12)
        Keychain.remove(forKey: Keys.certificateSerial)
        CertMirror.clearDeveloper()
        preparedCertificateMemo = nil
        hasDeveloperCertificate = false
        if clearRecord,
           let activeID = account?.appleID.lowercased(),
           let index = savedAccounts.firstIndex(where: { $0.id == activeID }) {
            savedAccounts[index].certificateP12 = nil
            savedAccounts[index].certificateSerial = nil
            SharedAccountStorage.update {
                $0.accounts = savedAccounts
            }
            refreshSummaries()
        }
    }

    /// Signs out of the active account. The saved account
    /// (credentials, session, certificate) is kept for one-tap
    /// switching in the account tab; use removeSavedAccount to
    /// erase it from this device.
    func signOut() {
        persistActiveAccount()
        account = nil
        team = nil
        session = nil
        appIDs = []
        SharedAccountStorage.update {
            $0.accounts = savedAccounts
            $0.activeAppleID = nil
        }
        for key in [Keys.appleID, Keys.password, Keys.dsid, Keys.authToken, Keys.accountIdentifier, Keys.teamIdentifier, Keys.certificateP12, Keys.certificateSerial] {
            Keychain.remove(forKey: key)
        }
        CertMirror.clearDeveloper()
        hasDeveloperCertificate = false
        certificateError = nil
        certificateBlockedByInstallCertificate = false
        refreshSummaries()
    }

    /// Writes the Apple ID developer certificate (.p12, empty
    /// password) to a temporary file so the user can share /
    /// back it up （吸い出し）. The certificate is created at
    /// sign-in time (and ensured at launch), so this is nil only
    /// when the user has never signed in.
    func exportDeveloperCertificate() -> URL? {
        guard let p12 = Keychain.data(forKey: Keys.certificateP12) ?? CertMirror.developerP12() else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("StickContainerCertificate.p12")
        do {
            try p12.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Fetches a fresh provisioning profile for the host's
    /// bundle ID from Apple (9.5.2, for the host settings
    /// export). The embedded profile cannot serve as the
    /// exported pair's profile in the mismatch state: it
    /// was issued for the revoked install certificate, so
    /// an external installer given that profile plus the
    /// current .p12 would reject the pair. A freshly
    /// fetched profile is issued for the team's current
    /// certificate — the one whose .p12 is exported
    /// alongside it.
    func fetchHostProvisioningProfileData() async throws -> Data {
        guard let hostBundleID = InstallIdentity.current()?.hostBundleIdentifier else {
            throw NSError(domain: "StickContainer", code: -45, userInfo: [NSLocalizedDescriptionKey: "本体のバンドルIDを読み取れませんでした（プロファイルが見つかりません）。"])
        }
        let (_, session, team) = try await ensureSession()
        let appIDs = try await AltAPI.fetchAppIDs(team: team, session: session)
        // Same tolerant matching as the signing pipeline:
        // case-insensitive, optional "<TEAMID>." prefix, and
        // the on-device ID may carry a ".<TEAMID>" suffix
        // another installer appended.
        let appID = appIDs.first { candidate in
            let registered = candidate.bundleIdentifier
            if registered.caseInsensitiveCompare(hostBundleID) == .orderedSame {
                return true
            }
            let prefix = team.identifier + "."
            if registered.lowercased().hasPrefix(prefix.lowercased()),
               String(registered.dropFirst(prefix.count)).caseInsensitiveCompare(hostBundleID) == .orderedSame {
                return true
            }
            return hostBundleID.lowercased().hasPrefix(registered.lowercased() + ".")
        }
        guard let appID else {
            throw NSError(domain: "StickContainer", code: -46, userInfo: [NSLocalizedDescriptionKey: "本体のApp ID（\(hostBundleID)）がこのチームに登録されていません。インストール時と同じApple IDでサインインしているか確認してください。"])
        }
        let profile = try await AltAPI.fetchProvisioningProfile(for: appID, team: team, session: session)
        return profile.data
    }

    /// Returns a live (account, session, team), re-authenticating from
    /// the stored credentials when there is no in-memory session.
    func ensureSession() async throws -> (account: ALTAccount, session: ALTAppleAPISession, team: ALTTeam) {
        if let account, let session, let team {
            RecoveryDiagnosticsLog.step("セッション確保：既存セッション（anisette更新確認）")
            await refreshAnisetteDataIfStale(session)
            return (account, session, team)
        }
        guard let appleID = Keychain.string(forKey: Keys.appleID),
              let password = Keychain.string(forKey: Keys.password) else {
            throw NSError(domain: "StickContainer", code: -2, userInfo: [NSLocalizedDescriptionKey: "Apple IDでサインインしてください"])
        }
        // Try the persisted session token first (no password prompt,
        // no 2FA in the common case).
        if let account, session == nil,
           let dsid = Keychain.string(forKey: Keys.dsid),
           let token = Keychain.string(forKey: Keys.authToken) {
            RecoveryDiagnosticsLog.step("セッション確保：保存セッション復元（anisette取得）")
            let anisetteData = try await AnisetteClient.shared.fetchAnisetteData()
            let restored = ALTAppleAPISession(dsid: dsid, authToken: token, anisetteData: anisetteData)
            RecoveryDiagnosticsLog.step("セッション確保：チーム一覧取得（AltSign）")
            if let loadedTeam = try? await loadTeam(account: account, session: restored) {
                self.session = restored
                self.team = loadedTeam
                persistActiveAccount()
                return (account, restored, loadedTeam)
            }
        }
        RecoveryDiagnosticsLog.step("セッション確保：再サインイン")
        try await signIn(appleID: appleID, password: password)
        guard let account, let session, let team else {
            throw NSError(domain: "StickContainer", code: -3, userInfo: [NSLocalizedDescriptionKey: "セッションを確立できませんでした"])
        }
        return (account, session, team)
    }

    /// The anisette one-time password inside a session is
    /// time-bound: AltSign sends it (and the anisette date as
    /// X-Apple-I-Client-Time) on every developer API request
    /// and never refreshes it. A session created at sign-in
    /// therefore starts failing with portal error 1100 ("Your
    /// session has expired. Please log in.") a few minutes
    /// later — observed on device (9.3.1) when pairing setup
    /// and the IPA download sat between sign-in and the
    /// refresh's device registration, even though the user
    /// had only just signed in. Fetch fresh headers whenever
    /// the session's anisette data is more than a few seconds
    /// old; the identity is persisted, so the fresh password
    /// is for the same machine the auth token was issued to
    /// (the keychain-restore path above already relies on
    /// exactly this and works).
    private func refreshAnisetteDataIfStale(_ session: ALTAppleAPISession) async {
        guard Date().timeIntervalSince(session.anisetteData.date) > 30 else { return }
        if let fresh = try? await AnisetteClient.shared.fetchAnisetteData() {
            session.anisetteData = fresh
        }
        // On failure keep the existing data: the API call may
        // still succeed, and the signing pipeline's 1100
        // recovery re-authenticates if it does not.
    }

    /// Signs in again with the stored credentials, replacing
    /// the in-memory session. Used to recover from portal
    /// error 1100 (session expired) in the middle of an
    /// operation; asks for a 2FA code only when Apple
    /// demands one.
    func reauthenticate() async throws {
        guard let appleID = Keychain.string(forKey: Keys.appleID),
              let password = Keychain.string(forKey: Keys.password) else {
            throw NSError(domain: "StickContainer", code: -2, userInfo: [NSLocalizedDescriptionKey: "Apple IDでサインインしてください"])
        }
        session = nil
        team = nil
        try await signIn(appleID: appleID, password: password)
    }

    private func loadTeam(account: ALTAccount, session: ALTAppleAPISession) async throws -> ALTTeam {
        let teams = try await AltAPI.fetchTeams(account: account, session: session)
        guard !teams.isEmpty else {
            throw NSError(domain: "StickContainer", code: -4, userInfo: [NSLocalizedDescriptionKey: "開発者チームが見つかりませんでした"])
        }
        let chosen: ALTTeam
        if let savedID = Keychain.string(forKey: Keys.teamIdentifier),
           let match = teams.first(where: { $0.identifier == savedID }) {
            chosen = match
        } else if let free = teams.first(where: { $0.type == .free }) {
            chosen = free
        } else {
            chosen = teams[0]
        }
        Keychain.setString(chosen.identifier, forKey: Keys.teamIdentifier)
        return chosen
    }

    /// The developer certificate for this machine: reuses the stored
    /// one while Apple still lists its serial number, otherwise
    /// creates (and stores) a new one.
    ///
    /// SideStore-style unification (9.6.0): the store's own
    /// certificate — created through the signed-in Apple ID
    /// and kept as a .p12 (cert + private key) in the
    /// keychain + file mirror — is the ONE signing identity
    /// for refresh, install, host recovery and the JIT-less
    /// certificate sync, exactly like SideStore. When
    /// `allowInstallCertificateTakeover` is true and the only
    /// registered certificate is the one this app was
    /// installed with (iLoader / E-Sign — its private key is
    /// not on this device), preparation revokes it and
    /// creates the store's own instead of throwing
    /// `installCertificateOnly`, and sets
    /// `certificateTakeoverOccurred`. Callers may only pass
    /// true when the same run reinstalls the host with the
    /// new certificate (the signing pipeline's callers are
    /// all backed by InstallCoordinator, which guarantees
    /// exactly that; HostRecovery reinstalls the host
    /// itself). Launch / settings warm-up paths keep the
    /// default false: no reinstall follows there, so the
    /// install certificate stays protected.
    func developerCertificate(session: ALTAppleAPISession, team: ALTTeam, allowInstallCertificateTakeover: Bool = false) async throws -> ALTCertificate {
        // Same-operation memo (9.6.0): a certificate prepared
        // moments ago for this team, still matching the
        // stored .p12's serial, is reused without touching
        // the portal again.
        if let memo = preparedCertificateMemo,
           memo.teamID == team.identifier,
           Date().timeIntervalSince(memo.preparedAt) < 600,
           let currentSerial = Keychain.string(forKey: Keys.certificateSerial) ?? CertMirror.developerSerial(),
           InstallIdentity.normalizedSerial(currentSerial) == InstallIdentity.normalizedSerial(memo.serial) {
            RecoveryDiagnosticsLog.step("証明書準備：準備済み証明書を再利用（同一処理内）")
            markCertificateReady()
            return memo.certificate
        }
        RecoveryDiagnosticsLog.step("証明書準備：保存済み証明書の読み込み")
        // Reuse the stored .p12 while Apple still lists its
        // serial. The keychain is primary; the file mirror is the
        // fallback (see CertMirror).
        var storedP12 = Keychain.data(forKey: Keys.certificateP12)
        var storedSerial = Keychain.string(forKey: Keys.certificateSerial)
        // Fill each missing half independently. Requiring the
        // mirror to have BOTH the .p12 and its serial (the old
        // behaviour) could ignore a perfectly usable private
        // key merely because one metadata copy was missing;
        // the code below then treated its registered
        // certificate as someone else's and revoked it.
        if storedP12 == nil {
            storedP12 = CertMirror.developerP12()
        }
        if storedSerial == nil {
            storedSerial = CertMirror.developerSerial()
        }
        // The .p12 itself is authoritative for its serial. If
        // the stored serial is missing or merely formatted
        // differently, derive/repair it instead of discarding
        // a valid certificate. Only an unparseable .p12 is
        // broken beyond use.
        if let p12 = storedP12 {
            RecoveryDiagnosticsLog.step("証明書準備：保存済み.p12の解析（AltSign）")
            if let parsed = ALTCertificate(p12Data: p12, password: CertMirror.developerP12Password) {
                storedSerial = parsed.serialNumber
                Keychain.set(p12, forKey: Keys.certificateP12)
                Keychain.setString(parsed.serialNumber, forKey: Keys.certificateSerial)
                CertMirror.syncDeveloper(p12: p12, serial: parsed.serialNumber)
            } else {
                clearStoredDeveloperCertificate()
                storedP12 = nil
                storedSerial = nil
            }
        }
        RecoveryDiagnosticsLog.step("証明書準備：証明書一覧取得（AltSign）")
        let registered = try await AltAPI.fetchCertificates(team: team, session: session)
        RecoveryDiagnosticsLog.step("証明書準備：証明書一覧取得完了（\(registered.count)件）")
        if let p12 = storedP12,
           let serial = storedSerial,
           registered.contains(where: { InstallIdentity.normalizedSerial($0.serialNumber) == InstallIdentity.normalizedSerial(serial) }),
           let certificate = ALTCertificate(p12Data: p12, password: CertMirror.developerP12Password) {
            RecoveryDiagnosticsLog.step("証明書準備：保存済み証明書を再利用")
            preparedCertificateMemo = (serial, team.identifier, certificate, Date())
            markCertificateReady()
            return certificate
        }
        // Creation routes through here so the new certificate
        // is memoized for the rest of the operation (9.6.0).
        func createAndMemoize() async throws -> ALTCertificate {
            let created = try await createCertificate(session: session, team: team)
            preparedCertificateMemo = (created.serialNumber, team.identifier, created, Date())
            return created
        }
        // No usable local certificate. Work out how to reach one
        // WITHOUT destroying the certificate this app itself was
        // installed with (its lifeline — revoking it would
        // invalidate this app). The registered certificates fall
        // into two groups: the install certificate (protected)
        // and everything else (created by other tools/machines,
        // private keys not on this device, safe to revoke).
        let installSerials = Set((InstallIdentity.current()?.certificateSerials ?? [])
            .map { InstallIdentity.normalizedSerial($0) })
        func isInstallCertificate(_ certificate: ALTCertificate) -> Bool {
            installSerials.contains(InstallIdentity.normalizedSerial(certificate.serialNumber))
        }
        let installCertificates = registered.filter(isInstallCertificate)
        let otherCertificates = registered.filter { !isInstallCertificate($0) }

        if !otherCertificates.isEmpty {
            RecoveryDiagnosticsLog.step("証明書準備：他証明書の失効（\(otherCertificates.count)件）")
            for existing in otherCertificates {
                try? await AltAPI.revokeCertificate(existing, team: team, session: session)
            }
        } else if !installCertificates.isEmpty {
            guard allowInstallCertificateTakeover else {
                throw CertificatePreparationError.installCertificateOnly
            }
            // SideStore-style takeover (9.6.0): the caller
            // guarantees the host is reinstalled with the new
            // certificate in the same run, so the install
            // certificate may be revoked here. This is the
            // state an external installer leaves behind every
            // time it reinstalls the host (it revokes the
            // store's certificate and registers its own), and
            // until 9.5.9 the store-side refresh simply
            // stopped here with the migration guidance.
            RecoveryDiagnosticsLog.step("証明書準備：インストール証明書を失効して自前証明書へ移行（SideStore方式）")
            for existing in installCertificates {
                try await AltAPI.revokeCertificate(existing, team: team, session: session)
            }
            certificateTakeoverOccurred = true
        }

        do {
            RecoveryDiagnosticsLog.step("証明書準備：証明書作成")
            return try await createAndMemoize()
        } catch {
            // A pending CSR (or a certificate the list above did
            // not reflect) can still block creation. Note the
            // pinned AltSign reports portal error 7460 as an
            // NSError with code 0 (ALTAppleAPIErrorUnknown) and
            // the number only inside the description text, which
            // is why the 9.2.0 fallback keyed on `code == 7460`
            // never fired on device. Detect it by content, then
            // revoke whatever is listed now — except the install
            // certificate — and retry once.
            guard Self.isCertificateExistsError(error) else {
                throw error
            }
            let nowRegistered = try await AltAPI.fetchCertificates(team: team, session: session)
            let nowOthers = nowRegistered.filter { !isInstallCertificate($0) }
            if nowOthers.isEmpty && !nowRegistered.isEmpty {
                guard allowInstallCertificateTakeover else {
                    throw CertificatePreparationError.installCertificateOnly
                }
                // Only install certificate(s) block creation
                // (e.g. a non-install certificate was revoked
                // above but the install certificate remains).
                // Take over the same way as the primary path.
                RecoveryDiagnosticsLog.step("証明書準備：インストール証明書を失効して自前証明書へ移行（SideStore方式・再試行）")
                for existing in nowRegistered where isInstallCertificate(existing) {
                    try await AltAPI.revokeCertificate(existing, team: team, session: session)
                    certificateTakeoverOccurred = true
                }
                return try await createAndMemoize()
            }
            for existing in nowOthers {
                try? await AltAPI.revokeCertificate(existing, team: team, session: session)
            }
            return try await createAndMemoize()
        }
    }

    /// Creates a brand-new developer certificate and persists
    /// its .p12 (keychain + file mirror), failing loudly if the
    /// data lands nowhere.
    private func createCertificate(session: ALTAppleAPISession, team: ALTTeam) async throws -> ALTCertificate {
        // A new certificate supersedes any memoized one
        // (9.6.0); developerCertificate re-memoizes the
        // result for its own operation.
        preparedCertificateMemo = nil
        let created = try await AltAPI.addCertificate(machineName: "StickStore", team: team, session: session)
        guard let privateKey = created.privateKey else {
            throw NSError(domain: "StickContainer", code: -33, userInfo: [NSLocalizedDescriptionKey: "作成した証明書の秘密鍵を取得できませんでした。もう一度お試しください。"])
        }
        // The submitDevelopmentCSR response does NOT carry the
        // certificate body: the ALTCertificate it returns has
        // only a name, a serial number and the CSR private key
        // (data == nil). Exporting that object as .p12 produces
        // a key-only file (1410 bytes on device) that can never
        // parse back as a certificate — exactly the 9.4.5
        // "-35" failure, and the same broken .p12 the host
        // import had been rejecting since 9.4.1. AltStore's
        // AuthenticationOperation therefore re-fetches the
        // certificate list after creation, finds the new
        // certificate by serial number (the list response DOES
        // include certificateContent), and attaches the CSR
        // private key to that copy. Do the same here, with a
        // few retries in case the portal list lags behind the
        // creation response.
        var certificate: ALTCertificate?
        for attempt in 0..<5 {
            let registered = try await AltAPI.fetchCertificates(team: team, session: session)
            if let match = registered.first(where: {
                InstallIdentity.normalizedSerial($0.serialNumber) == InstallIdentity.normalizedSerial(created.serialNumber)
            }) {
                certificate = match
                break
            }
            if attempt < 4 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        guard let certificate else {
            throw NSError(domain: "StickContainer", code: -34, userInfo: [NSLocalizedDescriptionKey: "作成した証明書が証明書一覧に反映されませんでした。時間をおいてもう一度お試しください。"])
        }
        certificate.privateKey = privateKey
        if certificate.machineIdentifier == nil {
            certificate.machineIdentifier = created.machineIdentifier
        }
        guard certificate.data != nil else {
            throw NSError(domain: "StickContainer", code: -37, userInfo: [NSLocalizedDescriptionKey: "作成した証明書の本体データを取得できませんでした。もう一度お試しください。"])
        }
        guard let p12 = certificate.p12Data() else {
            throw NSError(domain: "StickContainer", code: -30, userInfo: [NSLocalizedDescriptionKey: "証明書の.p12データを取得できませんでした"])
        }
        // Self-test at save time, through the host's exact read
        // path (ALTCertificate parse with the canonical
        // password): if the exported bytes do not read back as
        // the same certificate, fail here with a specific
        // error instead of storing a .p12 the host will reject
        // later as a password mismatch.
        guard InstallIdentity.normalizedSerial(ALTCertificate(p12Data: p12, password: CertMirror.developerP12Password)?.serialNumber ?? "") == InstallIdentity.normalizedSerial(certificate.serialNumber) else {
            throw NSError(domain: "StickContainer", code: -35, userInfo: [NSLocalizedDescriptionKey: "作成した証明書（.p12、\(p12.count)バイト）を読み戻して検証できませんでした。もう一度お試しください。"])
        }
        // Persist to the keychain AND the file mirror; fail loudly
        // if neither accepted the data. (Until 9.1.0 the save
        // result was ignored, so a failed save surfaced much later
        // as the host-side "no certificate" error.)
        let keychainStatus = Keychain.set(p12, forKey: Keys.certificateP12)
        Keychain.setString(certificate.serialNumber, forKey: Keys.certificateSerial)
        CertMirror.syncDeveloper(p12: p12, serial: certificate.serialNumber)
        // The mirror is what the host import reads, so prove
        // the mirrored bytes themselves parse back — not just
        // that a file exists.
        let mirrorVerified = CertMirror.developerP12().flatMap {
            ALTCertificate(p12Data: $0, password: CertMirror.developerP12Password)
        }.map { InstallIdentity.normalizedSerial($0.serialNumber) } == InstallIdentity.normalizedSerial(certificate.serialNumber)
        guard keychainStatus == 0 || mirrorVerified else {
            throw NSError(domain: "StickContainer", code: -31, userInfo: [NSLocalizedDescriptionKey: "証明書の保存に失敗しました（キーチェーン status \(keychainStatus)）"])
        }
        markCertificateReady()
        return certificate
    }

    /// Revokes the certificate(s) this app was installed with.
    /// Only the migration flow calls this, after an explicit
    /// user confirmation: revoking the install certificate
    /// invalidates every app signed with it, including this one
    /// once it is relaunched — the migration reinstalls the host
    /// with the store's own certificate in the same run.
    @discardableResult
    func revokeInstallCertificates(session: ALTAppleAPISession, team: ALTTeam) async throws -> Int {
        guard let identity = InstallIdentity.current() else {
            return 0
        }
        let serials = Set(identity.certificateSerials.map { InstallIdentity.normalizedSerial($0) })
        let registered = try await AltAPI.fetchCertificates(team: team, session: session)
        var revoked = 0
        for certificate in registered where serials.contains(InstallIdentity.normalizedSerial(certificate.serialNumber)) {
            try await AltAPI.revokeCertificate(certificate, team: team, session: session)
            revoked += 1
        }
        return revoked
    }

    /// Migration-only certificate replacement (9.5.3).
    ///
    /// Device state behind the 9.5.2 recovery dead end: the
    /// host had been reinstalled by an external installer,
    /// which revoked the previously stored StickStore
    /// certificate and registered its own install
    /// certificate. The saved account still said
    /// 「証明書あり」, but that .p12's serial was no longer
    /// registered and the only registered certificate was
    /// the install certificate, whose private key is not
    /// on this device. `prepareDeveloperCertificate()`
    /// therefore correctly threw `installCertificateOnly`,
    /// yet the recovery button had no way forward when
    /// StickStore itself could not be used.
    ///
    /// Callers must obtain explicit destructive confirmation
    /// and preflight the reinstall (pairing, tunnel, source,
    /// IPA download) BEFORE calling this. It revokes the
    /// install certificate, discards every stale stored
    /// copy, then creates and stores the replacement. The
    /// caller must reinstall the host with the returned
    /// certificate in the same run.
    @discardableResult
    func replaceInstallCertificateWithOwnCertificate() async throws -> ALTCertificate {
        RecoveryDiagnosticsLog.step("証明書移行：セッション確保")
        let (_, session, team) = try await ensureSession()
        RecoveryDiagnosticsLog.step("証明書移行：インストール証明書の失効")
        let revoked = try await revokeInstallCertificates(session: session, team: team)
        guard revoked > 0 else {
            throw NSError(domain: "StickContainer", code: -42, userInfo: [NSLocalizedDescriptionKey: "失効できるインストール証明書が見つかりませんでした。インストール時と同じApple IDでサインインしているか確認してください。"])
        }
        // The previously stored .p12 belongs to a certificate
        // that is no longer registered (typically revoked by
        // the external installer). Keeping it would leave the
        // account summary claiming a certificate exists and
        // could resurrect the stale copy if creation fails.
        clearStoredDeveloperCertificate(clearRecord: true)
        RecoveryDiagnosticsLog.step("証明書移行：新しい証明書の準備")
        return try await developerCertificate(session: session, team: team)
    }

    /// Whether an error is the portal's "a current development
    /// certificate or a pending certificate request already
    /// exists" (result code 7460). The pinned AltSign surfaces
    /// it as code 0 with the number embedded in the description,
    /// so detection has to look at the text as well as the code.
    static func isCertificateExistsError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.code == 7460 {
            return true
        }
        let description = nsError.localizedDescription
        return description.contains("7460")
            || description.contains("already have a current iOS Development certificate")
            || description.contains("pending certificate request")
    }

    /// Whether an error is the portal's "Your session has
    /// expired. Please log in." (result code 1100). Like
    /// 7460, the pinned AltSign surfaces it as code 0 with
    /// the number embedded in the description text, so
    /// detection has to look at the text. Nonisolated so the
    /// (non-main-actor) signing pipeline can call it.
    nonisolated static func isSessionExpiredError(_ error: Error) -> Bool {
        let description = (error as NSError).localizedDescription
        return description.contains("(1100)")
            || description.localizedCaseInsensitiveContains("session has expired")
    }

    private func markCertificateReady() {
        hasDeveloperCertificate = true
        certificateError = nil
        certificateBlockedByInstallCertificate = false
        persistActiveAccount()
    }

    private func recordCertificateError(_ error: Error) {
        // The install-certificate-blocked state is not an error
        // to flash in red: Settings explains it and offers the
        // migration flow instead.
        if let preparationError = error as? CertificatePreparationError,
           preparationError == .installCertificateOnly
            || preparationError == .installCertificateRevocationBlocked {
            certificateBlockedByInstallCertificate = true
            certificateError = nil
            return
        }
        certificateBlockedByInstallCertificate = false
        let nsError = error as NSError
        if Self.isCertificateExistsError(nsError) {
            certificateError = "既存の開発者証明書があるため、新しい証明書を作成できませんでした。証明書インポート署名（E-Sign等のペア）を使うか、不要な証明書を失効してからお試しください。"
        } else if Self.isSessionExpiredError(nsError) {
            certificateError = "Apple IDのセッションが切れました。サインインし直してください。"
        } else {
            certificateError = "開発者証明書を用意できませんでした: \(nsError.localizedDescription)（\(nsError.code)）"
        }
    }
}
