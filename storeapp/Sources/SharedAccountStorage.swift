//
//  SharedAccountStorage.swift
//  StickContainer (host + integrated store)
//
//  Account state shared between the StickContainer host and the
//  StickStore guest. The store's home lives inside the host
//  container (Documents/Store), so both sides can reach the same
//  physical directory:
//
//    host:  <host Documents>/Store/Library/SharedAccount
//    store: <store Library>/SharedAccount        (same place)
//
//  The keychain cannot serve as the shared store: the guest runs
//  with its own keychain access group, so items written by one
//  side are not reliably visible to the other (the reason the
//  certificate file mirror exists). Saved accounts — credentials,
//  session tokens, team and the developer certificate — therefore
//  live in one JSON file here, written atomically with file
//  protection. The anisette identity is shared for the same
//  reason: a session token is issued to one machine identity, and
//  the other side presenting a different identity looks like a
//  different machine to Apple.
//
//  This file is compiled into BOTH the host framework and the
//  store app (the build scripts copy it, together with
//  AccountStore / AnisetteClient / Keychain / CertMirror /
//  InstallIdentity, into the host sources). Keep it free of
//  store-only or host-only dependencies.
//

import Foundation

/// One saved Apple ID account, with everything needed to switch
/// back to it without re-typing the password: credentials, the
/// developer session, the chosen team and the developer
/// certificate created for it.
struct SavedAccountRecord: Codable, Identifiable {
    var appleID: String
    var password: String
    var accountIdentifier: String?
    var dsid: String?
    var authToken: String?
    var teamIdentifier: String?
    var teamName: String?
    var certificateP12: Data?
    var certificateSerial: String?
    var lastUsedAt: Date

    var id: String { appleID.lowercased() }
}

extension SavedAccountRecord {
    enum CodingKeys: String, CodingKey {
        case appleID, password, accountIdentifier, dsid, authToken
        case teamIdentifier, teamName, certificateP12, certificateSerial, lastUsedAt
    }

    /// Tolerant decoding (9.5.5): every field except the
    /// credentials themselves may be missing in a file
    /// written by an older build. The synthesized decoder
    /// throws on the first missing non-optional key, and
    /// load() used to turn that into an empty state — the
    /// user then appeared signed out with no certificate,
    /// and the next save made the loss permanent. In an
    /// extension so the memberwise initializer survives.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appleID = try container.decode(String.self, forKey: .appleID)
        password = try container.decodeIfPresent(String.self, forKey: .password) ?? ""
        accountIdentifier = try container.decodeIfPresent(String.self, forKey: .accountIdentifier)
        dsid = try container.decodeIfPresent(String.self, forKey: .dsid)
        authToken = try container.decodeIfPresent(String.self, forKey: .authToken)
        teamIdentifier = try container.decodeIfPresent(String.self, forKey: .teamIdentifier)
        teamName = try container.decodeIfPresent(String.self, forKey: .teamName)
        certificateP12 = try container.decodeIfPresent(Data.self, forKey: .certificateP12)
        certificateSerial = try container.decodeIfPresent(String.self, forKey: .certificateSerial)
        lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
            ?? Date(timeIntervalSince1970: 0)
    }
}

/// UI-facing summary of a saved account (no secrets).
struct SavedAccountSummary: Identifiable {
    let appleID: String
    let teamName: String?
    let teamIdentifier: String?
    let hasCertificate: Bool
    let isActive: Bool

    var id: String { appleID.lowercased() }
}

enum SharedAccountStorage {
    struct State: Codable {
        var accounts: [SavedAccountRecord] = []
        var activeAppleID: String?
        // Anisette identity (shared machine identity).
        var anisetteIdentity: Data?
        var anisetteADIPB: Data?
        var anisetteClientInfo: String?
        // Anisette server preference (SideStore priority).
        var preferredAnisetteServer: String?
        var anisetteServerIsManual: Bool = false
        var anisettePriorityAligned: Bool = false
        // Device tunnel target (9.5.2). Optional so older
        // accounts.json files still decode. Shared because
        // the host-side recovery (which runs the store's
        // install machinery from the host process, where
        // UserDefaults is the host's) must reach the same
        // tunnel address the store was configured with.
        var targetDeviceIP: String?
        var remotePairingPort: String?
        // Last Bonjour-resolved RemotePairing port (9.5.4).
        // The host-side recovery runs the tunnel machinery
        // from the host process; reusing the port the store
        // guest already resolved avoids a fresh Bonjour
        // browse in that context. Optional so older
        // accounts.json files still decode.
        var cachedRemotePairingPort: Int?
    }

