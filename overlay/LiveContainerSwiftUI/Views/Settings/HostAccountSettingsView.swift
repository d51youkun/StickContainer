//
//  HostAccountSettingsView.swift
//  StickContainer host (overlay)
//
//  Apple ID sign-in on the host itself (9.4.0): signing in here
//  prepares the developer certificate and installs it as the
//  host's JIT-less certificate, without opening StickStore
//  first. The account state is shared with StickStore through
//  SharedAccountStorage (the store's home is inside this app's
//  container), so an account signed in or switched on either
//  side is reflected on the other. The existing "import
//  certificate from StickStore" route in Settings is kept as
//  well; this screen is an additional way to obtain the
//  certificate, not a replacement.
//
//  AccountStore / AnisetteClient / Keychain / CertMirror /
//  InstallIdentity / SharedAccountStorage are compiled into
//  both the host framework and the store app from the same
//  sources (the build scripts copy them in).
//

import SwiftUI
import UIKit

extension View {
    /// `scrollContentBackground` needs iOS 16, but the host
    /// still deploys to iOS 15. On iOS 16+ this hides the
    /// form's own (translucent glass) scroll background so
    /// the opaque grouped background behind the rows is what
    /// shows; on iOS 15 it is a no-op. Used by the overlay
    /// settings screens and by the patched upstream
    /// LCSettingsView / LCJITLessDiagnoseView (same module).
    @ViewBuilder
    func stikHiddenScrollBackground() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self
        }
    }
}

struct HostAccountSettingsView: View {
    @StateObject private var accountStore = AccountStore()
    @ObservedObject private var recovery = HostRecoveryState.shared

    @State private var appleID = ""
    @State private var password = ""
    @State private var verificationCode = ""
    @State private var isWorking = false
    @State private var switchingAppleID: String?
    @State private var message: String?
    @State private var errorMessage: String?
    @State private var accountToRemove: SavedAccountSummary?
    @State private var certificateInstalled = LCSharedUtils.certificatePassword() != nil
    /// Set while the 「新しい証明書を作成」 confirmation is
    /// showing: what creating a new certificate would have
    /// to revoke first.
    @State private var newCertificateRequirement: AccountStore.NewCertificateRevocationRequirement?
    @State private var showRecoveryConfirm = false
    @State private var showMigrationRecoveryConfirm = false
    @State private var exportItems: [URL] = []
    @State private var showExportSheet = false
    @State private var isExporting = false

