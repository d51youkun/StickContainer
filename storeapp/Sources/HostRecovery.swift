//
//  HostRecovery.swift
//  StickContainer integrated store
//
//  Host-driven recovery (9.5.2): reinstall the host app
//  signed with the CURRENT developer certificate, invoked
//  from the host's own settings without launching the
//  StickStore guest UI.
//
//  Why this exists: the certificate-mismatch state (host
//  profile issued for a since-revoked install certificate,
//  current certificate valid but different) breaks both
//  JIT-less signing (F_ADDFILESIGS_RETURN EPERM) and the
//  StickStore guest launch (dies seconds after showing
//  its UI). The documented recovery — refresh / migrate
//  from inside StickStore — is circular when the store
//  itself will not stay up. The install machinery
//  (SigningPipeline, DeviceLink FFI, LdidSigner) lives
//  only in this framework, so the host dlopens
//  StoreApp.framework and calls the C entry point below
//  directly, bypassing the guest launch path entirely.
//  No duplicate classes are introduced: this code exists
//  exactly once, here.
//
//  The flow reuses the stored current certificate when
//  it is still registered. When an external installer
//  revoked the stored certificate and registered only
//  its own install certificate (whose private key is
//  not on the device), preparation takes over from that
//  certificate SideStore-style (9.6.0): only after
//  tunnel/source/IPA preflight succeeds, it revokes the
//  install certificate, creates the store's own
//  certificate and reinstalls the host with it in the
//  same run. Both C entry points below now run this one
//  flow (until 9.5.9 the non-migration entry dead-ended
//  in that state). After the flow completes, the host
//  profile certificate and the JIT-less certificate are
//  the same certificate again.
//

import Combine
import Foundation

/// Progress callback for the host recovery entry point:
/// status text (UTF-8, may be nil) and fraction 0...1
/// (negative when indeterminate). Called on the main
/// thread. The string is strdup'ed; the host owns it and
/// must free() it after copying.
public typealias HostRecoveryProgressCallback = @convention(c) (UnsafePointer<CChar>?, Double) -> Void

/// Completion callback: nil on success, otherwise a
/// Japanese error message (UTF-8, strdup'ed; host frees).
/// Called once, on the main thread.
public typealias HostRecoveryCompletionCallback = @convention(c) (UnsafePointer<CChar>?) -> Void

/// Self-reinstall confirmation callback (9.5.7,
/// retired 9.6.4): the final install used to wait for
/// the host's prompt after the transfer. Like AltStore
/// / SideStore it now starts automatically and the app
/// closes on its own, so this callback is never invoked
/// anymore; the type stays because the C entry points
/// below keep their signatures.
public typealias HostRecoveryConfirmationCallback = @convention(c) () -> Void

@MainActor
enum HostRecovery {
    private static var activeCoordinator: InstallCoordinator?
    private static var cancellables: Set<AnyCancellable> = []

    static func reinstallHost(
        allowMigration: Bool,
        progress: HostRecoveryProgressCallback?,
        confirmation: HostRecoveryConfirmationCallback?,
        completion: HostRecoveryCompletionCallback?
    ) {
        guard activeCoordinator == nil else {
            completion?(strdup("復旧処理がすでに実行中です。"))
            return
        }
        let coordinator = InstallCoordinator()
        activeCoordinator = coordinator

        func report(_ text: String, _ fraction: Double = -1) {
            progress?(strdup(text), fraction)
        }
        // Forward the coordinator's published status (the
        // adoption-refresh flow reports through it) to the
        // host UI.
        coordinator.$statusText
            .compactMap { $0 }
            .sink { text in
                progress?(strdup(text), coordinator.progress)
            }
            .store(in: &cancellables)
        coordinator.$progress
            .sink { fraction in
                if let text = coordinator.statusText {
                    progress?(strdup(text), fraction)
                }
            }
            .store(in: &cancellables)
        // No self-reinstall confirmation forwarding
        // (9.6.4): the install proceeds automatically
        // after the transfer, so `confirmation` is
        // accepted for signature compatibility and
        // never called.
        _ = confirmation

        Task { @MainActor in
            defer {
                cancellables.removeAll()
                activeCoordinator = nil
            }
            RefreshDiagnostics.begin(allowMigration ? "本体移行復旧（本体設定から）" : "本体再インストール（本体設定から）")
            defer { RefreshDiagnostics.end() }
            do {
                try await run(coordinator: coordinator, allowMigration: allowMigration, report: report)
                completion?(nil)
            } catch {
                completion?(strdup(error.localizedDescription))
            }
        }
    }

    static func cancel() {
        activeCoordinator?.cancelCurrentOperation()
    }