    /// True when running as the store guest (or standalone
    /// store), false in the host. Same path-based detection
    /// as storeHome below.
    static var isStoreGuest: Bool {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return library.path.hasSuffix("/Documents/Store/Library")
            || Bundle.main.bundleIdentifier == "com.altcontainer.store"
    }

    /// The store guest's home directory, from either side.
    ///
    /// Side detection is path-based, not bundle-based: the guest
    /// runs inside the host process, so Bundle.main is the host
    /// bundle on both sides. What differs is the redirected home:
    /// in the store guest, Library is
    /// <host Documents>/Store/Library; in the host it is the
    /// container's own Library.
    static var storeHome: URL {
        let fm = FileManager.default
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        if library.path.hasSuffix("/Documents/Store/Library")
            || Bundle.main.bundleIdentifier == "com.altcontainer.store" {
            // Store guest (or standalone): Library is
            // <store home>/Library, so the parent is the store home.
            return library.deletingLastPathComponent()
        }
        // Host: the store home is Documents/Store.
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("Store", isDirectory: true)
    }

    static var directory: URL {
        storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("SharedAccount", isDirectory: true)
    }

    /// Where CertMirror keeps its files, from either side.
    static var certMirrorDirectory: URL {
        storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("CertMirror", isDirectory: true)
    }

    private static var fileURL: URL {
        directory.appendingPathComponent("accounts.json")
    }

    private enum LoadResult {
        case missing
        case loaded(State)
        case corrupt
    }

    private static func loadResult() -> LoadResult {
        guard let data = try? Data(contentsOf: fileURL) else {
            return .missing
        }
        guard let state = try? JSONDecoder().decode(State.self, from: data) else {
            return .corrupt
        }
        return .loaded(state)
    }

    static func load() -> State {
        if case .loaded(let state) = loadResult() {
            return state
        }
        return State()
    }

    static func save(_ state: State) {
        let dir = directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Never silently destroy an undecodable existing
        // file (9.5.5): if the current accounts.json cannot
        // be decoded, preserve it as a backup before
        // overwriting. The previous behaviour — load()
        // returning an empty state and the next save
        // writing that empty state over the real accounts —
        // is how a signed-in account with a certificate
        // turned into "signed out, no certificate" after an
        // external reinstall.
        if case .corrupt = loadResult() {
            let backup = directory.appendingPathComponent("accounts-corrupt-backup.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: fileURL, to: backup)
        }
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Read-modify-write helper.
    static func update(_ mutate: (inout State) -> Void) {
        var state = load()
        mutate(&state)
        save(state)
    }
}

extension SharedAccountStorage.State {
    enum CodingKeys: String, CodingKey {
        case accounts, activeAppleID
        case anisetteIdentity, anisetteADIPB, anisetteClientInfo
        case preferredAnisetteServer, anisetteServerIsManual, anisettePriorityAligned
        case targetDeviceIP, remotePairingPort, cachedRemotePairingPort
    }

    /// Tolerant decoding (9.5.5), same rationale as
    /// SavedAccountRecord: fields added by later builds
    /// (the non-optional anisette flags in particular)
    /// must not make an older accounts.json undecodable,
    /// and a single damaged account record must not take
    /// the whole state down with it. In an extension so
    /// the memberwise initializer survives.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let records = try? container.decodeIfPresent([SavedAccountRecord].self, forKey: .accounts) {
            accounts = records
        } else if var unkeyed = try? container.nestedUnkeyedContainer(forKey: .accounts) {
            // One damaged record should not lose the rest.
            var recovered: [SavedAccountRecord] = []
            while !unkeyed.isAtEnd {
                if let record = try? unkeyed.decode(SavedAccountRecord.self) {
                    recovered.append(record)
                } else {
                    // Skip the damaged element.
                    _ = try? unkeyed.decode(DiscardedJSONValue.self)
                }
            }
            accounts = recovered
        } else {
            accounts = []
        }
        activeAppleID = try container.decodeIfPresent(String.self, forKey: .activeAppleID)
        anisetteIdentity = try container.decodeIfPresent(Data.self, forKey: .anisetteIdentity)
        anisetteADIPB = try container.decodeIfPresent(Data.self, forKey: .anisetteADIPB)
        anisetteClientInfo = try container.decodeIfPresent(String.self, forKey: .anisetteClientInfo)
        preferredAnisetteServer = try container.decodeIfPresent(String.self, forKey: .preferredAnisetteServer)
        anisetteServerIsManual = try container.decodeIfPresent(Bool.self, forKey: .anisetteServerIsManual) ?? false
        anisettePriorityAligned = try container.decodeIfPresent(Bool.self, forKey: .anisettePriorityAligned) ?? false
        targetDeviceIP = try container.decodeIfPresent(String.self, forKey: .targetDeviceIP)
        remotePairingPort = try container.decodeIfPresent(String.self, forKey: .remotePairingPort)
        cachedRemotePairingPort = try container.decodeIfPresent(Int.self, forKey: .cachedRemotePairingPort)
    }

