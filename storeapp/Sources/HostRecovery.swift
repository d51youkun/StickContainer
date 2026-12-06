//
//  HostRecovery.swift
//  StickContainer integrated store
//
//  Host-driven recovery: reinstall the host app signed
//  with the store's own certificate, invoked from the
//  host's own settings without launching the StickStore
//  guest UI. The install machinery lives only in this
//  framework, so the host dlopens StoreApp.framework and
//  calls the C entry points below directly.
//
//  Rebuilt in 9.7.0: this used to drive an
//  InstallCoordinator through Combine-forwarded status
//  with its own certificate-preparation ceremony. Now it
//  is preflight (signed in, pairing, tunnel, source, IPA
//  download — all before anything destructive) followed
//  by one call into AppInstaller's install flow, the same
//  flow every other install/refresh uses. Certificate
//  preparation — including taking over from an external
//  installer's certificate when that is all the team has
//  — is a step of that flow, so the former two entry
//  points ("current certificate" vs "migration") are the
//  same operation and both run it.
//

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

/// Self-reinstall confirmation callback (retired in
/// 9.6.4): the final install starts automatically after
/// the transfer (AltStore / SideStore style) and the app
/// closes on its own, so this callback is never invoked;
/// the type stays because the C entry points below keep
/// their signatures.
public typealias HostRecoveryConfirmationCallback = @convention(c) () -> Void

@MainActor
enum HostRecovery {
    private static var isRunning = false
    private static var cancellation: CancellationToken?

    static func reinstallHost(
        progress: HostRecoveryProgressCallback?,
        confirmation: HostRecoveryConfirmationCallback?,
        completion: HostRecoveryCompletionCallback?
    ) {
        // Accepted for signature compatibility; never
        // called (no confirmation step anymore).
        _ = confirmation
        guard !isRunning else {
            completion?(strdup("復旧処理がすでに実行中です。"))
            return
        }
        isRunning = true
        let token = CancellationToken()
        cancellation = token

        func report(_ text: String, _ fraction: Double = -1) {
            progress?(strdup(text), fraction)
        }

        Task { @MainActor in
            defer {
                isRunning = false
                cancellation = nil
            }
            RefreshDiagnostics.begin("本体復旧（本体設定から）")
            defer { RefreshDiagnostics.end() }
            do {
                try await run(token: token, report: report)
                completion?(nil)
            } catch {
                completion?(strdup(error.localizedDescription))
            }
        }
    }

    static func cancel() {
        cancellation?.cancel()
    }

    static func resolveSelfReinstallConfirmation(_ approved: Bool) {
        // Retired (9.6.4): nothing waits for a confirmation
        // anymore. Kept so the C entry point below stays
        // exported for the host.
        _ = approved
    }

    private static func run(
        token: CancellationToken,
        report: @escaping (String, Double) -> Void
    ) async throws {
        let accountStore = AccountStore()
        let importedStore = ImportedCertificateStore()
        let sourceStore = SourceStore()
        let installer = AppInstaller()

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

        // Preflight every non-destructive step first:
        // discovering a failure only after the install
        // certificate is gone would strand the host.
        report("デバイスへの接続を待っています…", -1)
        RefreshDiagnostics.step("デバイス接続待ち")
        if let reason = await AppInstaller.waitForConnection(token: token) {
            throw NSError(domain: "StickContainer", code: -54, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        guard !token.isCancelled else {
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

        // No installed-apps lookup: the host's on-device
        // bundle ID is already known from its embedded
        // profile, and that is all the install needs.
        RefreshDiagnostics.step("本体アプリを確認")
        report("最新版をダウンロードしています…", -1)
        RefreshDiagnostics.step("最新版をダウンロード")
        let localIPA = try await InstallCoordinator.downloadIPA(from: downloadURL, fileName: "\(sourceApp.bundleIdentifier).ipa")
        guard !token.isCancelled else {
            throw NSError(domain: "StickContainer", code: -57, userInfo: [NSLocalizedDescriptionKey: "復旧をキャンセルしました。証明書は変更していません。"])
        }

        // The install itself. Certificate preparation —
        // reusing the current certificate, or taking over
        // from the install certificate (revoke it, create
        // the store's own) when preparation requires it —
        // happens inside the flow, and the host is
        // reinstalled with the prepared certificate in the
        // same run, so the handover completes atomically.
        RefreshDiagnostics.step("本体の入れ直し（署名・インストール）")
        let finalBundleID = try await installer.install(
            ipaURL: localIPA,
            targetBundleID: hostBundleID,
            method: .appleID,
            accountStore: accountStore,
            importedStore: importedStore,
            progress: { text, fraction in
                // The engine reports from arbitrary
                // threads; the host's callback contract is
                // main-thread delivery.
                Task { @MainActor in
                    report(text, fraction)
                }
            }
        )
        guard finalBundleID == hostBundleID else {
            throw NSError(domain: "StickContainer", code: -56, userInfo: [NSLocalizedDescriptionKey: "本体は現在のアカウント用ID（\(finalBundleID)）で別コピーとしてインストールされました。元の本体はそのまま残っています。インストール時と同じApple IDに切り替えて、もう一度お試しください。"])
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
        HostRecovery.reinstallHost(progress: progress, confirmation: confirmation, completion: completion)
    }
}

/// Migration entry point: since the install flow itself
/// prepares the certificate (including takeover), this
/// runs the same operation as the entry point above; it
/// is kept because the host UI's migration button calls
/// it, after its destructive confirmation.
@_cdecl("StickStoreMigrateHostToOwnCertificate")
public func stickStoreMigrateHostToOwnCertificate(
    _ progress: HostRecoveryProgressCallback?,
    _ confirmation: HostRecoveryConfirmationCallback?,
    _ completion: HostRecoveryCompletionCallback?
) {
    Task { @MainActor in
        HostRecovery.reinstallHost(progress: progress, confirmation: confirmation, completion: completion)
    }
}

/// Former self-reinstall confirmation answer. Since
/// 9.6.4 the install starts automatically after the
/// transfer (AltStore / SideStore style), so this is a
/// no-op; the symbol stays exported because the host
/// resolves it by name.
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
