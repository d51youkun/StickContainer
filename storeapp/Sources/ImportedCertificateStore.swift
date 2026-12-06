//
//  ImportedCertificateStore.swift
//  AltContainer integrated store
//
//  Certificate-import signing: the user imports a .p12 and a
//  .mobileprovision; apps are then signed with that pair and
//  installed without an Apple ID.
//
//  9.8.0: multiple pairs + certificate packages. Distribution
//  sites for ESign / KSign (khoindvn etc.) ship a certificate
//  as a ZIP package — a .p12, one or more .mobileprovision
//  files, and usually a small text file holding the .p12
//  password. Importing the ZIP sets everything up in one
//  step: the password is read from the package when present
//  (the empty password is tried too), each profile becomes
//  a pair with the certificate, and the pairs are usable as
//  a signing source immediately. Pairs are selected per app
//  by profile bundle ID, so an app that was installed with
//  an external certificate (ESign / KSign with the same
//  package) can be refreshed from this store with no Apple
//  ID portal work at all.
//
//  Storage: the most recently imported pair is the "primary"
//  pair and keeps the historical layout (keychain keys +
//  CertMirror files) so the host-side "import certificate
//  from StickStore" flow keeps working unchanged. Every pair
//  (including the primary) is also kept as files under the
//  store home's Library/ImportedCertificates/<key>/, which
//  is what the per-app pair lookup reads.
//

import Foundation
import ZIPFoundation

/// One imported (certificate, profile) pair, as shown in
/// Settings and used for per-app pair selection.
struct ImportedCertificatePairInfo: Identifiable {
    /// Storage key (directory name under ImportedCertificates).
    let id: String
    let profileName: String?
    let profileBundleIdentifier: String
    let profileExpirationDate: Date?
    let certificateSerialNumber: String
}

enum CertificatePackageError: LocalizedError {
    /// The package's .p12 did not open with any password
    /// found inside the package; the UI asks the user for
    /// the password and retries with it.
    case passwordRequired
    case wrongPassword
    case noCertificateFound
    case noProfileFound

    var errorDescription: String? {
        switch self {
        case .passwordRequired:
            return "パッケージ内の情報だけでは証明書を開けませんでした。証明書のパスワードを入力して取り込んでください。"
        case .wrongPassword:
            return "証明書を開けませんでした。パスワードを確認してください。"
        case .noCertificateFound:
            return "パッケージ内に証明書（.p12）が見つかりませんでした。"
        case .noProfileFound:
            return "パッケージ内にプロファイル（.mobileprovision）が見つかりませんでした。"
        }
    }
}

@MainActor
final class ImportedCertificateStore: ObservableObject {
    @Published private(set) var hasCertificate = false
    @Published private(set) var pairs: [ImportedCertificatePairInfo] = []
    /// Primary pair (= most recently imported), kept for the
    /// existing single-pair UI and expiry display.
    @Published private(set) var profileName: String?
    @Published private(set) var profileBundleIdentifier: String?
    @Published private(set) var profileExpirationDate: Date?

    private enum Keys {
        static let p12 = "importedCertificateP12"
        static let p12Password = "importedCertificatePassword"
        static let profile = "importedProvisioningProfile"
    }

    init() {
        reload()
    }

    func reload() {
        let all = Self.loadAllPairs()
        pairs = all.map { pair in
            ImportedCertificatePairInfo(
                id: pair.key,
                profileName: pair.profile.name,
                profileBundleIdentifier: pair.profile.bundleIdentifier,
                profileExpirationDate: pair.profile.expirationDate,
                certificateSerialNumber: pair.certificate.serialNumber
            )
        }
        hasCertificate = !all.isEmpty
        if let primary = all.first {
            profileName = primary.profile.name
            profileBundleIdentifier = primary.profile.bundleIdentifier
            profileExpirationDate = primary.profile.expirationDate
        } else {
            profileName = nil
            profileBundleIdentifier = nil
            profileExpirationDate = nil
        }
    }