    static func resolveSelfReinstallConfirmation(_ approved: Bool) {
        // Retired (9.6.4): nothing waits for a
        // confirmation anymore. Kept so the C entry
        // point below stays exported for the host.
        _ = approved
    }

    private static func run(
        coordinator: InstallCoordinator,
        allowMigration: Bool,
        report: (String, Double) -> Void
    ) async throws {
        let accountStore = AccountStore()
        let importedStore = ImportedCertificateStore()
        let sourceStore = SourceStore()

        guard accountStore.isSignedIn else {
            throw NSError(domain: "StickContainer", code: -50, userInfo: [NSLocalizedDescriptionKey: "Apple IDでサインインしていません。この画面でサインインしてから、もう一度お試しください。"])
        }
        guard let identity = InstallIdentity.current(),
              let hostBundleID = identity.hostBundleIdentifier else {
            throw NSError(domain: "StickContainer", code: -51, userInfo: [NSLocalizedDescriptionKey: "インストール情報を読み取れませんでした（プロファイルが見つかりません）。外部インストーラで本体を入れ直してください。"])
        }
        // The reinstall needs the device tunnel, and the
        // tunnel needs a pairing file. Check before doing
        // any signing work so the failure is immediate and
        // specific instead of a long wait.
        guard PairingStore.usablePairingFileURL() != nil else {
            throw NSError(domain: "StickContainer", code: -52, userInfo: [NSLocalizedDescriptionKey: "ペアリングファイルが見つからないため、デバイスに接続できません。StickStoreの設定「ペアリング」で作成するか、外部インストーラで本体を入れ直してください。"])
        }

        // Preflight every non-destructive step first. This
        // ordering is essential for migration: revoking the
        // install certificate before discovering that the
        // tunnel, source or IPA download is unavailable
        // would strand the host (9.5.3).
        report("デバイスへの接続を待っています…", -1)
        RefreshDiagnostics.step("デバイス接続待ち")
        coordinator.isWorking = true
        defer { coordinator.isWorking = false }
        let connected = await coordinator.waitForConnectionIfNeeded()
        guard connected else {
            throw NSError(domain: "StickContainer", code: -54, userInfo: [NSLocalizedDescriptionKey: coordinator.errorMessage ?? "デバイスに接続できませんでした。LocalDevVPNがオンになっているか確認してください。"])
        }
        guard !coordinator.isCancelRequested else {
            throw NSError(domain: "StickContainer", code: -57, userInfo: [NSLocalizedDescriptionKey: "復旧をキャンセルしました。証明書は変更していません。"])
        }

        report("最新版を確認しています…", -1)
        RefreshDiagnostics.step("ソース取得")
        await sourceStore.refresh()
        guard let sourceApp = sourceStore.sources.flatMap({ $0.apps }).first(where: {
            hostBundleID == $0.bundleIdentifier || hostBundleID.hasPrefix($0.bundleIdentifier + ".")
        }) else {
            throw NSError(domain: "StickContainer", code: -55, userInfo: [NSLocalizedDescriptionKey: "ソースにStickContainerが見つかりませんでした。ネットワーク接続を確認して、もう一度お試しください。"])
        }
        guard let version = sourceApp.latestVersion,
              let downloadURL = URL(string: version.downloadURL) else {
            throw NSError(domain: "StickContainer", code: -58, userInfo: [NSLocalizedDescriptionKey: "最新版のダウンロードURLがありません。時間をおいてもう一度お試しください。"])
        }

        // No installed-apps lookup here (9.5.4): the host's
        // on-device bundle ID is already known from its
        // embedded profile, and that is all the adoption
        // refresh needs. Querying installation_proxy for
        // the full app list was one more heavy FFI call in
        // the host process for no information gain.
        RefreshDiagnostics.step("本体アプリを確認")
        let installed = DeviceLink.InstalledAppInfo(
            bundleID: hostBundleID,
            name: "StickContainer",
            version: "",
            isDeveloperApp: true,
            isUserApp: true
        )

        report("最新版をダウンロードしています…", -1)
        RefreshDiagnostics.step("最新版をダウンロード")
        let (downloaded, _) = try await URLSession.shared.download(from: downloadURL)
        let localIPA = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(sourceApp.bundleIdentifier).ipa")
        try? FileManager.default.removeItem(at: localIPA)
        try FileManager.default.moveItem(at: downloaded, to: localIPA)
        guard !coordinator.isCancelRequested else {
            throw NSError(domain: "StickContainer", code: -57, userInfo: [NSLocalizedDescriptionKey: "復旧をキャンセルしました。証明書は変更していません。"])
        }

        // Reuse the current certificate when it is still
        // registered. The 9.5.2 dead end was the opposite
        // state: an external installer had revoked the
        // stored certificate and registered only its own
        // install certificate, so preparation threw
        // installCertificateOnly and the button could only
        // tell the user to use StickStore/external tools.
        //
        // SideStore-style unification (9.6.0): this flow
        // reinstalls the host with the prepared certificate
        // in the same run, so preparation may take over
        // from the install certificate — revoke it, create
        // the store's own, continue — regardless of which
        // recovery button started the flow. The former
        // distinction (現在の証明書で入れ直す dead-ending at
        // -53 unless 移行して復旧 was used) is gone;
        // `allowMigration` remains only because the two C
        // entry points below pass it.
        report("現在の証明書を確認しています…", -1)
        RefreshDiagnostics.step("現在の証明書を確認")
        _ = try await accountStore.prepareDeveloperCertificate(allowInstallCertificateTakeover: true)
        let migrationCompleted = accountStore.certificateTakeoverOccurred
        if migrationCompleted {
            report("インストール証明書を失効して、新しい証明書を作成しました", -1)
            RefreshDiagnostics.step("証明書を移行")
            accountStore.resetCertificateTakeover()
        }

        RefreshDiagnostics.step("本体の入れ直し（署名・インストール）")
        do {
            let result = try await coordinator.performAdoptionRefresh(
                installed: installed,
                sourceApp: sourceApp,
                forcedMethod: .appleID,
                accountStore: accountStore,
                importedStore: importedStore,
                preDownloadedIPA: localIPA
            )
            if result.finalBundleID != hostBundleID {
                throw NSError(domain: "StickContainer", code: -56, userInfo: [NSLocalizedDescriptionKey: "本体は現在のアカウント用ID（\(result.finalBundleID)）で別コピーとしてインストールされました。元の本体はそのまま残っています。インストール時と同じApple IDに切り替えて、もう一度お試しください。"])
            }
        } catch {
            if migrationCompleted {
                throw NSError(domain: "StickContainer", code: -59, userInfo: [NSLocalizedDescriptionKey: "新しい証明書は作成できましたが、本体の入れ直しが完了していません（\(error.localizedDescription)）。LocalDevVPNとペアリングを確認して、「現在の証明書で本体を入れ直す」をもう一度実行してください。"])
            }
            throw error
        }
        report("完了しました", 1)
    }
}