    /// Decodes and discards any JSON value, used to skip a
    /// damaged account record without losing the others.
    private struct DiscardedJSONValue: Decodable {
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                return
            }
            if (try? container.decode(Bool.self)) != nil { return }
            if (try? container.decode(Double.self)) != nil { return }
            if (try? container.decode(String.self)) != nil { return }
            if (try? container.decode([DiscardedJSONValue].self)) != nil { return }
            if (try? container.decode([String: DiscardedJSONValue].self)) != nil { return }
        }
    }
}

/// Launch breadcrumbs (9.4.9; moved here in 9.5.0 so
/// AccountStore — compiled into both host and store — can
/// start the log before any other store object exists.
/// The host never calls begin(); only the store brackets
/// its launch, but the host READS the log (9.5.2) so a
/// store that dies seconds after opening is no longer a
/// silent exit: the host settings name the step it died
/// in). The StickStore launch crash ("開いた瞬間") left
/// no trace: RefreshDiagnostics only covers install/
/// refresh runs. This log brackets the launch sequence
/// instead — begin() in AccountStore.init (the earliest
/// store object created at launch), step() at each launch
/// phase, end() once the App-level launch task (inbox +
/// certificate ensure) completes. If a launch dies
/// mid-sequence, the next launch finds BEGIN without END
/// and names the last step reached.
///
/// Safe mode (9.5.2): on device (9.5.1) the store showed
/// its UI and died 1-2 seconds later, right as the
/// delayed launch work started, every single launch —
/// so the user could never reach the settings that would
/// fix it. When begin() finds the previous launch
/// interrupted, this launch is a safe-mode launch: the
/// App/MyApps launch tasks skip all automatic deferred
/// work (device FFI, inbox, source fetch, certificate
/// ensure) and MyApps offers each step as a manual button
/// instead. Safe mode persists across launches (the log
/// stays BEGIN-without-END) until the user explicitly
/// returns to normal launch and the deferred steps
/// complete.
enum LaunchDiagnostics {
    private static var fileURL: URL {
        SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchDiagnostics.log")
    }

    private static let lock = NSLock()
    private static let interruptedKey = "interruptedLaunchStep"
    private static var beginDate: Date?
    private static var safeMode = false
    private static var safeModeReasonStep: String?