    // MARK: Import (loose files)

    func importCertificate(p12URL: URL, password: String, profileURL: URL) throws {
        let p12Data = try readSecurityScoped(p12URL)
        let profileData = try readSecurityScoped(profileURL)
        try importPair(p12Data: p12Data, password: password, profileData: profileData)
    }

    /// Validates and stores one pair, and makes it the
    /// primary pair (keychain + CertMirror) so every
    /// existing consumer sees it exactly as before.
    func importPair(p12Data: Data, password: String, profileData: Data) throws {
        guard let certificate = ALTCertificate(p12Data: p12Data, password: password) else {
            throw NSError(domain: "StickContainer", code: -10, userInfo: [NSLocalizedDescriptionKey: ".p12を開けませんでした。パスワードを確認してください。"])
        }
        guard let profile = ALTProvisioningProfile(data: profileData) else {
            throw NSError(domain: "StickContainer", code: -11, userInfo: [NSLocalizedDescriptionKey: ".mobileprovisionを読み込めませんでした。"])
        }
        Self.storePairFiles(p12Data: p12Data, password: password, profileData: profileData, certificate: certificate, profile: profile)
        Keychain.set(p12Data, forKey: Keys.p12)
        Keychain.setString(password, forKey: Keys.p12Password)
        Keychain.set(profileData, forKey: Keys.profile)
        CertMirror.syncImported(p12: p12Data, password: password, profile: profileData)
        reload()
    }

    // MARK: Import (ZIP certificate package)