    var body: some View {
        // Standard List (9.5.6) instead of Form: the
        // accumulated Form customizations (padding,
        // transaction animation kill, container
        // backgrounds) coincided with doubled/ghosted
        // row text during navigation transitions on
        // iOS 27. insetGrouped List is the standard
        // settings presentation; opaque section row
        // backgrounds and the hidden scroll background
        // stay, the animation-killing transaction goes.
        List {
            // 9.5.5: opaque grouped row background per
            // Section. Until 9.5.4 listRowBackground was
            // applied to the Form container, where it does
            // not reach the rows; the translucent Liquid
            // Glass rows kept showing the previous scroll
            // position / previous screen through them as
            // doubled text on iOS 27.
            currentAccountSection
                .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
            recoverySection
                .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
            savedAccountsSection
                .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
            addAccountSection
                .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
        }
        // Text-overlap mitigation (9.5.2/9.5.4/9.5.5):
        // padding a Form insets its scroll view and
        // produced ghosted / doubled row text while
        // scrolling on iPad; the grouped form's own insets
        // are correct. Killing implicit animations stops
        // row insertion/removal and label swaps (spinner
        // <-> text) from crossfading into doubled text on
        // state changes. Hiding the scroll content
        // background plus the opaque background stops the
        // previous screen showing through the form during
        // navigation transitions.
        .listStyle(.insetGrouped)
        .stikHiddenScrollBackground()
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Apple ID")
        .task {
            accountStore.reloadSharedState()
            // If the shared account already has a certificate
            // (e.g. prepared in StickStore), reflect it into the
            // host without a network round trip.
            if accountStore.isSignedIn, accountStore.hasDeveloperCertificate {
                applyExistingCertificate()
            }
        }
        .sheet(isPresented: $showExportSheet) {
            ActivityView(items: exportItems)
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
    }

    @ViewBuilder
    private var currentAccountSection: some View {
        Section {
            if accountStore.isSignedIn {
                HStack {
                    Text("Apple ID")
                    Spacer()
                    Text(accountStore.appleID ?? "")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let team = accountStore.team {
                    HStack {
                        Text("チーム")
                        Spacer()
                        Text("\(team.name)（\(team.identifier)）")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                HStack {
                    Text("JITなしモード用証明書")
                    Spacer()
                    Text(certificateInstalled ? "設定済み" : "未設定")
                        .foregroundStyle(certificateInstalled ? .green : .orange)
                }
                if jitLessCertificateMatchesInstallProfile == false {
                    Text("本体のプロファイル証明書とJITなしモード用証明書が一致していません。この状態ではJITなし診断やStickStore起動が失敗することがあります。下の「復旧」から現在の証明書で本体を入れ直してください。現在の証明書が使えない場合は「移行して復旧」で作り直しから入れ直しまで一括で行えます。")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                } else if accountStore.certificateBlockedByInstallCertificate {
                    Text("インストールに使われた証明書が登録済みのため、通常の証明書再作成では失効できません。下の「復旧」にある「移行して復旧」から、証明書を作り直して本体を入れ直すまで一括で行ってください。")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                } else if let certificateError = accountStore.certificateError {
                    Text(certificateError)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                }
                Button {
                    prepareAndInstallCertificate()
                } label: {
                    if isWorking {
                        ProgressView()
                            .frame(maxWidth: .infinity, minHeight: 28)
                    } else {
                        Text("証明書を用意して本体に設定")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isWorking)
                Button {
                    confirmCreateNewCertificate()
                } label: {
                    if isWorking {
                        ProgressView()
                    } else {
                        HStack {
                            Text("既存を失効して新しい証明書を作成")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.red)
                            Spacer()
                        }
                    }
                }
                .disabled(isWorking)
                Button("サインアウト", role: .destructive) {
                    accountStore.signOut()
                }
                .font(.body.weight(.semibold))
            } else {
                Text("サインインしていません。下からサインインすると、JITなしモード用証明書をこの画面で用意できます。")
                    .foregroundStyle(.secondary)
            }
            certificateDiagnosticRows
            if let message {
                Text(message)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
            }
        } header: {
            Text("現在のアカウント")
        } footer: {
            Text("アカウントはStickStoreと共有されます。どちらでログイン・切り替えしても、もう片方に反映されます。StickStoreからの証明書インポートも従来どおり使えます。")
                .font(.subheadline)
        }
            .alert(
                "新しい証明書を作成しますか？",
                isPresented: Binding(
                    get: { newCertificateRequirement != nil },
                    set: { if !$0 { newCertificateRequirement = nil } }
                )
            ) {
                Button("失効して新しい証明書を作成", role: .destructive) {
                    newCertificateRequirement = nil
                    createNewCertificate()
                }
                Button("キャンセル", role: .cancel) { newCertificateRequirement = nil }
            } message: {
                Text(newCertificateConfirmationMessage)
            }
    }

    /// Recovery that does not depend on StickStore staying
    /// up (9.5.2). In the certificate-mismatch state the
    /// store guest dies seconds after opening, so the
    /// store-side refresh/migration route is unreachable;
    /// these actions run from the host instead.
    @ViewBuilder
    private var recoverySection: some View {
        Section {
            HStack {
                Text("StickStore前回起動")
                Spacer()
                Text(storeLaunchStateText)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(storeLaunchStateColor)
                    .multilineTextAlignment(.trailing)
            }
            HStack {
                Text("クラッシュ記録")
                Spacer()
                Text(CrashRecorder.latestEventSummary)
                    .font(.body.weight(.semibold))
                    .multilineTextAlignment(.trailing)
            }
            if let crashHeadline = CrashRecorder.crashHeadline {
                Text(crashHeadline)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
            }
            switch RecoveryDiagnosticsLog.previousRunState() {
            case .interrupted(let interruptedStep):
                Text("前回の復旧／リフレッシュは「\(interruptedStep)」の途中でアプリが終了しました。もう一度実行してください。繰り返す場合は、この文言をそのまま報告してください。")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
            case .expectedSelfTermination:
                if jitLessCertificateMatchesInstallProfile != true {
                    Text("前回はStickContainer自身の再インストール中に終了しました。これは上書きインストールに伴う正常な終了です。証明書が「一致」になっているか確認してください。")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.green)
                }
            case nil:
                EmptyView()
            }
            if jitLessCertificateMatchesInstallProfile == false {
                Text("証明書が不一致の状態です。まず「現在の証明書で本体を入れ直す」を試してください。登録済みなのがインストール証明書だけで現在の証明書が使えない場合は、「移行して復旧」で証明書の作り直しから入れ直しまで一括で行えます。")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
            }
            Button {
                showRecoveryConfirm = true
            } label: {
                if recovery.isWorking {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(recovery.statusText ?? "処理中…")
                            .font(.body.weight(.semibold))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, minHeight: 28)
                } else {
                    Text("現在の証明書で本体を入れ直す")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 28)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(recovery.isWorking || isWorking || !accountStore.isSignedIn)
            Button {
                showMigrationRecoveryConfirm = true
            } label: {
                Text("移行して復旧（証明書を作り直して本体を入れ直す）")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(recovery.isWorking || isWorking || !accountStore.isSignedIn)
            if recovery.isWorking {
                if recovery.fraction >= 0 {
                    ProgressView(value: recovery.fraction)
                }
                Button("キャンセル", role: .destructive) {
                    HostRecoveryRunner.cancel()
                }
                .font(.body.weight(.semibold))
            }
            Button {
                exportCertificateAndProfile()
            } label: {
                if isExporting {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 28)
                } else {
                    Text("証明書とプロファイルを書き出す")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 28)
                }
            }
            .disabled(isExporting || recovery.isWorking)
            Button {
                shareDiagnostics()
            } label: {
                Text("診断ログを共有")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(recovery.isWorking)
            if let recoveryMessage = recovery.message {
                Text(recoveryMessage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)
            }
            if let recoveryError = recovery.errorMessage {
                Text(recoveryError)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
            }
        } header: {
            Text("復旧（StickStoreが開けないとき）")
        } footer: {
            Text("「現在の証明書で本体を入れ直す」は、最新版をダウンロードして現在の証明書で署名し、本体に上書きインストールします。証明書の失効・再作成はしません。「移行して復旧」は、現在の証明書が使えずインストール証明書だけが登録済みの場合用で、接続・最新版の取得を確認してからインストール証明書を失効し、新しい証明書の作成と本体の入れ直しまで一括で行います。どちらもデータは引き継がれ、LocalDevVPNとペアリングが必要です。書き出しは外部インストーラ（E-Sign等）用です。")
                .font(.subheadline)
        }
            .alert("現在の証明書で本体を入れ直しますか？", isPresented: $showRecoveryConfirm) {
                Button("入れ直す") {
                    HostRecoveryRunner.start()
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("最新版のStickContainerをダウンロードし、現在の証明書で署名して本体に上書きインストールします。証明書の失効・再作成はしません。アプリのデータは引き継がれます。\n\nLocalDevVPNをオンにしてください。転送が完了すると確認が表示され、インストールを開始するとこのアプリは自動的に終了します。終了後、もう一度開いてください。")
            }
            .alert("移行して復旧しますか？", isPresented: $showMigrationRecoveryConfirm) {
                Button("失効して作り直し、本体を入れ直す", role: .destructive) {
                    HostRecoveryRunner.start(allowMigration: true)
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("現在の証明書が使える場合は、そのまま本体を入れ直します。登録済みなのがインストール証明書だけの場合は、接続と最新版のダウンロードを確認してから、その証明書を失効して新しい証明書を作成し、本体を新しい証明書で入れ直します。\n\n失効した証明書で署名した他のアプリは起動できなくなります。アプリのデータは引き継がれます。LocalDevVPNをオンにしてください。転送が完了すると確認が表示され、インストールを開始するとこのアプリは自動的に終了します。終了後、もう一度開いてください。")
            }
            .alert("アプリを終了してインストールしますか？", isPresented: $recovery.selfReinstallConfirmationRequested) {
                Button("インストールして終了") {
                    HostRecoveryRunner.resolveSelfReinstallConfirmation(true)
                }
                Button("キャンセル", role: .cancel) {
                    HostRecoveryRunner.resolveSelfReinstallConfirmation(false)
                }
            } message: {
                Text("転送が完了しました。インストールを開始すると、StickContainerは自動的に終了します。終了後、もう一度開いてください。")
            }
    }

    private var previousRunStateText: String {
        switch RecoveryDiagnosticsLog.previousRunState() {
        case .interrupted(let step):
            return step
        case .expectedSelfTermination:
            return "自己再インストールによる正常終了"
        case nil:
            return "なし（完了または記録なし）"
        }
    }

    private var storeLaunchStateText: String {
        switch LaunchDiagnostics.previousLaunchState() {
        case .unknown:
            return "記録なし"
        case .completed:
            return "正常に起動完了"
        case .interrupted(let step):
            return "「\(step)」で終了"
        }
    }

    private var storeLaunchStateColor: Color {
        switch LaunchDiagnostics.previousLaunchState() {
        case .unknown:
            return .secondary
        case .completed:
            return .green
        case .interrupted:
            return .red
        }
    }

    /// Shares the diagnostic logs (9.5.6): the idevice
    /// FFI log, the recovery/refresh breadcrumb log
    /// (in-flight/interrupted and last completed), the
    /// store launch breadcrumb log, and a short summary.
    /// No credentials, pairing data or certificate
    /// material are included. This is the material
    /// needed to tell exactly which call a recovery
    /// died in when the step name alone is not enough.
    private func shareDiagnostics() {
        let library = SharedAccountStorage.storeHome
            .appendingPathComponent("Library", isDirectory: true)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StickContainerDiagnostics", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for name in ["idevice_log.txt", "RefreshDiagnostics.log", "RefreshDiagnostics-last.log", "LaunchDiagnostics.log", "CrashRecord.txt"] {
            let source = library.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let dest = dir.appendingPathComponent(name)
            if (try? FileManager.default.copyItem(at: source, to: dest)) != nil {
                urls.append(dest)
            }
        }
        let identity = accountStore.installIdentity
        let summary = """
        StickContainer 診断ログ
        本体プロファイル証明書シリアル: \(identity?.certificateSerials.joined(separator: ", ") ?? "不明")
        JITなし証明書シリアル: \(jitLessCertificateSerial ?? "未設定")
        証明書の一致: \(jitLessCertificateMatchesInstallProfile == true ? "一致" : (jitLessCertificateMatchesInstallProfile == false ? "不一致" : "確認できません"))
        StickStore前回起動: \(storeLaunchStateText)
        前回の復旧／リフレッシュ終了ステップ: \(previousRunStateText)
        クラッシュ記録の最終イベント: \(CrashRecorder.latestEventSummary)
        同梱ファイル: \(urls.map { $0.lastPathComponent }.joined(separator: ", "))
        """
        let summaryURL = dir.appendingPathComponent("概要.txt")
        if (try? Data(summary.utf8).write(to: summaryURL, options: .atomic)) != nil {
            urls.insert(summaryURL, at: 0)
        }
        guard !urls.isEmpty else {
            errorMessage = "共有できる診断ログがありませんでした。"
            return
        }
        exportItems = urls
        showExportSheet = true
    }

    /// Exports the current developer certificate (.p12,
    /// empty password) plus a provisioning profile for the
    /// host bundle ID, for external installers. The profile
    /// is fetched fresh from Apple when signed in (the
    /// embedded one was issued for the revoked install
    /// certificate in the mismatch state and would not pair
    /// with the current .p12); the embedded profile is the
    /// fallback, with the mismatch spelled out in the
    /// accompanying note.
    private func exportCertificateAndProfile() {
        isExporting = true
        message = nil
        errorMessage = nil
        Task {
            defer { isExporting = false }
            guard let p12 = CertMirror.developerP12() else {
                errorMessage = "書き出せる証明書がありません。先に「証明書を用意して本体に設定」で用意してください。"
                return
            }
            var profileData: Data?
            var profileNote = "プロファイルはAppleから取得した最新版です（現在の証明書用）。"
            if accountStore.isSignedIn {
                profileData = try? await accountStore.fetchHostProvisioningProfileData()
            }
            if profileData == nil {
                profileData = InstallIdentity.embeddedProfileData()
                profileNote = "プロファイルは本体に埋め込まれていたものです。証明書不一致の状態では、失効したインストール証明書用のため現在の.p12とは組み合わせられません。外部インストーラ側で同じチームのプロファイルを生成するか、Apple IDサインインで入れ直してください。"
            }
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("StickContainerCertificateExport", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var urls: [URL] = []
            let p12URL = dir.appendingPathComponent("StickContainerCertificate.p12")
            if (try? p12.write(to: p12URL, options: .atomic)) != nil {
                urls.append(p12URL)
            }
            if let profileData {
                let profileURL = dir.appendingPathComponent("StickContainer.mobileprovision")
                if (try? profileData.write(to: profileURL, options: .atomic)) != nil {
                    urls.append(profileURL)
                }
            }
            let identity = accountStore.installIdentity
            let note = """
            StickContainer 証明書書き出し

            現在の証明書シリアル: \(CertMirror.developerSerial() ?? "不明")
            本体プロファイル証明書シリアル: \(identity?.certificateSerials.joined(separator: ", ") ?? "不明")
            証明書の一致: \(jitLessCertificateMatchesInstallProfile == true ? "一致" : (jitLessCertificateMatchesInstallProfile == false ? "不一致" : "確認できません"))
            .p12のパスワード: なし（空）

            \(profileNote)
            """
            let noteURL = dir.appendingPathComponent("説明.txt")
            if (try? Data(note.utf8).write(to: noteURL, options: .atomic)) != nil {
                urls.append(noteURL)
            }
            guard !urls.isEmpty else {
                errorMessage = "書き出しに失敗しました。"
                return
            }
            exportItems = urls
            showExportSheet = true
        }
    }

    @ViewBuilder
    private var savedAccountsSection: some View {
        if !accountStore.savedAccountSummaries.isEmpty {
            Section {
                ForEach(accountStore.savedAccountSummaries) { summary in
                    HStack(spacing: 12) {
                        Image(systemName: summary.isActive ? "checkmark.circle.fill" : "person.crop.circle")
                            .foregroundStyle(summary.isActive ? .green : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(summary.appleID)
                                .lineLimit(1)
                            Text(teamDescription(summary))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if summary.isActive {
                            Text("使用中")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.green)
                        } else if switchingAppleID == summary.appleID {
                            ProgressView()
                        } else {
                            Button("切り替え") {
                                switchAccount(summary)
                            }
                            .font(.body.weight(.semibold))
                            .buttonStyle(.bordered)
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            accountToRemove = summary
                        } label: {
                            Label("削除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("保存済みアカウント")
            }
                    .alert(
                        "保存済みアカウントを削除しますか？",
                        isPresented: Binding(
                            get: { accountToRemove != nil },
                            set: { if !$0 { accountToRemove = nil } }
                        )
                    ) {
                        Button("削除する", role: .destructive) {
                            if let accountToRemove {
                                accountStore.removeSavedAccount(appleID: accountToRemove.appleID)
                            }
                            accountToRemove = nil
                        }
                        Button("キャンセル", role: .cancel) { accountToRemove = nil }
                    } message: {
                        Text("\(accountToRemove?.appleID ?? "") の資格情報・セッション・証明書をこの端末から削除します。")
                    }
        }
    }

    @ViewBuilder
    private var addAccountSection: some View {
        Section {
            TextField("Apple ID（メールアドレス）", text: $appleID)
                .keyboardType(.emailAddress)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            SecureField("パスワード", text: $password)
            Button {
                signIn()
            } label: {
                if isWorking {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 28)
                } else {
                    Text("サインインして証明書を用意")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 28)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(appleID.isEmpty || password.isEmpty || isWorking)
        } header: {
            Text("アカウントを追加")
        } footer: {
            Text("ログインはAltStore方式です（リモートanisetteサーバー経由でGSA認証、2FA対応）。資格情報はこの端末内にのみ保存され、StickStoreと共有されます。")
                .font(.subheadline)
        }
    }

    /// Serial of the certificate currently installed as the
    /// host's JIT-less certificate, parsed from the same
    /// app-group defaults the signer reads.
    private var jitLessCertificateSerial: String? {
        guard let data = LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData") else {
            return nil
        }
        let password = LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword") ?? ""
        return ALTCertificate(p12Data: data, password: password)?.serialNumber
    }

    /// Whether the JIT-less certificate is the same
    /// certificate the embedded provisioning profile was
    /// issued for. `nil` when either side is unknown.
    private var jitLessCertificateMatchesInstallProfile: Bool? {
        guard let serial = jitLessCertificateSerial,
              let identity = accountStore.installIdentity,
              !identity.certificateSerials.isEmpty else {
            return nil
        }
        let normalized = InstallIdentity.normalizedSerial(serial)
        return identity.certificateSerials.contains {
            InstallIdentity.normalizedSerial($0) == normalized
        }
    }

    @ViewBuilder
    private var certificateDiagnosticRows: some View {
        if let identity = accountStore.installIdentity {
            HStack(alignment: .firstTextBaseline) {
                Text("本体プロファイル証明書")
                Spacer()
                Text(identity.certificateSerials.isEmpty ? "不明" : identity.certificateSerials.joined(separator: ", "))
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            HStack(alignment: .firstTextBaseline) {
                Text("JITなし証明書")
                Spacer()
                Text(jitLessCertificateSerial ?? "未設定")
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            HStack {
                Text("証明書の一致")
                Spacer()
                Text(jitLessCertificateMatchesInstallProfile == true ? "一致" : (jitLessCertificateMatchesInstallProfile == false ? "不一致" : "確認できません"))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(jitLessCertificateMatchesInstallProfile == true ? .green : (jitLessCertificateMatchesInstallProfile == false ? .red : .orange))
            }
            HStack {
                Text("get-task-allow")
                Spacer()
                Text(identity.getTaskAllow == true ? "true" : (identity.getTaskAllow == false ? "false" : "不明"))
                    .foregroundStyle(identity.getTaskAllow == true ? .green : .orange)
            }
            if identity.getTaskAllow == false {
                Text("プロファイルのget-task-allowがfalseです。JITなしモードには開発用プロファイルでインストールされた本体が必要です。外部インストーラで入れ直してください。")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
            }
        }
    }

    private func teamDescription(_ summary: SavedAccountSummary) -> String {
        var parts: [String] = []
        if let teamName = summary.teamName {
            parts.append(teamName)
        }
        if let teamIdentifier = summary.teamIdentifier {
            parts.append(teamIdentifier)
        }
        parts.append(summary.hasCertificate ? "証明書あり" : "証明書なし")
        return parts.joined(separator: "・")
    }

    // MARK: Actions

    private func signIn() {
        isWorking = true
        message = nil
        errorMessage = nil
        Task {
            do {
                try await accountStore.signIn(appleID: appleID, password: password)
                appleID = ""
                password = ""
                try await prepareAndInstallCertificateAsync()
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func switchAccount(_ summary: SavedAccountSummary) {
        switchingAppleID = summary.appleID
        message = nil
        errorMessage = nil
        Task {
            do {
                try await accountStore.switchAccount(to: summary.appleID)
                try await prepareAndInstallCertificateAsync()
            } catch {
                errorMessage = error.localizedDescription
            }
            switchingAppleID = nil
        }
    }

    private func prepareAndInstallCertificate() {
        isWorking = true
        message = nil
        errorMessage = nil
        Task {
            do {
                try await prepareAndInstallCertificateAsync()
            } catch CertificatePreparationError.installCertificateOnly {
                // Only the install certificate is registered.
                // The normal route must not revoke it (9.5.1);
                // present the migration guidance instead of a
                // destructive confirmation.
                await presentRevocationConfirmation()
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    /// Fetches what creating a new certificate would have to
    /// revoke and presents the confirmation alert only when
    /// the install certificate is not among them. When the
    /// portal list lags or the install certificate is
    /// included, show migration guidance instead of offering
    /// a destructive route that would strand the host
    /// profile on a revoked certificate (9.5.1).
    private func presentRevocationConfirmation() async {
        let latest = try? await accountStore.newCertificateRevocationRequirement()
        if let latest, latest.certificateCount > 0, !latest.includesInstallCertificate {
            newCertificateRequirement = latest
        } else {
            errorMessage = CertificatePreparationError.installCertificateRevocationBlocked.errorDescription
        }
    }

    private func prepareAndInstallCertificateAsync() async throws {
        let p12 = try await accountStore.prepareDeveloperCertificate()
        let certificate = try installCertificate(p12)
        message = "証明書を用意して本体に設定しました（シリアル \(certificate.serialNumber)）。"
    }

    /// Impact text for the 「新しい証明書を作成」
    /// confirmation. Revoking is never done silently: the
    /// dialog states how many certificates would be revoked
    /// and what stops working. The install certificate is
    /// never part of this route (9.5.1).
    private var newCertificateConfirmationMessage: String {
        guard let requirement = newCertificateRequirement else { return "" }
        return "登録済みの開発者証明書 \(requirement.certificateCount) 件を失効して、新しい証明書を作成します。失効した証明書で署名したアプリは起動できなくなります。本体のインストール証明書はこの操作では失効しません。\n\n作成した証明書はJITなしモード用として本体に設定され、StickStore側にも反映されます。"
    }

    /// 「新しい証明書を作成」: check what would have to be
    /// revoked first. With nothing registered, create right
    /// away; otherwise show the confirmation dialog and only
    /// revoke after the user accepts the impact.
    private func confirmCreateNewCertificate() {
        // 9.6.1: the certificate-mismatch guard is gone. A
        // mismatch is displayed above, but it no longer
        // blocks re-creating the certificate — recreating is
        // itself one of the ways out of a mismatch. The
        // install certificate's revocation protection below
        // (includesInstallCertificate) is unchanged.
        isWorking = true
        message = nil
        errorMessage = nil
        Task {
            do {
                let requirement = try await accountStore.newCertificateRevocationRequirement()
                if requirement.includesInstallCertificate {
                    errorMessage = CertificatePreparationError.installCertificateRevocationBlocked.errorDescription
                } else if requirement.certificateCount == 0 {
                    do {
                        try await createNewCertificateAsync(revokingExisting: false)
                    } catch CertificatePreparationError.existingCertificatesRequireRevocation {
                        // The list lagged behind reality: a
                        // certificate IS registered. Present
                        // the revocation confirmation rather
                        // than the dead-end "revoke first"
                        // error with no way to revoke.
                        await presentRevocationConfirmation()
                    }
                } else {
                    newCertificateRequirement = requirement
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func createNewCertificate() {
        isWorking = true
        message = nil
        errorMessage = nil
        Task {
            do {
                try await createNewCertificateAsync(revokingExisting: true)
            } catch {
                errorMessage = error.localizedDescription
            }
            isWorking = false
        }
    }

    private func createNewCertificateAsync(revokingExisting: Bool) async throws {
        let p12 = try await accountStore.createNewDeveloperCertificate(revokingExisting: revokingExisting)
        let certificate = try installCertificate(p12)
        message = "新しい証明書を作成して本体に設定しました（シリアル \(certificate.serialNumber)）。StickStore側にも反映されています。"
    }

    private func applyExistingCertificate() {
        guard let p12 = CertMirror.developerP12() else { return }
        do {
            try installCertificate(p12)
        } catch {
            // A mirrored .p12 that does not parse with the
            // canonical password is broken leftovers from an
            // older build. Discard it (and the keychain copy)
            // so the next preparation recreates a verified
            // one, instead of failing this same way on every
            // visit to this screen.
            CertMirror.clearDeveloper()
            Keychain.remove(forKey: "signingCertificateP12")
            Keychain.remove(forKey: "signingCertificateSerial")
            certificateInstalled = false
            errorMessage = "保存されていた証明書が読み取れなかったため破棄しました。「証明書を用意して本体に設定」で作り直してください。"
        }
    }

    /// Installs a developer-certificate .p12 (empty password) as
    /// the host's JIT-less certificate, validated the same way
    /// as a file import or the StickStore import.
    @discardableResult
    private func installCertificate(_ p12: Data) throws -> ALTCertificate {
        let certificate = try CertificateP12Validator.validate(p12, password: CertMirror.developerP12Password)
        LCUtils.appGroupUserDefault.set(p12, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(CertMirror.developerP12Password, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")
        certificateInstalled = true
        return certificate
    }
}

/// Validates a developer-certificate .p12 by parsing it with
/// AltSign — the same parser StickStore signs with.
///
/// LCUtils.getCertTeamId delegates to ZSigner
/// (Frameworks/ZSign.dylib); on device (9.4.0) it returned nil
/// for the very .p12 StickStore had created and just signed
/// with, so the host login flow and the StickStore import both
/// failed with a bare "could not verify" even though the
/// account showed a certificate. Parsing here keeps the check
/// meaningful (right password, intact PKCS#12 carrying a
/// private key) and lets failures say what actually went
/// wrong. Used by this screen and by LCSettingsView's
/// certificate imports (patch 0006).
enum CertificateP12Validator {
    static func validate(_ p12: Data, password: String) throws -> ALTCertificate {
        guard !p12.isEmpty else {
            throw NSError(domain: "StickContainer", code: -33, userInfo: [NSLocalizedDescriptionKey: "証明書データが空です。StickStoreでサインインし直してから、もう一度お試しください。"])
        }
        guard let certificate = ALTCertificate(p12Data: p12, password: password) else {
            throw NSError(domain: "StickContainer", code: -34, userInfo: [NSLocalizedDescriptionKey: "証明書（.p12、\(p12.count)バイト）を読み取れませんでした。パスワードが違うか、データが壊れています。"])
        }
        return certificate
    }
}

/// Observable state for the host-side recovery run, shared
/// between the settings view and the C callbacks coming
/// back from StoreApp.framework.
final class HostRecoveryState: ObservableObject {
    static let shared = HostRecoveryState()

    @Published var isWorking = false
    @Published var statusText: String?
    @Published var fraction: Double = -1
    @Published var message: String?
    @Published var errorMessage: String?
    /// True while the self-reinstall confirmation prompt
    /// is showing (9.5.7): transfer completed, final
    /// install not started yet.
    @Published var selfReinstallConfirmationRequested = false
    /// Which entry point the running recovery used; read by
    /// the C completion callback (which cannot capture).
    var activeAllowMigration = false

    private init() {}
}

/// Runs the store's install machinery from the host
/// process by dlopen'ing StoreApp.framework and calling
/// its recovery entry point (9.5.2). The machinery
/// (SigningPipeline / DeviceLink FFI / LdidSigner) exists
/// exactly once, in that framework; compiling a second
/// copy into the host would duplicate every class in the
/// process (the 9.4.2 AltSign lesson). dlopen also
/// bypasses the guest launch path that dies in the
/// certificate-mismatch state. If the framework itself
/// cannot be loaded (code-signature verification), that
/// failure is surfaced explicitly with the dlerror text
/// instead of another silent exit.
enum HostRecoveryRunner {
    private typealias ProgressCallback = @convention(c) (UnsafePointer<CChar>?, Double) -> Void
    private typealias ConfirmationCallback = @convention(c) () -> Void
    private typealias CompletionCallback = @convention(c) (UnsafePointer<CChar>?) -> Void
    private typealias ReinstallFunction = @convention(c) (ProgressCallback?, ConfirmationCallback?, CompletionCallback?) -> Void
    private typealias CancelFunction = @convention(c) () -> Void
    private typealias ResolveConfirmationFunction = @convention(c) (Int32) -> Void

    private static var handle: UnsafeMutableRawPointer?

    static func start(allowMigration: Bool = false) {
        let state = HostRecoveryState.shared
        guard !state.isWorking else { return }
        state.activeAllowMigration = allowMigration
        state.message = nil
        state.errorMessage = nil
        state.selfReinstallConfirmationRequested = false
        state.statusText = "準備しています…"
        state.fraction = -1

        let frameworkPath = Bundle.main.bundleURL
            .appendingPathComponent("Frameworks/StoreApp.framework/StoreApp")
            .path
        if handle == nil {
            // RTLD_LOCAL, not RTLD_GLOBAL (9.5.4): the store
            // framework statically carries ldid / libplist /
            // idevice, and exporting those symbols into the
            // host process's global namespace lets them
            // interpose the host's own copies. The guest
            // launch loads this image as the main executable;
            // the host must not.
            handle = dlopen(frameworkPath, RTLD_NOW | RTLD_LOCAL)
        }
        guard let handle else {
            let detail = dlerror().map { String(cString: $0) } ?? "不明なエラー"
            state.statusText = nil
            state.errorMessage = "StickStoreの部品を読み込めませんでした。コード署名の検証で止められている可能性があります。外部インストーラ（iloader等）で本体を入れ直してください。\n（\(detail)）"
            return
        }
        let symbolName = allowMigration
            ? "StickStoreMigrateHostToOwnCertificate"
            : "StickStoreReinstallHostWithCurrentCertificate"
        guard let symbol = dlsym(handle, symbolName) else {
            let detail = dlerror().map { String(cString: $0) } ?? "不明なエラー"
            state.statusText = nil
            state.errorMessage = "復旧の入口が見つかりませんでした。外部インストーラで本体を入れ直してください。\n（\(detail)）"
            return
        }
        let reinstall = unsafeBitCast(symbol, to: ReinstallFunction.self)
        state.isWorking = true
        reinstall(
            { text, fraction in
                let copied = text.map { String(cString: $0) }
                if let text { free(UnsafeMutableRawPointer(mutating: text)) }
                DispatchQueue.main.async {
                    let state = HostRecoveryState.shared
                    if let copied { state.statusText = copied }
                    state.fraction = fraction
                }
            },
            {
                DispatchQueue.main.async {
                    HostRecoveryState.shared.selfReinstallConfirmationRequested = true
                }
            },
            { error in
                let copied = error.map { String(cString: $0) }
                if let error { free(UnsafeMutableRawPointer(mutating: error)) }
                DispatchQueue.main.async {
                    let state = HostRecoveryState.shared
                    state.isWorking = false
                    state.selfReinstallConfirmationRequested = false
                    state.statusText = nil
                    state.fraction = -1
                    if let copied {
                        state.errorMessage = copied
                    } else {
                        // Reflect the certificate that just
                        // signed the host into the JIT-less
                        // slot as well, so the diagnostic does
                        // not keep showing the old (possibly
                        // revoked) certificate after relaunch.
                        if let p12 = CertMirror.developerP12(),
                           ALTCertificate(p12Data: p12, password: CertMirror.developerP12Password) != nil {
                            LCUtils.appGroupUserDefault.set(p12, forKey: "LCCertificateData")
                            LCUtils.appGroupUserDefault.set(CertMirror.developerP12Password, forKey: "LCCertificatePassword")
                            LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
                            UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")
                        }
                        state.message = state.activeAllowMigration
                            ? "移行して復旧しました。アプリを再起動すると、証明書が「一致」になっているはずです。"
                            : "本体を現在の証明書で入れ直しました。アプリを再起動すると、証明書が「一致」になっているはずです。"
                    }
                    state.activeAllowMigration = false
                }
            }
        )
    }

    static func cancel() {
        guard let handle,
              let symbol = dlsym(handle, "StickStoreCancelHostRecovery") else {
            return
        }
        let cancel = unsafeBitCast(symbol, to: CancelFunction.self)
        cancel()
    }

    static func resolveSelfReinstallConfirmation(_ approved: Bool) {
        HostRecoveryState.shared.selfReinstallConfirmationRequested = false
        guard let handle,
              let symbol = dlsym(handle, "StickStoreResolveSelfReinstallConfirmation") else {
            return
        }
        let resolve = unsafeBitCast(symbol, to: ResolveConfirmationFunction.self)
        resolve(approved ? 1 : 0)
    }
}

/// Minimal UIActivityViewController wrapper (ShareLink is
/// iOS 16+; the host deployment target is iOS 15).
struct ActivityView: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
