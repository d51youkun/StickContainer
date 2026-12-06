//
//  InstallCoordinator.swift
//  AltContainer integrated store
//
//  UI-side adapter over AppInstaller (9.7.0). Until 9.6.x
//  this class was a second state machine on top of the
//  pipeline — with its own certificate-takeover healing
//  layer, migration flow and adoption-refresh core. All
//  of that is gone: every operation below is a download
//  (when the flow needs one) plus a single call into
//  AppInstaller's one install flow, which is where
//  certificate preparation, signing and installation now
//  live, SideStore-style. This class only owns the
//  published UI state and the refresh bookkeeping.
//

import Foundation

@MainActor
final class InstallCoordinator: ObservableObject {
    @Published var preparedApp: PreparedApp?
    @Published var sourceApp: SourceApp?
    @Published var showDetail = false

    @Published var isWorking = false
    @Published var statusText: String?
    @Published var progress: Double = 0
    @Published var errorMessage: String?
    @Published var completionMessage: String?

    /// Cancellation for the waits and loops that check it.
    /// Steps already running inside the device library
    /// finish on their own, so cancellation is best-effort
    /// rather than instant.
    let cancellation = CancellationToken()
    var isCancelRequested: Bool { cancellation.isCancelled }

    private var originalIPAURL: URL?
    private let installer = AppInstaller()

    init() {
        // Launch breadcrumbs: begin() runs in AccountStore.init
        // (earliest store object); bracket the rest of the
        // launch sequence so a launch crash names its step.
        LaunchDiagnostics.step("ストア初期化")
        // A previous install/refresh that terminated without
        // finishing left its breadcrumb log behind; name the
        // exact step it died in. Store guest only: the
        // host-side recovery runs the engine in the host
        // process, and consuming the notice there would eat
        // the message the store UI is supposed to show.
        guard SharedAccountStorage.isStoreGuest else { return }
        switch RefreshDiagnostics.consumePreviousRunState() {
        case .interrupted(let interruptedStep):
            errorMessage = "前回のインストール／リフレッシュは「\(interruptedStep)」の途中でアプリが終了しました。もう一度お試しください。繰り返す場合は、この文言をそのまま報告してください。"
        case .expectedSelfTermination:
            // The previous run reinstalled StickContainer
            // over itself; iOS terminating the app during
            // the bundle replacement is the normal ending,
            // not a crash.
            completionMessage = "前回はStickContainer自身の再インストール中に終了しました。これは上書きインストールに伴う正常な終了です。証明書の一致状態を確認してください。"
        case nil:
            break
        }
        if errorMessage == nil, completionMessage == nil,
           let launchStep = LaunchDiagnostics.consumeInterruptedStep() {
            errorMessage = "前回の起動は「\(launchStep)」の途中でアプリが終了しました。繰り返す場合は、この文言をそのまま報告してください。"
        }
    }

    func cancelCurrentOperation() {
        cancellation.cancel()
        statusText = "キャンセルしています…"
    }

    private func reportProgress(_ text: String, _ fraction: Double) {
        statusText = text
        if fraction >= 0 {
            progress = fraction
        }
    }

    // MARK: Prepare