    /// Imports an ESign / KSign-style certificate package
    /// (.zip containing a .p12, one or more .mobileprovision
    /// files, and usually a password text file). Every
    /// profile in the package becomes a pair with the
    /// package's certificate, ready to sign with — the
    /// "automatic placement" the distribution sites assume.
    /// Returns the number of pairs imported.
    ///
    /// Password resolution order: the explicit `password`
    /// (retry from the UI), password candidates found in the
    /// package's text files, then the empty password. When
    /// none opens the certificate and no explicit password
    /// was given, throws CertificatePackageError.passwordRequired
    /// so the UI can ask and retry with the same ZIP.
    @discardableResult
    func importPackage(zipURL: URL, password: String? = nil) throws -> Int {
        let zipData = try readSecurityScoped(zipURL)
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("certpkg-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let zipPath = work.appendingPathComponent("package.zip")
        try zipData.write(to: zipPath)
        let extracted = work.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
        try fm.unzipItem(at: zipPath, to: extracted)

        // Packages often wrap everything in one folder;
        // search recursively.
        var files: [URL] = []
        if let enumerator = fm.enumerator(at: extracted, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where !url.hasDirectoryPath {
                files.append(url)
            }
        }
        let p12URLs = files.filter { ["p12", "pfx"].contains($0.pathExtension.lowercased()) }
        let profileURLs = files.filter { $0.pathExtension.lowercased() == "mobileprovision" }
        guard !p12URLs.isEmpty else { throw CertificatePackageError.noCertificateFound }
        guard !profileURLs.isEmpty else { throw CertificatePackageError.noProfileFound }

        var passwordCandidates: [String] = []
        if let password { passwordCandidates.append(password) }
        for txtURL in files where txtURL.pathExtension.lowercased() == "txt" {
            guard let data = try? Data(contentsOf: txtURL), data.count <= 4096,
                  let text = String(data: data, encoding: .utf8) else { continue }
            // The password is the first non-empty line; some
            // packages label it ("Password: xxxx"), so also
            // try the text after a colon.
            let firstLine = text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? ""
            if !firstLine.isEmpty {
                passwordCandidates.append(firstLine)
                if let colon = firstLine.firstIndex(of: ":") {
                    let tail = firstLine[firstLine.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !tail.isEmpty { passwordCandidates.append(tail) }
                }
            }
        }
        passwordCandidates.append("")
        // Dedupe, preserving order.
        var seenPasswords = Set<String>()
        passwordCandidates = passwordCandidates.filter { seenPasswords.insert($0).inserted }

        let profileDatas = profileURLs.compactMap { try? Data(contentsOf: $0) }
            .filter { ALTProvisioningProfile(data: $0) != nil }
        guard !profileDatas.isEmpty else { throw CertificatePackageError.noProfileFound }

        var importedCount = 0
        var openedAny = false
        for p12URL in p12URLs {
            guard let p12Data = try? Data(contentsOf: p12URL) else { continue }
            for candidate in passwordCandidates {
                guard ALTCertificate(p12Data: p12Data, password: candidate) != nil else { continue }
                openedAny = true
                for profileData in profileDatas {
                    try importPair(p12Data: p12Data, password: candidate, profileData: profileData)
                    importedCount += 1
                }
                break
            }
        }
        guard openedAny else {
            throw password != nil ? CertificatePackageError.wrongPassword : CertificatePackageError.passwordRequired
        }
        return importedCount
    }

    // MARK: Remove

    /// Removes one pair (by storage key). When the removed
    /// pair was the primary one, the next remaining pair is
    /// promoted to primary; when none remain, the primary
    /// slots are cleared too.
    func removePair(id: String) {
        let all = Self.loadAllPairs()
        let dir = Self.pairsDirectory.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        guard all.first?.key == id else {
            // Not the primary pair: the keychain / mirror
            // slots keep pointing at the primary, untouched.
            reload()
            return
        }
        // The primary pair was removed (its keychain copy
        // would otherwise resurrect it in loadAllPairs):
        // promote the next remaining pair, or clear the
        // primary slots when none remain.
        let remaining = all.filter { $0.key != id }
        if let next = remaining.first {
            Keychain.set(next.p12Data, forKey: Keys.p12)
            Keychain.setString(next.password, forKey: Keys.p12Password)
            Keychain.set(next.profileData, forKey: Keys.profile)
            CertMirror.syncImported(p12: next.p12Data, password: next.password, profile: next.profileData)
        } else {
            Keychain.remove(forKey: Keys.p12)
            Keychain.remove(forKey: Keys.p12Password)
            Keychain.remove(forKey: Keys.profile)
            CertMirror.clearImported()
        }
        reload()
    }

    func removeAll() {
        Keychain.remove(forKey: Keys.p12)
        Keychain.remove(forKey: Keys.p12Password)
        Keychain.remove(forKey: Keys.profile)
        CertMirror.clearImported()
        try? FileManager.default.removeItem(at: Self.pairsDirectory)
        reload()
    }

    /// Writes the primary pair to temporary files so the user
    /// can share / back it up （吸い出し）. Returns the file
    /// URLs (.p12 first, then .mobileprovision).
    func exportFiles() -> [URL] {
        var urls: [URL] = []
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CertificateExport", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let p12 = Keychain.data(forKey: Keys.p12) ?? CertMirror.importedP12() {
            let url = dir.appendingPathComponent("certificate.p12")
            if (try? p12.write(to: url, options: .atomic)) != nil { urls.append(url) }
        }
        if let profile = Keychain.data(forKey: Keys.profile) ?? CertMirror.importedProfile() {
            let url = dir.appendingPathComponent("profile.mobileprovision")
            if (try? profile.write(to: url, options: .atomic)) != nil { urls.append(url) }
        }
        return urls
    }

    // MARK: Signing pairs

    /// The primary (certificate, profile) pair for signing,
    /// if any pair is imported. Kept for callers that do not
    /// know the target app; per-app callers should use
    /// signingPair(for:).
    nonisolated func signingPair() -> (certificate: ALTCertificate, profile: ALTProvisioningProfile)? {
        Self.loadAllPairs().first.map { (certificate: $0.certificate, profile: $0.profile) }
    }

    /// The pair whose profile covers `bundleID` (exact or
    /// wildcard match), if one is imported. This is what
    /// lets an app installed with an external certificate
    /// package be refreshed with that same certificate: the
    /// matching pair is chosen automatically.
    nonisolated func signingPair(for bundleID: String) -> (certificate: ALTCertificate, profile: ALTProvisioningProfile)? {
        Self.loadAllPairs()
            .first { AppInstaller.profile($0.profile.bundleIdentifier, matches: bundleID) }
            .map { (certificate: $0.certificate, profile: $0.profile) }
    }

    // MARK: Pair storage

    struct LoadedPair {
        let key: String
        let p12Data: Data
        let password: String
        let profileData: Data
        let certificate: ALTCertificate
        let profile: ALTProvisioningProfile
    }

    /// Directory holding one subfolder per imported pair.
    /// Inside the store home, so it is the same physical
    /// directory from the store guest (RefreshRegistry uses
    /// the same reasoning).
    nonisolated static var pairsDirectory: URL {
        SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("ImportedCertificates", isDirectory: true)
    }

    /// Storage key for a pair: profile bundle ID + certificate
    /// serial, sanitized for use as a directory name.
    nonisolated static func pairKey(profile: ALTProvisioningProfile, certificate: ALTCertificate) -> String {
        let raw = "\(profile.bundleIdentifier)-\(certificate.serialNumber)"
        return raw.unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" ? String(scalar) : "_"
        }.joined()
    }

