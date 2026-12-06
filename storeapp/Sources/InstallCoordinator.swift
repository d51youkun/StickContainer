//
//  InstallCoordinator.swift
//  AltContainer integrated store
//
//  Drives the UI side of installing: download (or pick) an IPA,
//  prepare it for the metadata screen, then sign + install it with
//  progress reporting. Also implements refresh for apps this store
//  installed before (their original IPAs are cached).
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
    /// True while the self-reinstall confirmation is
    /// waiting for the user (9.5.7): the package transfer
    /// has completed and the final install — which
    /// terminates this app while its bundle is replaced —
    /// has not started yet. The store overlay and the
    /// host recovery UI both key their prompt off this.
    @Published var selfReinstallConfirmationRequested = false
    private var selfReinstallContinuation: CheckedContinuation<Bool, Never>?

    /// Set by the cancel button on the progress overlay. Waits
    /// and multi-step loops check it at their checkpoints and
    /// stop early; a step already running inside the device
    /// library finishes on its own, so cancellation is
    /// best-effort rather than instant.
    private var cancelRequested = false

    /// Whether the current top-level operation already
    /// reinstalled the host (StickContainer itself) — tracked
    /// so a SideStore-style certificate takeover (9.6.0)
    /// knows whether it still owes the host a reinstall with
    /// the new certificate before the operation may end.
    /// Reset at the start of every top-level operation.
    private var hostReinstalledInCurrentOperation = false

    func cancelCurrentOperation() {
        cancelRequested = true
        statusText = "キャンセルしています…"
        resolveSelfReinstallConfirmation(false)
    }

    /// Asks the user to approve the final install step of
    /// a self-reinstall (9.5.7). Called by the pipeline
    /// after the package transfer has completed; the
    /// install itself closes this app, so it must not
    /// start unannounced. Resolved by the prompt's
    /// buttons (or by cancellation).
    func confirmSelfReinstall() async -> Bool {
        statusText = "転送が完了しました。インストールを開始すると、このアプリは自動的に終了します。終了後、もう一度開いてください。"
        progress = 0.5
        selfReinstallConfirmationRequested = true
        return await withCheckedContinuation { continuation in
            selfReinstallContinuation = continuation
        }
    }

    func resolveSelfReinstallConfirmation(_ approved: Bool) {
        guard let continuation = selfReinstallContinuation else { return }
        selfReinstallContinuation = nil
        selfReinstallConfirmationRequested = false
        continuation.resume(returning: approved)
    }

    /// Package + install with the self-reinstall
    /// confirmation wired to this coordinator's prompt.
    private func packageAndInstall(prepared: PreparedApp) async throws {
        try await pipeline.packageAndInstall(
            prepared: prepared,
            progress: { [weak self] text, fraction in
                Task { @MainActor in
                    self?.statusText = text
                    self?.progress = fraction
                }
            },
            confirmSelfReinstall: { [weak self] in
                guard let self else { return false }
                return await self.confirmSelfReinstall()
            }
        )
        if SigningPipeline.isSelfReinstall(bundleID: prepared.bundleID) {
            hostReinstalledInCurrentOperation = true
        }
    }

    /// Completes a SideStore-style certificate takeover
    /// (9.6.0). When certificate preparation revoked the
    /// certificate the host was installed with and created
    /// the store's own, the host's embedded profile still
    /// points at the revoked certificate — the state that
    /// broke JIT-less signing and guest launch in the
    /// pre-9.5.1 accidents. SideStore heals this by
    /// refreshing itself in the same run; here, if the
    /// operation did not already reinstall the host, the
    /// host is reinstalled now (newest source IPA, signed
    /// with the store's own certificate, with the usual
    /// transfer-then-confirm self-reinstall flow) before
    /// the operation is allowed to finish. Throws with
    /// recovery guidance when the reinstall cannot run, so
    /// the user is never silently left with a stranded
    /// host.
    private func healHostAfterCertificateTakeoverIfNeeded(accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore?) async throws {
        guard accountStore.certificateTakeoverOccurred else { return }
        accountStore.resetCertificateTakeover()
        guard !hostReinstalledInCurrentOperation else { return }
        guard let identity = InstallIdentity.current(),
              let hostBundleID = identity.hostBundleIdentifier else {
            throw NSError(domain: "StickContainer", code: -61, userInfo: [NSLocalizedDescriptionKey: "証明書を作り直しましたが、本体のインストール情報を読み取れなかったため、本体を自動で入れ直せませんでした。このままアプリを閉じずに、本体設定 → Apple ID →「復旧」から本体を入れ直してください。"])
        }
        guard PairingStore.usablePairingFileURL() != nil else {
            throw NSError(domain: "StickContainer", code: -62, userInfo: [NSLocalizedDescriptionKey: "証明書を作り直しましたが、ペアリングファイルが未設定のため、本体を自動で入れ直せませんでした。このままアプリを閉じずに、設定の「ペアリング」で作成してから、本体設定 → Apple ID →「復旧」で本体を入れ直してください。"])
        }
        guard await waitForConnectionIfNeeded() else {
            throw NSError(domain: "StickContainer", code: -63, userInfo: [NSLocalizedDescriptionKey: "証明書を作り直しましたが、デバイスに接続できなかったため、本体を自動で入れ直せませんでした。LocalDevVPNをオンにして、本体設定 → Apple ID →「復旧」から本体を入れ直してください。"])
        }
        let store = sourceStore ?? SourceStore()
        await store.refresh()
        guard let sourceApp = store.sources.flatMap({ $0.apps }).first(where: {
            hostBundleID == $0.bundleIdentifier || hostBundleID.hasPrefix($0.bundleIdentifier + ".")
        }) else {
            throw NSError(domain: "StickContainer", code: -64, userInfo: [NSLocalizedDescriptionKey: "証明書を作り直しましたが、ソースに本体アプリが見つからなかったため、本体を自動で入れ直せませんでした。ネットワーク接続を確認して、本体設定 → Apple ID →「復旧」から本体を入れ直してください。"])
        }
        statusText = "証明書を作り直したため、本体を入れ直しています…"
        RefreshDiagnostics.step("証明書移行に伴う本体の入れ直し")
        let installed = DeviceLink.InstalledAppInfo(
            bundleID: hostBundleID,
            name: "StickContainer",
            version: "",
            isDeveloperApp: true,
            isUserApp: true
        )
        _ = try await performAdoptionRefresh(installed: installed, sourceApp: sourceApp, forcedMethod: .appleID, accountStore: accountStore, importedStore: importedStore)
    }

    var isCancelRequested: Bool { cancelRequested }

    private var originalIPAURL: URL?
    private let pipeline = SigningPipeline()

    init() {
        // Launch breadcrumbs: begin() runs in AccountStore.init
        // (earliest store object, 9.5.0); bracket the rest of
        // the launch sequence so a launch crash names its step
        // next time.
        LaunchDiagnostics.step("ストア初期化")
        // A previous install/refresh that terminated without
        // finishing (crash / jetsam) left its breadcrumb log
        // behind; name the exact step it died in instead of
        // the user only seeing the app vanish.
        // Store guest only (9.5.2): the host-side recovery
        // creates a coordinator in the host process, and
        // consuming the notice there would eat the message
        // the store UI is supposed to show (and the recovery
        // run writes its own breadcrumb log anyway).
        guard SharedAccountStorage.isStoreGuest else { return }
        switch RefreshDiagnostics.consumePreviousRunState() {
        case .interrupted(let interruptedStep):
            errorMessage = "前回のインストール／リフレッシュは「\(interruptedStep)」の途中でアプリが終了しました。もう一度お試しください。繰り返す場合は、この文言をそのまま報告してください。"
        case .expectedSelfTermination:
            // The previous run reinstalled StickContainer
            // over itself; iOS terminating the app during
            // the bundle replacement is the normal ending,
            // not a crash (9.5.7).
            completionMessage = "前回はStickContainer自身の再インストール中に終了しました。これは上書きインストールに伴う正常な終了です。証明書の一致状態を確認してください。"
        case nil:
            break
        }
        if errorMessage == nil, completionMessage == nil,
           let launchStep = LaunchDiagnostics.consumeInterruptedStep() {
            errorMessage = "前回の起動は「\(launchStep)」の途中でアプリが終了しました。繰り返す場合は、この文言をそのまま報告してください。"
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
                let (downloaded, _) = try await URLSession.shared.download(from: url)
                let local = FileManager.default.temporaryDirectory.appendingPathComponent("\(app.bundleIdentifier).ipa")
                try? FileManager.default.removeItem(at: local)
                try FileManager.default.moveItem(at: downloaded, to: local)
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
        let prepared = try pipeline.prepare(ipaURL: ipaURL)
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

    // MARK: Install

    func install(method: SigningMethod, bundleIDOverride: String?, accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore? = nil) {
        guard var preparedApp, let originalIPAURL else { return }
        Task {
            cancelRequested = false
            accountStore.resetCertificateTakeover()
            hostReinstalledInCurrentOperation = false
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
                    try pipeline.rewriteBundleID(prepared: &preparedApp, newBundleID: bundleIDOverride)
                }
                let installedBundleID = try await pipeline.sign(
                    prepared: &preparedApp,
                    method: method,
                    accountStore: accountStore,
                    importedStore: importedStore,
                    progress: { [weak self] text in
                        Task { @MainActor in
                            self?.statusText = text
                        }
                    }
                )
                try await packageAndInstall(prepared: preparedApp)
                // Cache the original IPA + signing method for refresh.
                // installedBundleID is what signing actually used,
                // which can differ from the requested ID when that
                // explicit App ID belongs to another team.
                try RefreshRegistry.register(bundleID: installedBundleID, name: preparedApp.name, method: method, originalIPA: originalIPAURL)
                try await healHostAfterCertificateTakeoverIfNeeded(accountStore: accountStore, importedStore: importedStore, sourceStore: sourceStore)
                completionMessage = "「\(preparedApp.name)」をインストールしました。"
                dismissDetail()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Refresh

    /// Core of a single refresh: re-signs the cached IPA and
    /// reinstalls it. Throws on failure. Shared by the one-tap
    /// refresh and by refreshAll().
    func performRefresh(record: RefreshRegistry.Record, accountStore: AccountStore, importedStore: ImportedCertificateStore) async throws {
        let cached = RefreshRegistry.cacheDirectory.appendingPathComponent(record.cachedIPAName)
        guard FileManager.default.fileExists(atPath: cached.path) else {
            throw NSError(domain: "StickContainer", code: -30, userInfo: [NSLocalizedDescriptionKey: "キャッシュしたIPAが見つかりません。再度インストールしてください。"])
        }
        var prepared = try pipeline.prepare(ipaURL: cached)
        defer { prepared.cleanup() }
        // Apps adopted from another installer (see refreshAdoptable)
        // keep their on-device bundle ID, which can differ from the
        // cached IPA's own ID by a team suffix; re-apply it so the
        // refresh lands on the same app, not a second copy.
        if prepared.bundleID != record.bundleID {
            try pipeline.rewriteBundleID(prepared: &prepared, newBundleID: record.bundleID)
        }
        let method = SigningMethod(rawValue: record.method) ?? .appleID
        let finalBundleID = try await pipeline.sign(
            prepared: &prepared,
            method: method,
            accountStore: accountStore,
            importedStore: importedStore,
            progress: { [weak self] text in
                Task { @MainActor in
                    self?.statusText = text
                }
            }
        )
        try await packageAndInstall(prepared: prepared)
        if finalBundleID == record.bundleID {
            RefreshRegistry.touch(bundleID: record.bundleID)
        } else {
            // Signed under the current team's variant because the
            // recorded ID belongs to another team: this landed as
            // a separate copy. Move the refresh record to it.
            try RefreshRegistry.register(bundleID: finalBundleID, name: record.name, method: method, originalIPA: cached)
            RefreshRegistry.remove(bundleID: record.bundleID)
        }
    }

    func refresh(record: RefreshRegistry.Record, accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore? = nil) {
        Task {
            cancelRequested = false
            accountStore.resetCertificateTakeover()
            hostReinstalledInCurrentOperation = false
            isWorking = true
            progress = 0
            RefreshDiagnostics.begin("リフレッシュ: \(record.bundleID)")
            defer {
                isWorking = false
                RefreshDiagnostics.end()
            }
            do {
                try await performRefresh(record: record, accountStore: accountStore, importedStore: importedStore)
                try await healHostAfterCertificateTakeoverIfNeeded(accountStore: accountStore, importedStore: importedStore, sourceStore: sourceStore)
                completionMessage = "「\(record.name)」をリフレッシュしました。"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Refresh for an app that is on the device but was NOT
    /// installed by this store (e.g. sideloaded through E-Sign):
    /// downloads the newest IPA from the app's source, signs it,
    /// and installs it over the existing app under the SAME
    /// (on-device) bundle ID, so the app and its data carry over.
    /// The app is registered afterwards, so later refreshes run
    /// from the cached IPA like any store-managed app. This is
    /// what gives "My Apps" real refresh targets for apps the
    /// user already has — most importantly StickContainer itself.
    func refreshAdoptable(installed: DeviceLink.InstalledAppInfo, sourceApp: SourceApp, accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore? = nil) {
        Task {
            cancelRequested = false
            accountStore.resetCertificateTakeover()
            hostReinstalledInCurrentOperation = false
            isWorking = true
            progress = 0
            RefreshDiagnostics.begin("取り込みリフレッシュ: \(installed.bundleID)")
            defer {
                isWorking = false
                RefreshDiagnostics.end()
            }
            do {
                let result = try await performAdoptionRefresh(installed: installed, sourceApp: sourceApp, forcedMethod: nil, accountStore: accountStore, importedStore: importedStore)
                try await healHostAfterCertificateTakeoverIfNeeded(accountStore: accountStore, importedStore: importedStore, sourceStore: sourceStore)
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

    /// Core of the adoption refresh (see refreshAdoptable):
    /// downloads the source's newest IPA, rewrites its bundle ID
    /// to the on-device one, signs and installs over the existing
    /// app. `forcedMethod` pins the signing source — the
    /// migration flow uses .appleID because by then the store
    /// owns a fresh certificate of its own.
    @discardableResult
    func performAdoptionRefresh(installed: DeviceLink.InstalledAppInfo, sourceApp: SourceApp, forcedMethod: SigningMethod?, accountStore: AccountStore, importedStore: ImportedCertificateStore, preDownloadedIPA: URL? = nil) async throws -> (method: SigningMethod, finalBundleID: String) {
        let local: URL
        if let preDownloadedIPA {
            // Host migration downloads the IPA before revoking
            // the install certificate, so a network failure can
            // never strand the host after the destructive step.
            local = preDownloadedIPA
        } else {
            guard let version = sourceApp.latestVersion, let url = URL(string: version.downloadURL) else {
                throw NSError(domain: "StickContainer", code: -40, userInfo: [NSLocalizedDescriptionKey: "ダウンロードURLがありません。"])
            }
            statusText = "ダウンロードしています…"
            let (downloaded, _) = try await URLSession.shared.download(from: url)
            local = FileManager.default.temporaryDirectory.appendingPathComponent("\(sourceApp.bundleIdentifier).ipa")
            try? FileManager.default.removeItem(at: local)
            try FileManager.default.moveItem(at: downloaded, to: local)
        }

        var prepared = try pipeline.prepare(ipaURL: local)
        defer { prepared.cleanup() }
        if installed.bundleID != prepared.bundleID {
            statusText = "バンドルIDを変更しています…"
            try pipeline.rewriteBundleID(prepared: &prepared, newBundleID: installed.bundleID)
        }
        // The imported pair (e.g. from E-Sign) is the
        // primary signing source whenever its profile
        // covers the on-device bundle ID — per the user's
        // setup, that pair is what everything should
        // complete with. The Apple ID flow is the fallback
        // (it also renews profiles). Until 9.1.0 a
        // signed-in user always took the Apple ID path,
        // which died with error 7460 when the team already
        // had a certificate whose key was lost.
        let method: SigningMethod
        if let forcedMethod {
            method = forcedMethod
        } else if let pair = importedStore.signingPair(),
                  SigningPipeline.profile(pair.profile.bundleIdentifier, matches: installed.bundleID) {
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
        let finalBundleID = try await pipeline.sign(
            prepared: &prepared,
            method: method,
            accountStore: accountStore,
            importedStore: importedStore,
            progress: { [weak self] text in
                Task { @MainActor in
                    self?.statusText = text
                }
            }
        )
        try await packageAndInstall(prepared: prepared)
        try RefreshRegistry.register(bundleID: finalBundleID, name: prepared.name, method: method, originalIPA: local)
        return (method, finalBundleID)
    }

    // MARK: Migration (install certificate -> the store's own)

    /// Waits (bounded) for the device tunnel to come up. Used
    /// before any flow whose steps need the idevice connection
    /// while the VPN may still be starting.
    ///
    /// Checks the pairing file FIRST: without a usable one the
    /// tunnel can never come up, and the previous behaviour —
    /// spinning on a modal until a long counter ran out — left
    /// the user stuck with no explanation. The deadline is a
    /// wall clock (each probe also spends seconds in Bonjour
    /// discovery and a blocking FFI connect, so counting only
    /// the sleeps understated the real wait), and the overlay's
    /// cancel button stops the wait at the next checkpoint.
    /// Returns false (with errorMessage set) when the wait
    /// cannot succeed, was cancelled, or timed out.
    func waitForConnectionIfNeeded() async -> Bool {
        if DeviceLink.shared.isConnected { return true }
        guard PairingStore.usablePairingFileURL() != nil else {
            errorMessage = "ペアリングファイルが未設定のため、デバイスに接続できません。設定の「ペアリング」から「このデバイスとペアリングする」で作成するか、LL Pairなどで書き出したファイルを読み込んでください。"
            return false
        }
        statusText = "デバイスへの接続を待っています…"
        let deadline = Date().addingTimeInterval(60)
        while !DeviceLink.shared.isConnected && Date() < deadline {
            if cancelRequested { return false }
            // The probe blocks on FFI calls, so run it off
            // the main actor. Lightweight UDID probe only
            // (9.5.4): probing with installedApps() pulled
            // the full app list through the FFI on every
            // retry, and that call was in flight when the
            // host-side recovery exited during this wait
            // on device (9.5.3).
            let probe = Task.detached { try? DeviceLink.shared.probeConnection() }
            _ = await probe.value
            if DeviceLink.shared.isConnected { break }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        if cancelRequested { return false }
        guard DeviceLink.shared.isConnected else {
            errorMessage = "デバイスに接続できませんでした。LocalDevVPNがオンになっているか確認してください。繰り返し失敗する場合は、設定の「ペアリング」からペアリングを作り直してください。"
            return false
        }
        return true
    }

    /// Migration for the "installed with someone else's
    /// certificate" state (iLoader / E-Sign): the install
    /// certificate blocks creation of the store's own
    /// certificate, but revoking it invalidates the host itself.
    /// After the user's explicit confirmation in Settings this
    /// flow (1) revokes the install certificate, (2) creates the
    /// store's own certificate, and (3) reinstalls the host over
    /// itself signed with the new certificate — completing the
    /// handover in one run. From then on, signing, refresh and
    /// the host-side certificate import all work with the
    /// store's own certificate.
    func migrateHostToOwnCertificate(accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore) {
        Task {
            isWorking = true
            cancelRequested = false
            accountStore.resetCertificateTakeover()
            hostReinstalledInCurrentOperation = false
            progress = 0
            defer { isWorking = false }
            do {
                guard let identity = InstallIdentity.current(),
                      let hostBundleID = identity.hostBundleIdentifier else {
                    throw NSError(domain: "StickContainer", code: -41, userInfo: [NSLocalizedDescriptionKey: "インストール情報を読み取れませんでした（プロファイルが見つかりません）。"])
                }
                // The reinstall step needs the device tunnel, and
                // the tunnel needs a pairing file. Check BEFORE
                // revoking anything: discovering this only after
                // the install certificate is gone would strand
                // the host.
                guard PairingStore.usablePairingFileURL() != nil else {
                    throw NSError(domain: "StickContainer", code: -40, userInfo: [NSLocalizedDescriptionKey: "ペアリングファイルが未設定のため、移行を開始できません。設定の「ペアリング」から「このデバイスとペアリングする」で作成するか、ファイルを読み込んでから、もう一度お試しください。"])
                }
                _ = try await accountStore.ensureSession()
                // Preflight everything that can fail without
                // touching the certificate BEFORE revoking it:
                // tunnel, installed-app lookup, source lookup
                // and the IPA download itself (9.5.3).
                guard await waitForConnectionIfNeeded() else {
                    if cancelRequested {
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
                let (downloaded, _) = try await URLSession.shared.download(from: downloadURL)
                let localIPA = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(sourceApp.bundleIdentifier).ipa")
                try? FileManager.default.removeItem(at: localIPA)
                try FileManager.default.moveItem(at: downloaded, to: localIPA)

                statusText = "現在の証明書を確認しています…"
                do {
                    _ = try await accountStore.prepareDeveloperCertificate()
                } catch CertificatePreparationError.installCertificateOnly {
                    statusText = "インストール証明書を失効して、新しい証明書を作成しています…"
                    _ = try await accountStore.replaceInstallCertificateWithOwnCertificate()
                }
                _ = try await performAdoptionRefresh(installed: installed, sourceApp: sourceApp, forcedMethod: .appleID, accountStore: accountStore, importedStore: importedStore, preDownloadedIPA: localIPA)
                completionMessage = "移行が完了しました。StickContainerはStickStoreの証明書で署名されました。次回からは通常のリフレッシュが使えます。"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Refreshes every app this store manages, one after another.
    /// Waits up to ~90 seconds for the device connection first:
    /// when invoked from the automation shortcut, the VPN tunnel
    /// may have only just been switched on. The connection probe
    /// itself also kicks the muxer, which speeds the tunnel up.
    func refreshAll(accountStore: AccountStore, importedStore: ImportedCertificateStore, sourceStore: SourceStore? = nil) async -> (succeeded: Int, failed: Int, total: Int) {
        // StickContainer itself goes last (9.5.7): its
        // reinstall terminates this process, so anything
        // queued after it would never run. The final
        // self-install also asks for confirmation after
        // the transfer (see confirmSelfReinstall).
        let records = RefreshRegistry.records().sorted { lhs, rhs in
            let lhsIsSelf = SigningPipeline.isSelfReinstall(bundleID: lhs.bundleID)
            let rhsIsSelf = SigningPipeline.isSelfReinstall(bundleID: rhs.bundleID)
            if lhsIsSelf != rhsIsSelf { return rhsIsSelf }
            return false
        }
        guard !records.isEmpty else { return (0, 0, 0) }
        isWorking = true
        cancelRequested = false
        accountStore.resetCertificateTakeover()
        hostReinstalledInCurrentOperation = false
        progress = 0
        RefreshDiagnostics.begin("全アプリリフレッシュ")
        defer {
            isWorking = false
            RefreshDiagnostics.end()
        }

        guard await waitForConnectionIfNeeded() else {
            // The wait has already set a specific errorMessage
            // (missing pairing file, timeout, cancel).
            return (0, records.count, records.count)
        }

        var succeeded = 0
        var failed = 0
        for (index, record) in records.enumerated() {
            if cancelRequested { break }
            statusText = "リフレッシュ中（\(index + 1)/\(records.count)）：\(record.name)"
            do {
                try await performRefresh(record: record, accountStore: accountStore, importedStore: importedStore)
                succeeded += 1
            } catch {
                failed += 1
            }
            progress = Double(index + 1) / Double(records.count)
        }
        // SideStore-style takeover completion (9.6.0): if
        // signing any app above revoked the install
        // certificate and the host was not itself refreshed
        // in this run, reinstall the host with the store's
        // own certificate before reporting success.
        if accountStore.certificateTakeoverOccurred {
            do {
                try await healHostAfterCertificateTakeoverIfNeeded(accountStore: accountStore, importedStore: importedStore, sourceStore: sourceStore)
            } catch {
                if errorMessage == nil {
                    errorMessage = error.localizedDescription
                }
            }
        }
        statusText = nil
        return (succeeded, failed, records.count)
    }
}