    func prepareFromSourceApp(_ app: SourceApp) {
        guard let version = app.latestVersion, let url = URL(string: version.downloadURL) else {
            errorMessage = "ダウンロードURLがありません。"
            return
        }
        sourceApp = app
        Task {
            isWorking = true
            statusText = "ダウンロードしています…"
            defer { isWorking = false }
            do {
                let local = try await Self.downloadIPA(from: url, fileName: "\(app.bundleIdentifier).ipa")
                try await prepare(ipaURL: local)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func prepareFromLocalIPA(_ url: URL) {
        sourceApp = nil
        Task {
            isWorking = true
            defer { isWorking = false }
            do {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let local = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.removeItem(at: local)
                try FileManager.default.copyItem(at: url, to: local)
                try await prepare(ipaURL: local)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func prepare(ipaURL: URL) async throws {
        statusText = "アプリを読み込んでいます…"
        let prepared = try installer.prepare(ipaURL: ipaURL)
        originalIPAURL = ipaURL
        preparedApp = prepared
        showDetail = true
    }

    func dismissDetail() {
        showDetail = false
        preparedApp?.cleanup()
        preparedApp = nil
        originalIPAURL = nil
    }

    static func downloadIPA(from url: URL, fileName: String) async throws -> URL {
        let (downloaded, _) = try await URLSession.shared.download(from: url)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: local)
        try FileManager.default.moveItem(at: downloaded, to: local)
        return local
    }

    // MARK: Install (metadata screen)

    func install(method: SigningMethod, bundleIDOverride: String?, accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore? = nil) {
        guard var preparedApp, let originalIPAURL else { return }
        Task {
            cancellation.reset()
            isWorking = true
            progress = 0
            RefreshDiagnostics.begin("インストール: \(preparedApp.bundleID)")
            defer {
                isWorking = false
                RefreshDiagnostics.end()
            }
            do {
                if let bundleIDOverride, bundleIDOverride != preparedApp.bundleID {
                    statusText = "バンドルIDを変更しています…"
                    try installer.rewriteBundleID(prepared: &preparedApp, newBundleID: bundleIDOverride)
                }
                let installedBundleID = try await installer.signAndInstall(
                    prepared: &preparedApp,
                    method: method,
                    accountStore: accountStore,
                    importedStore: importedStore,
                    progress: { [weak self] text, fraction in
                        Task { @MainActor in
                            self?.reportProgress(text, fraction)
                        }
                    }
                )
                // Cache the original IPA + signing method for
                // refresh. installedBundleID is what signing
                // actually used, which can differ from the
                // requested ID when that explicit App ID
                // belongs to another team.
                try RefreshRegistry.register(bundleID: installedBundleID, name: preparedApp.name, method: method, originalIPA: originalIPAURL)
                completionMessage = "「\(preparedApp.name)」をインストールしました。"
                dismissDetail()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Refresh

    /// Core of a single refresh: the cached IPA goes
    /// through the same install flow again (which renews
    /// the profiles), targeted at the recorded on-device
    /// bundle ID. Throws on failure. Shared by the one-tap
    /// refresh and refreshAll().
    func performRefresh(record: RefreshRegistry.Record, accountStore: AccountStore, importedStore: ImportedCertificateStore) async throws {
        let cached = RefreshRegistry.cacheDirectory.appendingPathComponent(record.cachedIPAName)
        guard FileManager.default.fileExists(atPath: cached.path) else {
            throw NSError(domain: "StickContainer", code: -30, userInfo: [NSLocalizedDescriptionKey: "キャッシュしたIPAが見つかりません。再度インストールしてください。"])
        }
        var method = SigningMethod(rawValue: record.method) ?? .appleID
        if method == .importedCertificate,
           importedStore.signingPair(for: record.bundleID) == nil,
           accountStore.isSignedIn {
            // The pair this app was refreshed with is gone
            // (removed, or replaced by a package whose
            // profiles no longer cover it). Fall back to the
            // Apple ID flow for this run instead of failing
            // outright; the record keeps its method, so
            // re-importing the pair restores the original
            // route.
            RefreshDiagnostics.step("取り込み証明書が無いためApple ID方式でリフレッシュ")
            method = .appleID
        }
        let finalBundleID = try await installer.install(
            ipaURL: cached,
            targetBundleID: record.bundleID,
            method: method,
            accountStore: accountStore,
            importedStore: importedStore,
            progress: { [weak self] text, fraction in
                Task { @MainActor in
                    self?.reportProgress(text, fraction)
                }
            }
        )
        if finalBundleID == record.bundleID {
            RefreshRegistry.touch(bundleID: record.bundleID)
        } else {
            // Signed under the current team's variant
            // because the recorded ID belongs to another
            // team: this landed as a separate copy. Move
            // the refresh record to it.
            try RefreshRegistry.register(bundleID: finalBundleID, name: record.name, method: method, originalIPA: cached)
            RefreshRegistry.remove(bundleID: record.bundleID)
        }
    }

    func refresh(record: RefreshRegistry.Record, accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore? = nil) {
        Task {
            cancellation.reset()
            isWorking = true
            progress = 0
            RefreshDiagnostics.begin("リフレッシュ: \(record.bundleID)")
            defer {
                isWorking = false
                RefreshDiagnostics.end()
            }
            do {
                try await performRefresh(record: record, accountStore: accountStore, importedStore: importedStore)
                completionMessage = "「\(record.name)」をリフレッシュしました。"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Refresh for an app that is on the device but was NOT
    /// installed by this store (e.g. sideloaded through
    /// E-Sign): downloads the newest IPA from the app's
    /// source and installs it over the existing app under
    /// the SAME (on-device) bundle ID, so the app and its
    /// data carry over. The app is registered afterwards,
    /// so later refreshes run from the cached IPA like any
    /// store-managed app. `forcedMethod` pins the signing
    /// source (the host migration uses .appleID).
    @discardableResult
    func performAdoptionRefresh(installed: DeviceLink.InstalledAppInfo, sourceApp: SourceApp, forcedMethod: SigningMethod?, accountStore: AccountStore, importedStore: ImportedCertificateStore, preDownloadedIPA: URL? = nil) async throws -> (method: SigningMethod, finalBundleID: String) {
        let local: URL
        if let preDownloadedIPA {
            // The host migration downloads the IPA before
            // any certificate step, so a network failure can
            // never strand the host.
            local = preDownloadedIPA
        } else {
            guard let version = sourceApp.latestVersion, let url = URL(string: version.downloadURL) else {
                throw NSError(domain: "StickContainer", code: -40, userInfo: [NSLocalizedDescriptionKey: "ダウンロードURLがありません。"])
            }
            statusText = "ダウンロードしています…"
            local = try await Self.downloadIPA(from: url, fileName: "\(sourceApp.bundleIdentifier).ipa")
        }

        // The imported pair (e.g. from E-Sign) is the
        // primary signing source whenever its profile
        // covers the on-device bundle ID — per the user's
        // setup, that pair is what everything should
        // complete with. The Apple ID flow is the fallback
        // (it also renews profiles).
        let method: SigningMethod
        if let forcedMethod {
            method = forcedMethod
        } else if importedStore.signingPair(for: installed.bundleID) != nil {
            // A pair covering this app's bundle ID is
            // imported (9.8.0 per-app pair selection): this
            // is the external-certificate case — the app was
            // installed with that certificate (ESign / KSign
            // + a distributed certificate package), so it is
            // refreshed with the same certificate and no
            // Apple ID portal work.
            method = .importedCertificate
        } else if accountStore.isSignedIn {
            method = .appleID
        } else if importedStore.signingPair() != nil {
            // Surfaces the profile-mismatch error with
            // guidance instead of a sign-in demand.
            method = .importedCertificate
        } else {
            method = .appleID
        }

        let finalBundleID = try await installer.install(
            ipaURL: local,
            targetBundleID: installed.bundleID,
            method: method,
            accountStore: accountStore,
            importedStore: importedStore,
            progress: { [weak self] text, fraction in
                Task { @MainActor in
                    self?.reportProgress(text, fraction)
                }
            }
        )
        try RefreshRegistry.register(bundleID: finalBundleID, name: installed.name, method: method, originalIPA: local)
        return (method, finalBundleID)
    }

    func refreshAdoptable(installed: DeviceLink.InstalledAppInfo, sourceApp: SourceApp, accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore? = nil) {
        Task {
            cancellation.reset()
            isWorking = true
            progress = 0
            RefreshDiagnostics.begin("取り込みリフレッシュ: \(installed.bundleID)")
            defer {
                isWorking = false
                RefreshDiagnostics.end()
            }
            do {
                let result = try await performAdoptionRefresh(installed: installed, sourceApp: sourceApp, forcedMethod: nil, accountStore: accountStore, importedStore: importedStore)
                if result.finalBundleID == installed.bundleID {
                    completionMessage = "「\(installed.name)」をリフレッシュしました。次回からは通常のリフレッシュ対象になります。"
                } else {
                    completionMessage = "「\(installed.name)」は別チームのApp IDだったため、現在のアカウント用ID（\(result.finalBundleID)）で別コピーとしてインストールしました。元のアプリとデータはそのまま残っています。"
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Connection wait

    /// Waits (bounded) for the device tunnel to come up,
    /// with the reason on failure in errorMessage. Returns
    /// false when the wait cannot succeed, was cancelled,
    /// or timed out.
    func waitForConnectionIfNeeded() async -> Bool {
        if DeviceLink.shared.isConnected { return true }
        statusText = "デバイスへの接続を待っています…"
        RefreshDiagnostics.step("デバイス接続待ち")
        if let reason = await AppInstaller.waitForConnection(token: cancellation) {
            if !cancellation.isCancelled {
                errorMessage = reason
            }
            return false
        }
        return true
    }

    // MARK: Host migration

    /// Migration for the "installed with someone else's
    /// certificate" state (iLoader / E-Sign): the host is
    /// reinstalled signed with the store's own certificate.
    /// There is no separate migration machinery (9.7.0):
    /// certificate preparation — including taking over
    /// from the install certificate — is one step of the
    /// install flow itself, so this is preflight (pairing,
    /// tunnel, source, IPA download, all before anything
    /// destructive) followed by the standard install of
    /// the host IPA under its on-device bundle ID.
    func migrateHostToOwnCertificate(accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore) {
        Task {
            cancellation.reset()
            isWorking = true
            progress = 0
            RefreshDiagnostics.begin("本体移行（StickStore設定から）")
            defer {
                isWorking = false
                RefreshDiagnostics.end()
            }
            do {
                guard let identity = InstallIdentity.current(),
                      let hostBundleID = identity.hostBundleIdentifier else {
                    throw NSError(domain: "StickContainer", code: -41, userInfo: [NSLocalizedDescriptionKey: "インストール情報を読み取れませんでした（プロファイルが見つかりません）。"])
                }
                guard PairingStore.usablePairingFileURL() != nil else {
                    throw NSError(domain: "StickContainer", code: -40, userInfo: [NSLocalizedDescriptionKey: "ペアリングファイルが未設定のため、移行を開始できません。設定の「ペアリング」から「このデバイスとペアリングする」で作成するか、ファイルを読み込んでから、もう一度お試しください。"])
                }
                _ = try await accountStore.ensureSession()
                guard await waitForConnectionIfNeeded() else {
                    if cancellation.isCancelled {
                        errorMessage = "移行をキャンセルしました。証明書は変更していません。"
                    }
                    return
                }
                statusText = "本体アプリを確認しています…"
                let installedApps = try await Task.detached(priority: .userInitiated) {
                    try DeviceLink.shared.installedApps()
                }.value
                guard let installed = installedApps.first(where: { $0.bundleID == hostBundleID }) else {
                    throw NSError(domain: "StickContainer", code: -43, userInfo: [NSLocalizedDescriptionKey: "本体アプリがデバイス上に見つかりませんでした。"])
                }
                await sourceStore.refresh()
                guard let sourceApp = sourceStore.sources.flatMap({ $0.apps }).first(where: {
                    hostBundleID == $0.bundleIdentifier || hostBundleID.hasPrefix($0.bundleIdentifier + ".")
                }) else {
                    throw NSError(domain: "StickContainer", code: -44, userInfo: [NSLocalizedDescriptionKey: "ソースに本体アプリが見つかりませんでした。"])
                }
                guard let version = sourceApp.latestVersion,
                      let downloadURL = URL(string: version.downloadURL) else {
                    throw NSError(domain: "StickContainer", code: -40, userInfo: [NSLocalizedDescriptionKey: "ダウンロードURLがありません。"])
                }
                statusText = "最新版をダウンロードしています…"
                let localIPA = try await Self.downloadIPA(from: downloadURL, fileName: "\(sourceApp.bundleIdentifier).ipa")
                _ = try await performAdoptionRefresh(installed: installed, sourceApp: sourceApp, forcedMethod: .appleID, accountStore: accountStore, importedStore: importedStore, preDownloadedIPA: localIPA)
                completionMessage = "移行が完了しました。StickContainerはStickStoreの証明書で署名されました。次回からは通常のリフレッシュが使えます。"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Refreshes every app this store manages, one after
    /// another. StickContainer itself goes last: its
    /// reinstall terminates this process, so anything
    /// queued after it would never run.
    func refreshAll(accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore? = nil) async -> (succeeded: Int, failed: Int, total: Int) {
        let records = RefreshRegistry.records().sorted { lhs, rhs in
            let lhsIsSelf = AppInstaller.isSelfReinstall(bundleID: lhs.bundleID)
            let rhsIsSelf = AppInstaller.isSelfReinstall(bundleID: rhs.bundleID)
            if lhsIsSelf != rhsIsSelf { return rhsIsSelf }
            return false
        }
        guard !records.isEmpty else { return (0, 0, 0) }
        isWorking = true
        cancellation.reset()
        progress = 0
        RefreshDiagnostics.begin("全アプリリフレッシュ")
        defer {
            isWorking = false
            RefreshDiagnostics.end()
        }

        guard await waitForConnectionIfNeeded() else {
            return (0, records.count, records.count)
        }

        var succeeded = 0
        var failed = 0
        for (index, record) in records.enumerated() {
            if cancellation.isCancelled { break }
            statusText = "リフレッシュ中（\(index + 1)/\(records.count)）：\(record.name)"
            do {
                try await performRefresh(record: record, accountStore: accountStore, importedStore: importedStore)
                succeeded += 1
            } catch {
                failed += 1
            }
            progress = Double(index + 1) / Double(records.count)
        }
        statusText = nil
        return (succeeded, failed, records.count)
    }
}