    /// True when this launch is a safe-mode launch (the
    /// previous launch died mid-sequence). Only meaningful
    /// in the store guest after begin().
    static var isSafeModeLaunch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return safeMode
    }

    /// The step the previous launch died in, when this is a
    /// safe-mode launch. Shown in the safe-mode banner.
    static var safeModeInterruptedStep: String? {
        lock.lock()
        defer { lock.unlock() }
        return safeModeReasonStep
    }

    /// What the last recorded launch looks like from the
    /// log file. Readable from the host (9.5.2): the store
    /// home is inside the host container, so the host can
    /// name the step the store died in even when the store
    /// itself never stays up long enough to show it.
    enum PreviousLaunchState {
        case unknown
        case completed
        case interrupted(step: String)
    }

    static func previousLaunchState() -> PreviousLaunchState {
        guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return .unknown
        }
        let lines = contents.split(separator: "\n").map(String.init)
        guard let beginIndex = lines.lastIndex(where: { $0.hasPrefix("BEGIN") }) else {
            return .unknown
        }
        if lines[beginIndex...].contains(where: { $0.hasPrefix("END") }) {
            return .completed
        }
        let lastStep = lines[beginIndex...]
            .last(where: { $0.hasPrefix("STEP ") })
            .map { String($0.dropFirst("STEP ".count)) } ?? "開始直後"
        return .interrupted(step: lastStep)
    }

    /// Starts a fresh launch log. If the previous launch left
    /// BEGIN without END, its last step is stashed for
    /// consumeInterruptedStep() before the log is reset, and
    /// this launch becomes a safe-mode launch.
    static func begin() {
        // Store guest only (9.5.0): AccountStore also runs in
        // the host (shared sources), and a host-side begin()
        // would reset the store's launch log and fabricate an
        // interrupted launch on the next store open.
        guard SharedAccountStorage.isStoreGuest else { return }
        lock.lock()
        defer { lock.unlock() }
        beginDate = Date()
        if case .interrupted(let lastStep) = previousLaunchState() {
            UserDefaults.standard.set(lastStep, forKey: interruptedKey)
            safeMode = true
            safeModeReasonStep = lastStep
        }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var header = "BEGIN launch\n"
        if safeMode {
            header += "STEP セーフモード（前回: \(safeModeReasonStep ?? "開始直後")）\n"
        }
        try? header.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    /// Leaves safe mode at the user's explicit request
    /// (9.5.2): clears the in-memory flag so the banner can
    /// dismiss. Deliberately does NOT write END: the caller
    /// runs the deferred launch steps right after this and
    /// calls end() when they complete, so if a step kills
    /// the process again the log is still BEGIN-without-END
    /// and the next launch is safe mode again instead of
    /// returning to the crash loop.
    static func exitSafeMode() {
        guard SharedAccountStorage.isStoreGuest else { return }
        lock.lock()
        defer { lock.unlock() }
        safeMode = false
        safeModeReasonStep = nil
        append("STEP セーフモード解除\n")
    }

    /// How much longer launch work should wait so the first
    /// screen can render before device FFI, inbox handling,
    /// source fetching or certificate preparation starts
    /// (9.5.1 safe launch). Zero outside the store guest or
    /// once the minimum interval has elapsed.
    static func initialDelayRemaining(minimum: TimeInterval = 1.2) -> TimeInterval {
        guard SharedAccountStorage.isStoreGuest else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        guard let beginDate else { return 0 }
        return max(0, minimum - Date().timeIntervalSince(beginDate))
    }

    static func step(_ step: String) {
        guard SharedAccountStorage.isStoreGuest else { return }
        CrashRecorder.noteStep(step)
        lock.lock()
        defer { lock.unlock() }
        append("STEP \(step)\n")
    }

    static func end() {
        guard SharedAccountStorage.isStoreGuest else { return }
        lock.lock()
        defer { lock.unlock() }
        append("END launch\n")
    }

    /// Returns (and clears) the step the previous launch died
    /// in, if any.
    static func consumeInterruptedStep() -> String? {
        let step = UserDefaults.standard.string(forKey: interruptedKey)
        if step != nil {
            UserDefaults.standard.removeObject(forKey: interruptedKey)
        }
        return step
    }

    private static func append(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.synchronize()
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

/// Reader for the install/refresh/recovery breadcrumb log
/// (9.5.4). RefreshDiagnostics itself lives only in the
/// store app, but the host settings need to name the step
/// a host-side recovery died in — on device (9.5.3) both
/// recovery entries exited during "デバイスへの接続を
/// 待っています…" and the host UI showed nothing about
/// where. This file is compiled into both sides, so the
/// reader lives here; the log format is RefreshDiagnostics'
/// BEGIN/STEP lines.
enum RecoveryDiagnosticsLog {
    static var fileURL: URL {
        SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("RefreshDiagnostics.log")
    }

    /// The most recently completed run's log (9.5.6),
    /// kept for the diagnostics share button instead
    /// of being deleted on completion.
    static var lastFileURL: URL {
        SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("RefreshDiagnostics-last.log")
    }

    /// Marker present only while a run is in flight
    /// (9.5.6), created by RefreshDiagnostics.begin
    /// and removed by end. step() below appends only
    /// while it exists, so certificate preparation
    /// outside a recovery/refresh run does not pollute
    /// an interrupted run's log.
    static var activeMarkerURL: URL {
        SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("RefreshDiagnostics.active")
    }

    private static let stepLock = NSLock()

    /// Appends a breadcrumb to the in-flight run's log
    /// (9.5.6). Lives here — compiled into both host
    /// and store — because the certificate-check phase
    /// that died on device (9.5.5 migration recovery,
    /// 「現在の証明書を確認しています…」) runs through
    /// AccountStore, which the host also compiles and
    /// therefore cannot reference the store-only
    /// RefreshDiagnostics.
    static func step(_ step: String) {
        CrashRecorder.noteStep(step)
        stepLock.lock()
        defer { stepLock.unlock() }
        guard FileManager.default.fileExists(atPath: activeMarkerURL.path),
              let data = "STEP \(step)\n".data(using: .utf8) else {
            return
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.synchronize()
        }
    }

    /// How the previous install / refresh / recovery run
    /// ended, as far as its breadcrumb log can tell
    /// (9.5.7). Reinstalling StickContainer over itself
    /// is special: iOS terminates the running app while
    /// its bundle is being replaced, so the run can never
    /// write its END marker even when everything worked.
    /// That expected termination is recorded explicitly
    /// (EXPECTED_SELF_TERMINATION, written after the
    /// package transfer completed and the user confirmed
    /// the final install) and must not be reported as a
    /// crash on the next launch.
    enum PreviousRunState {
        case interrupted(step: String)
        case expectedSelfTermination(bundleID: String)
    }

    private static func parsePreviousRunState(_ contents: String) -> PreviousRunState? {
        guard contents.hasPrefix("BEGIN") else {
            return nil
        }
        let lines = contents.split(separator: "\n").map(String.init)
        if let marker = lines.last(where: { $0.hasPrefix("EXPECTED_SELF_TERMINATION ") }) {
            return .expectedSelfTermination(
                bundleID: String(marker.dropFirst("EXPECTED_SELF_TERMINATION ".count))
            )
        }
        let lastStep = lines
            .last(where: { $0.hasPrefix("STEP ") })
            .map { String($0.dropFirst("STEP ".count)) } ?? "開始直後"
        return .interrupted(step: lastStep)
    }

    /// The previous run's ending state, or nil when the
    /// previous run completed (its log was moved aside)
    /// or never ran. Does not consume the log.
    static func previousRunState() -> PreviousRunState? {
        guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return nil
        }
        return parsePreviousRunState(contents)
    }

    /// Returns the previous run's ending state and moves
    /// its log aside as the last run's log (kept for the
    /// diagnostics share), so the notice is shown once —
    /// by whichever side (host settings or StickStore)
    /// the user opens first.
    static func consumePreviousRunState() -> PreviousRunState? {
        stepLock.lock()
        defer { stepLock.unlock() }
        guard let contents = try? String(contentsOf: fileURL, encoding: .utf8),
              let state = parsePreviousRunState(contents) else {
            return nil
        }
        try? FileManager.default.removeItem(at: activeMarkerURL)
        try? FileManager.default.removeItem(at: lastFileURL)
        try? FileManager.default.moveItem(at: fileURL, to: lastFileURL)
        return state
    }

    /// The last step of a run that terminated without
    /// finishing, or nil when the previous run completed,
    /// never ran, or ended in the expected self-reinstall
    /// termination (9.5.7: that is not an interruption).
    static func previousInterruptedStep() -> String? {
        if case .interrupted(let step) = previousRunState() {
            return step
        }
        return nil
    }
}
