//
//  AltContainerStoreApp.swift
//  StickContainer integrated store (rebuild 8.2.0)
//
//  One built-in app that covers both roles the rebuild requires:
//  the store (Apple ID / certificate-import signing, AltStore-format
//  sources, install & refresh) and JIT enablement — StikStore-style,
//  built from AltStore's AltSign and StikDebug's idevice library.
//  UI is Japanese throughout, blue by default.
//

import SwiftUI

@main
struct AltContainerStoreApp: App {
    init() {
        // In-app crash record (9.6.3): earliest Swift point
        // of the store — install handlers and mark the
        // launch start (normally already done by the C
        // constructor at image load; idempotent).
        CrashRecorder.bootstrap()
    }

    @StateObject private var accountStore = AccountStore()
    @StateObject private var sourceStore = SourceStore()
    @StateObject private var importedStore = ImportedCertificateStore()
    @StateObject private var coordinator = InstallCoordinator()
    @State private var verificationCode = ""
    @State private var hasFinishedInitialLaunchWork = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(accountStore)
                .environmentObject(sourceStore)
                .environmentObject(importedStore)
                .environmentObject(coordinator)
                .tint(SettingsStore.accentColor)
                .task {
                    // In-app crash record (9.6.3): the root
                    // view is on screen — the launch reached
                    // UI display.
                    CrashRecorder.markLaunchCompleted()
                    // Safe mode (9.5.2): the previous launch
                    // died mid-sequence (on device: UI shown,
                    // dead 1-2 seconds later as the delayed
                    // work started, every launch). Run NO
                    // automatic deferred work; MyApps shows a
                    // banner offering each step manually, so
                    // the store stays up and the killing step
                    // can be identified instead of looping.
                    if LaunchDiagnostics.isSafeModeLaunch {
                        LaunchDiagnostics.step("セーフモードのため自動処理を停止")
                        return
                    }
                    // Safe launch (9.5.1): let the first screen
                    // render before inbox handling or certificate
                    // preparation. If the guest is being killed
                    // by code-signature validation, no Swift code
                    // can help; if it is dying in launch work,
                    // the UI and breadcrumb now survive long
                    // enough to name the step.
                    let delay = LaunchDiagnostics.initialDelayRemaining(minimum: 1.5)
                    if delay > 0 {
                        LaunchDiagnostics.step("初回画面表示待ち")
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                    }
                    LaunchDiagnostics.step("起動タスク開始")
                    await StoreInboxRunner.run(coordinator: coordinator, accountStore: accountStore, importedStore: importedStore)
                    // Accounts restored from a previous launch may
                    // not have a signing certificate stored yet
                    // (it is created at sign-in time since 9.1.0);
                    // make sure one exists so the host can import
                    // it and the export in Settings works. Only
                    // when signed in: signed-out launches have no
                    // certificate to prepare and should not touch
                    // the network or keychain repair paths.
                    if accountStore.isSignedIn {
                        LaunchDiagnostics.step("証明書ensure")
                        await accountStore.ensureSigningCertificate()
                    }
                    hasFinishedInitialLaunchWork = true
                    LaunchDiagnostics.end()
                }
                .onChange(of: scenePhase) { phase in
                    // The initial .active transition must not
                    // bypass the safe-launch delay above.
                    if phase == .active, hasFinishedInitialLaunchWork {
                        Task {
                            await StoreInboxRunner.run(coordinator: coordinator, accountStore: accountStore, importedStore: importedStore)
                        }
                    }
                }
                .alert("確認コード", isPresented: $accountStore.isVerificationCodeNeeded) {
                    TextField("6桁のコード", text: $verificationCode)
                        .keyboardType(.numberPad)
                    Button("送信") {
                        accountStore.submitVerificationCode(verificationCode.isEmpty ? nil : verificationCode)
                        verificationCode = ""
                    }
                    Button("キャンセル", role: .cancel) {
                        accountStore.submitVerificationCode(nil)
                        verificationCode = ""
                    }
                } message: {
                    Text("Apple IDの2ファクタ認証コードを入力してください。信頼済みデバイスに届きます。")
                }
                .alert("エラー", isPresented: Binding(
                    get: { coordinator.errorMessage != nil },
                    set: { if !$0 { coordinator.errorMessage = nil } }
                )) {
                    Button("OK") { coordinator.errorMessage = nil }
                } message: {
                    Text(coordinator.errorMessage ?? "")
                }
                .alert("完了", isPresented: Binding(
                    get: { coordinator.completionMessage != nil },
                    set: { if !$0 { coordinator.completionMessage = nil } }
                )) {
                    Button("OK") { coordinator.completionMessage = nil }
                } message: {
                    Text(coordinator.completionMessage ?? "")
                }
                .overlay {
                    if coordinator.isWorking {
                        ZStack {
                            Color.black.opacity(0.25).ignoresSafeArea()
                            VStack(spacing: 12) {
                                if coordinator.selfReinstallConfirmationRequested {
                                    // Self-reinstall prompt (9.5.7):
                                    // transfer is done; the final
                                    // install closes this app, so
                                    // it starts only on approval.
                                    Text("アプリを終了してインストールしますか？")
                                        .font(.headline)
                                        .multilineTextAlignment(.center)
                                    Text("転送が完了しました。インストールを開始すると、StickContainerは自動的に終了します。終了後、もう一度開いてください。")
                                        .font(.subheadline)
                                        .multilineTextAlignment(.center)
                                    Button("インストールして終了") {
                                        coordinator.resolveSelfReinstallConfirmation(true)
                                    }
                                    .font(.body.weight(.semibold))
                                    .buttonStyle(.borderedProminent)
                                    Button("キャンセル", role: .cancel) {
                                        coordinator.resolveSelfReinstallConfirmation(false)
                                    }
                                    .font(.subheadline)
                                } else {
                                    ProgressView()
                                        .scaleEffect(1.3)
                                    Text(coordinator.statusText ?? "処理中…")
                                        .font(.subheadline)
                                        .multilineTextAlignment(.center)
                                    if coordinator.progress > 0 {
                                        ProgressView(value: coordinator.progress)
                                            .frame(width: 200)
                                    }
                                    Button("キャンセル") {
                                        coordinator.cancelCurrentOperation()
                                    }
                                    .font(.subheadline)
                                }
                            }
                            .padding(24)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        }
                    }
                }
        }
    }
}