/// C entry point the host calls after dlopen'ing
/// StoreApp.framework. See the file header for why.
@_cdecl("StickStoreReinstallHostWithCurrentCertificate")
public func stickStoreReinstallHostWithCurrentCertificate(
    _ progress: HostRecoveryProgressCallback?,
    _ confirmation: HostRecoveryConfirmationCallback?,
    _ completion: HostRecoveryCompletionCallback?
) {
    Task { @MainActor in
        HostRecovery.reinstallHost(allowMigration: false, progress: progress, confirmation: confirmation, completion: completion)
    }
}

/// Migration entry point (9.5.3): originally the only
/// route allowed to revoke the install certificate and
/// create the store's own. Since the 9.6.0 unification
/// both entry points run the same flow (the reinstall
/// itself is what makes the takeover safe); this one is
/// kept because the host UI's migration button calls it,
/// after its destructive confirmation.
@_cdecl("StickStoreMigrateHostToOwnCertificate")
public func stickStoreMigrateHostToOwnCertificate(
    _ progress: HostRecoveryProgressCallback?,
    _ confirmation: HostRecoveryConfirmationCallback?,
    _ completion: HostRecoveryCompletionCallback?
) {
    Task { @MainActor in
        HostRecovery.reinstallHost(allowMigration: true, progress: progress, confirmation: confirmation, completion: completion)
    }
}

/// Former self-reinstall confirmation answer (9.5.7).
/// Since 9.6.4 the install starts automatically after
/// the transfer (AltStore / SideStore style), so this
/// is a no-op; the symbol stays exported because the
/// host resolves it by name.
@_cdecl("StickStoreResolveSelfReinstallConfirmation")
public func stickStoreResolveSelfReinstallConfirmation(_ approved: Int32) {
    Task { @MainActor in
        HostRecovery.resolveSelfReinstallConfirmation(approved != 0)
    }
}

/// Best-effort cancellation of a running host recovery
/// (waits and checkpoints stop early; a step already
/// inside the device library finishes on its own).
@_cdecl("StickStoreCancelHostRecovery")
public func stickStoreCancelHostRecovery() {
    Task { @MainActor in
        HostRecovery.cancel()
    }
}