    nonisolated static func storePairFiles(p12Data: Data, password: String, profileData: Data, certificate: ALTCertificate, profile: ALTProvisioningProfile) {
        let dir = pairsDirectory.appendingPathComponent(pairKey(profile: profile, certificate: certificate), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? p12Data.write(to: dir.appendingPathComponent("cert.p12"), options: .atomic)
        try? Data(password.utf8).write(to: dir.appendingPathComponent("password.txt"), options: .atomic)
        try? profileData.write(to: dir.appendingPathComponent("profile.mobileprovision"), options: .atomic)
    }

    /// All imported pairs, primary first. The primary pair
    /// comes from the keychain (CertMirror fallback) exactly
    /// as before 9.8.0; the pairs directory contributes the
    /// rest (and a copy of the primary, deduped by key).
    nonisolated static func loadAllPairs() -> [LoadedPair] {
        var result: [LoadedPair] = []
        var seenKeys = Set<String>()

        func append(p12Data: Data, password: String, profileData: Data) {
            guard let certificate = ALTCertificate(p12Data: p12Data, password: password),
                  let profile = ALTProvisioningProfile(data: profileData) else { return }
            let key = pairKey(profile: profile, certificate: certificate)
            guard seenKeys.insert(key).inserted else { return }
            result.append(LoadedPair(key: key, p12Data: p12Data, password: password, profileData: profileData, certificate: certificate, profile: profile))
        }

        if let p12 = Keychain.data(forKey: Keys.p12) ?? CertMirror.importedP12(),
           let password = Keychain.string(forKey: Keys.p12Password) ?? CertMirror.importedPassword(),
           let profileData = Keychain.data(forKey: Keys.profile) ?? CertMirror.importedProfile() {
            append(p12Data: p12, password: password, profileData: profileData)
        }

        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(at: pairsDirectory, includingPropertiesForKeys: nil) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let p12 = try? Data(contentsOf: entry.appendingPathComponent("cert.p12")),
                      let passwordData = try? Data(contentsOf: entry.appendingPathComponent("password.txt")),
                      let password = String(data: passwordData, encoding: .utf8),
                      let profileData = try? Data(contentsOf: entry.appendingPathComponent("profile.mobileprovision")) else {
                    continue
                }
                append(p12Data: p12, password: password, profileData: profileData)
            }
        }
        return result
    }

    private func readSecurityScoped(_ url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try Data(contentsOf: url)
    }
}
