//
//  SettingsView.swift
//  StickContainer integrated store
//
//  All settings in Japanese: Apple ID account, pairing file,
//  certificate import, anisette server, device target, theme
//  (blue by default) and sources.
//

import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject private var accountStore: AccountStore
    @EnvironmentObject private var sourceStore: SourceStore
    @EnvironmentObject private var importedStore: ImportedCertificateStore
    @EnvironmentObject private var coordinator: InstallCoordinator
    @Environment(\.openURL) private var openURL

    @State private var sharePayload: SharePayload?
    @State private var showingMigrationConfirm = false
    @State private var showingNewCertificateConfirm = false
    @State private var isCheckingNewCertificate = false
    @State private var isCreatingCertificate = false
    @State private var newCertificateMessage: String?

    @State private var appleID = ""
    @State private var password = ""
    @State private var isSigningIn = false
    @State private var signInError: String?

    @State private var importingPairing = false
    @State private var pairingMessage: String?
    @ObservedObject private var pairingService = OnDevicePairingService.shared
    @State private var pairingPIN = ""

    @State private var importingP12 = false
    @State private var importingProfile = false
    @State private var pendingP12URL: URL?
    @State private var pendingProfileURL: URL?
    @State private var p12Password = ""
    @State private var certificateMessage: String?
    @State private var importingPackage = false
    @State private var pendingPackageURL: URL?
    @State private var packagePassword = ""
    @State private var packageNeedsPassword = false

    @State private var targetIP: String = SettingsStore.targetIP
    @State private var pairingPort: String = SettingsStore.remotePairingPortOverride
    @State private var customAnisette: String = SettingsStore.anisetteServerIsManual ? (SettingsStore.preferredAnisetteServer?.absoluteString ?? "") : ""
    @State private var accentName: String = SettingsStore.accentName

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                StatusHeaderView(
                    title: "設定",
                    leftPillText: accountStore.isSignedIn ? "サインイン中" : "未サインイン"
                )
                .padding(.horizontal, 20)
                .padding(.top, 8)

                List {
                // MARK: Account
                Section {
                    if accountStore.isSignedIn {
                        HStack {
                            Text("Apple ID")
                            Spacer()
                            Text(accountStore.appleID ?? "")
                                .foregroundStyle(.secondary)
                        }
                        if let team = accountStore.team {
                            HStack {
                                Text("チーム")
                                Spacer()
                                Text(team.name)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Button("開発者証明書を書き出す（.p12）") {
                            if let url = accountStore.exportDeveloperCertificate() {
                                sharePayload = SharePayload(urls: [url])
                            }
                        }
                        .font(.body.weight(.semibold))
                        if accountStore.developerCertificateMatchesInstallProfile == false {
                            Text("本体のプロファイル証明書とStickStoreの証明書が一致していません。まず「マイアプリ」で本体をリフレッシュしてください。現在の証明書が使えずインストール証明書だけが登録済みの場合は、下の「移行する」で証明書の作り直しから本体の入れ直しまで一括で行えます。")
                                .stikMessage(.red)
                            Button("移行する（証明書を作り直して本体を入れ直す）") {
                                showingMigrationConfirm = true
                            }
                            .font(.body.weight(.semibold))
                        } else if accountStore.certificateBlockedByInstallCertificate {
                            Text("このアプリは、インストールに使われた証明書（iLoaderやE-Sign等）で署名されています。その証明書がAppleに登録済みのため、新しい証明書を作成できませんでした。失効するとこのアプリ自体が起動できなくなるため、自動では失効しません。")
                                .stikMessage(.orange)
                            Button("移行する（証明書を作り直して本体を入れ直す）") {
                                showingMigrationConfirm = true
                            }
                            .font(.body.weight(.semibold))
                            Text("移行すると、インストール証明書を失効してStickStore専用の証明書を作成し、本体をその証明書で入れ直します。同じ証明書で入れた他のアプリは起動できなくなります。転送が完了すると確認が表示され、インストールを開始するとアプリは自動的に終了します。ペアリングとVPN接続が必要です。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else if let certificateError = accountStore.certificateError {
                            Text(certificateError)
                                .stikMessage(.red)
                        } else if !accountStore.hasDeveloperCertificate {
                            Text("開発者証明書はまだ用意できていません。ストアを開き直すと自動で用意します。")
                                .stikMessage(.orange)
                        }
                        Button {
                            confirmCreateNewCertificate()
                        } label: {
                            if isCreatingCertificate || isCheckingNewCertificate {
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
                        .disabled(isCreatingCertificate || isCheckingNewCertificate)
                        if let newCertificateMessage {
                            Text(newCertificateMessage)
                                .stikGuidance()
                        }
                        Button("サインアウト", role: .destructive) {
                            accountStore.signOut()
                        }
                        .font(.body.weight(.semibold))
                        Text("サインアウトしても保存済みアカウントは残ります。アカウントの切り替え・削除とApp IDの確認は「アカウント」タブからできます。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("Apple ID（メールアドレス）", text: $appleID)
                            .keyboardType(.emailAddress)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField("パスワード", text: $password)
                        if let signInError {
                            Text(signInError)
                                .stikMessage(.red)
                        }
                        Button {
                            signIn()
                        } label: {
                            if isSigningIn {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text("サインイン")
                                    .font(.body.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(appleID.isEmpty || password.isEmpty || isSigningIn)
                    }
                } header: {
                    Text("Apple ID")
                } footer: {
                    Text("ログインはAltStore方式です（リモートanisetteサーバー経由でGSA認証）。端末内でAppleのPKMプロビジョニングは行いません。資格情報はこの端末内にのみ保存され、StickContainer本体と共有されます。")
                        .font(.subheadline)
                }
                .stikOpaqueGroupedRows()
                .alert("新しい証明書を作成しますか？", isPresented: $showingNewCertificateConfirm) {
                    Button("失効して新しい証明書を作成", role: .destructive) {
                        createNewCertificate(revokingExisting: true)
                    }
                    Button("キャンセル", role: .cancel) {}
                } message: {
                    Text("登録済みの開発者証明書を失効して、新しい証明書を作成します。失効した証明書で署名したアプリは起動できなくなります。本体のインストール証明書はこの操作では失効しません。")
                }

                // MARK: Pairing
                Section {
                    HStack {
                        Text("ペアリングファイル")
                        Spacer()
                        if let url = PairingStore.pairingFileURL() {
                            Text(url.lastPathComponent)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text("未設定")
                                .foregroundStyle(.orange)
                        }
                    }
                    if pairingService.isRunning {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(pairingService.phase == .waitingForPIN
                                 ? "デバイスに表示された6桁のコードを入力してください"
                                 : "デバイスの応答を待っています…")
                                .stikGuidance()
                        }
                        HStack {
                            TextField("6桁のコード", text: $pairingPIN)
                                .keyboardType(.numberPad)
                                .autocorrectionDisabled()
                            Button("コードを入力する") {
                                pairingService.submitPIN(pairingPIN)
                                pairingPIN = ""
                            }
                            .disabled(pairingPIN.count != 6)
                        }
                        Button("ペアリングをやめる", role: .destructive) {
                            pairingService.cancel()
                            pairingPIN = ""
                        }
                    } else {
                        Button(PairingStore.pairingFileURL() == nil ? "このデバイスとペアリングする" : "ペアリングを作り直す") {
                            pairingService.start()
                        }
                        Button("ペアリングファイルを読み込む") {
                            importingPairing = true
                        }
                        .font(.body.weight(.semibold))
                    }
                    if pairingService.phase == .succeeded {
                        Text("ペアリングを作成しました。")
                            .stikMessage(.green)
                    } else if case .failed(let message) = pairingService.phase {
                        Text(message)
                            .stikMessage(.red)
                    }
                    if let pairingMessage {
                        Text(pairingMessage)
                            .stikGuidance()
                    }
                } header: {
                    Text("ペアリング")
                } footer: {
                    Text("「このデバイスとペアリングする」では、この端末自身とペアリングしてファイルを作成します（LocalDevVPNをオンにしてから実行してください。途中でデバイスに表示される6桁のコードを入力します）。通常はStickContainer本体が保持するペアリングファイルも自動で共有されます（本体やStikDebugが保持しているファイルは、コンテナ内を検索して自動で見つけます）。LL Pairなどで書き出したファイルを直接読み込むこともできます。")
                        .font(.subheadline)
                }
                .stikOpaqueGroupedRows()

                // MARK: Install identity
                if let identity = accountStore.installIdentity {
                    Section {
                        if let teamName = identity.teamName {
                            HStack {
                                Text("インストール時のチーム")
                                Spacer()
                                Text(teamName)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        if let appID = identity.applicationIdentifier {
                            HStack {
                                Text("App ID")
                                Spacer()
                                Text(appID)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        if let serial = identity.certificateSerials.first {
                            HStack {
                                Text("本体プロファイル証明書")
                                Spacer()
                                Text(String(serial.prefix(12)) + "…")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let serial = accountStore.developerCertificateSerial {
                            HStack {
                                Text("StickStore証明書")
                                Spacer()
                                Text(String(serial.prefix(12)) + "…")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            Text("証明書の一致")
                            Spacer()
                            Text(accountStore.developerCertificateMatchesInstallProfile == true ? "一致" : (accountStore.developerCertificateMatchesInstallProfile == false ? "不一致" : "確認できません"))
                                .font(.body.weight(.semibold))
                                .foregroundStyle(accountStore.developerCertificateMatchesInstallProfile == true ? .green : (accountStore.developerCertificateMatchesInstallProfile == false ? .red : .orange))
                        }
                        HStack {
                            Text("get-task-allow")
                            Spacer()
                            Text(identity.getTaskAllow == true ? "true" : (identity.getTaskAllow == false ? "false" : "不明"))
                                .foregroundStyle(identity.getTaskAllow == true ? .green : .orange)
                        }
                        if let expiration = identity.expirationDate {
                            HStack {
                                Text("プロファイル有効期限")
                                Spacer()
                                Text(expiration.formatted(date: .abbreviated, time: .omitted))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("インストール情報")
                    } footer: {
                        Text("このアプリのプロファイルから自動で読み取った情報です。インストール証明書を自動で失効させない判定と、移行フローの対象確認に使います。Apple IDのメールアドレスはプロファイルに含まれていないため、ここからは取得できません（サインイン中のApple IDが目安になります）。")
                            .font(.subheadline)
                    }
                    .stikOpaqueGroupedRows()
                }

                // MARK: Device target
                Section {
                    HStack {
                        Text("接続先IP")
                        Spacer()
                        TextField("10.7.0.1", text: $targetIP)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .onChange(of: targetIP) { _, newValue in
                                SettingsStore.targetIP = newValue
                                DeviceLink.shared.disconnect()
                            }
                    }
                    HStack {
                        Text("ペアリングポート")
                        Spacer()
                        TextField("自動（49152）", text: $pairingPort)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                            .onChange(of: pairingPort) { _, newValue in
                                SettingsStore.remotePairingPortOverride = newValue
                                DeviceLink.shared.disconnect()
                            }
                    }
                } header: {
                    Text("デバイス接続")
                } footer: {
                    Text("LocalDevVPN使用時は接続先IP 10.7.0.1 のままで使えます。ポートは通常Bonjourで自動検出されます。")
                        .font(.subheadline)
                }
                .stikOpaqueGroupedRows()

                // MARK: Certificate import
                Section {
                    // Imported pairs (9.8.0: multiple pairs,
                    // selected per app by profile bundle ID).
                    ForEach(importedStore.pairs) { pair in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pair.profileName ?? pair.profileBundleIdentifier)
                                    .lineLimit(1)
                                Text(pair.profileBundleIdentifier)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let expiration = pair.profileExpirationDate {
                                    Text("有効期限: \(expiration.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button(role: .destructive) {
                                importedStore.removePair(id: pair.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if importedStore.hasCertificate {
                        Button("証明書を書き出す（.p12＋プロファイル）") {
                            let urls = importedStore.exportFiles()
                            if !urls.isEmpty {
                                sharePayload = SharePayload(urls: urls)
                            }
                        }
                        .font(.body.weight(.semibold))
                        Button("証明書をすべて削除", role: .destructive) {
                            importedStore.removeAll()
                        }
                        .font(.body.weight(.semibold))
                    }
                    // Package import (khoindvn-style ZIP for
                    // ESign / KSign): p12 + profiles + password
                    // are placed automatically.
                    Button("証明書パッケージ（.zip）を選ぶ") { importingPackage = true }
                    .font(.body.weight(.semibold))
                    if let pendingPackageURL, packageNeedsPassword {
                        Text("パッケージ: \(pendingPackageURL.lastPathComponent)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        SecureField("証明書のパスワード", text: $packagePassword)
                        Button("パスワードで取り込む") {
                            importPackage(password: packagePassword)
                        }
                        .font(.body.weight(.semibold))
                    }
                    Button("証明書（.p12）を選ぶ") { importingP12 = true }
                    .font(.body.weight(.semibold))
                    Button("プロファイル（.mobileprovision）を選ぶ") { importingProfile = true }
                    .font(.body.weight(.semibold))
                    if pendingP12URL != nil || pendingProfileURL != nil {
                        if let pendingP12URL {
                            Text("証明書: \(pendingP12URL.lastPathComponent)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if let pendingProfileURL {
                            Text("プロファイル: \(pendingProfileURL.lastPathComponent)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        SecureField(".p12のパスワード", text: $p12Password)
                        Button("この証明書で署名できるようにする") {
                            importCertificate()
                        }
                        .font(.body.weight(.semibold))
                        .disabled(pendingP12URL == nil || pendingProfileURL == nil)
                    }
                    if let certificateMessage {
                        Text(certificateMessage)
                            .stikMessage(.red)
                    }
                } header: {
                    Text("証明書インポート署名")
                } footer: {
                    Text("E-Sign等で使っている.p12と.mobileprovisionのペアで署名できます（Apple ID不要）。証明書配布サイトのZIPパッケージは「証明書パッケージ（.zip）を選ぶ」から取り込めば、証明書・プロファイル・パスワードが自動で配置されます。その証明書で入れたアプリは、プロファイルが一致するペアが自動で選ばれて、このストアからリフレッシュできます。プロファイルにこのデバイスのUDIDが含まれている必要があります。証明書の書き出し（吸い出し）もここからできます。なお、StickContainer本体のJITなしモード用証明書は、本体の設定にある「StickStoreから証明書をインポート」でこのストアからそのまま取り込めるため、書き出しは不要です。")
                        .font(.subheadline)
                }
                .stikOpaqueGroupedRows()

                // MARK: Anisette
                Section {
                    HStack {
                        Text("優先サーバー")
                        Spacer()
                        Text(SettingsStore.anisetteServerIsManual ? (SettingsStore.preferredAnisetteServer?.host ?? "ani.sidestore.io") : "ani.sidestore.io")
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    TextField("カスタムサーバーURL（任意）", text: $customAnisette)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .onSubmit {
                            if let url = URL(string: customAnisette), !customAnisette.isEmpty {
                                SettingsStore.preferredAnisetteServer = url
                                SettingsStore.anisetteServerIsManual = true
                            } else if customAnisette.isEmpty {
                                SettingsStore.preferredAnisetteServer = nil
                                SettingsStore.anisetteServerIsManual = false
                            }
                        }
                    Button("自動選択に戻す") {
                        customAnisette = ""
                        SettingsStore.preferredAnisetteServer = nil
                        SettingsStore.anisetteServerIsManual = false
                    }
                    .font(.body.weight(.semibold))
                } header: {
                    Text("anisetteサーバー")
                } footer: {
                    Text("SideStoreと同じ優先順位です。既定サーバー（ani.sidestore.io）を最初に試し、失敗したらSideStore公開の一覧の順に切り替えます。失敗が続く場合は別のサーバーを指定してください。")
                        .font(.subheadline)
                }
                .stikOpaqueGroupedRows()

                // MARK: Theme
                Section("テーマ") {
                    Picker("アクセントカラー", selection: $accentName) {
                        ForEach(SettingsStore.accentChoices, id: \.name) { choice in
                            Text(choice.name).tag(choice.name)
                        }
                    }
                    .onChange(of: accentName) { _, newValue in
                        SettingsStore.accentName = newValue
                    }
                }
                .stikOpaqueGroupedRows()

                // MARK: Sources
                Section {
                    ForEach(sourceStore.sourceURLs, id: \.self) { urlString in
                        Text(urlString)
                            .font(.footnote)
                            .lineLimit(2)
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            sourceStore.removeSource(urlString: sourceStore.sourceURLs[index])
                        }
                        Task { await sourceStore.refresh() }
                    }
                } header: {
                    Text("ソース")
                } footer: {
                    Text("ソースの追加は「見つける」タブの＋からもできます。")
                        .font(.subheadline)
                }
                .stikOpaqueGroupedRows()

                // MARK: Shortcuts
                Section {
                    Button {
                        if let url = URL(string: "shortcuts://import-shortcut?url=https%3A%2F%2Fgithub.com%2Fd51youkun%2FStickContainer%2Freleases%2Fdownload%2Fnightly%2FStickContainer-Refresh.shortcut") {
                            openURL(url)
                        }
                    } label: {
                        Text("自動リフレッシュ用ショートカットを追加")
                    }
                    Text("ショートカットアプリには、本体の「すべてのアプリをリフレッシュ」アクションも用意されています（「ショートカットを作成」からStickContainerで検索）。")
                        .stikGuidance()
                } header: {
                    Text("ショートカット")
                } footer: {
                    Text("追加されるショートカットは「LocalDevVPNを有効化 → 全アプリをリフレッシュ → VPNを切断」の順に自動実行します。追加時にVPNを選ぶ画面が出たらLocalDevVPNを選んでください。")
                        .font(.subheadline)
                }
                .stikOpaqueGroupedRows()

                // MARK: About
                Section("このアプリについて") {
                    HStack {
                        Text("名前")
                        Spacer()
                        Text("StickStore")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("バージョン")
                        Spacer()
                        Text("1.0.0（StickStore 9.8.0）")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("クラッシュ記録")
                        Spacer()
                        Text(CrashRecorder.latestEventSummary)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    if let crashHeadline = CrashRecorder.crashHeadline {
                        Text(crashHeadline)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.red)
                    }
                    Text("StickStoreは、StickContainerに内蔵されたストアアプリです。署名・インストール・リフレッシュを担当します。署名まわりはAltStoreのAltSign、デバイス接続はStikDebugのideviceライブラリを使っています。")
                        .stikGuidance()
                }
                .stikOpaqueGroupedRows()
                }
                // 9.5.5: opaque grouped rows are applied per
                // Section (stikOpaqueGroupedRows); the
                // container-level listRowBackground used
                // until 9.5.4 never reached the rows, so
                // translucent glass rows kept ghosting
                // doubled text while scrolling on iOS 27.
                .scrollContentBackground(.hidden)
                .listStyle(.insetGrouped)
            }
            .background(Color(UIColor.systemGroupedBackground))
            .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.propertyList, .xml, .data, .item]) { result in
                switch result {
                case .success(let url):
                    do {
                        try PairingStore.importPairingFile(from: url)
                        pairingMessage = "読み込みました。"
                        DeviceLink.shared.disconnect()
                    } catch {
                        pairingMessage = error.localizedDescription
                    }
                case .failure(let error):
                    pairingMessage = error.localizedDescription
                }
            }
            .fileImporter(isPresented: $importingPackage, allowedContentTypes: [.zip, .data, .item]) { result in
                if case .success(let url) = result {
                    pendingPackageURL = url
                    packageNeedsPassword = false
                    packagePassword = ""
                    importPackage(password: nil)
                }
            }
            .fileImporter(isPresented: $importingP12, allowedContentTypes: [.data, .item]) { result in
                if case .success(let url) = result {
                    pendingP12URL = url
                }
            }
            .fileImporter(isPresented: $importingProfile, allowedContentTypes: [.data, .item]) { result in
                if case .success(let url) = result {
                    pendingProfileURL = url
                }
            }
            .sheet(item: $sharePayload) { payload in
                ActivityView(activityItems: payload.urls)
            }
            .alert("移行を開始しますか？", isPresented: $showingMigrationConfirm) {
                Button("移行する", role: .destructive) {
                    coordinator.migrateHostToOwnCertificate(accountStore: accountStore, importedStore: importedStore, sourceStore: sourceStore)
                }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("現在の証明書が使える場合は、そのまま本体を入れ直します。登録済みなのがインストール証明書だけの場合は、その証明書を失効して新しい証明書を作成し、本体を入れ直します。失効した証明書で署名された他のアプリは起動できなくなります。転送が完了すると確認が表示され、インストールを開始するとアプリは自動的に終了します。終了後、もう一度開いてください。")
            }
        }
    }

    private func confirmCreateNewCertificate() {
        // 9.6.1: the certificate-mismatch guard is gone. A
        // mismatch is displayed above, but it no longer
        // blocks re-creating the certificate — recreating is
        // itself one of the ways out of a mismatch. The
        // install certificate's revocation protection below
        // (includesInstallCertificate) is unchanged.
        isCheckingNewCertificate = true
        newCertificateMessage = nil
        Task {
            do {
                let requirement = try await accountStore.newCertificateRevocationRequirement()
                if requirement.includesInstallCertificate {
                    newCertificateMessage = CertificatePreparationError.installCertificateRevocationBlocked.errorDescription
                } else if requirement.certificateCount == 0 {
                    createNewCertificate(revokingExisting: false)
                } else {
                    showingNewCertificateConfirm = true
                }
            } catch {
                newCertificateMessage = error.localizedDescription
            }
            isCheckingNewCertificate = false
        }
    }

    private func createNewCertificate(revokingExisting: Bool) {
        isCreatingCertificate = true
        newCertificateMessage = nil
        Task {
            do {
                _ = try await accountStore.createNewDeveloperCertificate(revokingExisting: revokingExisting)
                newCertificateMessage = "新しい証明書を作成しました。本体設定の「証明書を用意して本体に設定」でJITなしモード用に設定できます。"
            } catch {
                newCertificateMessage = error.localizedDescription
            }
            isCreatingCertificate = false
        }
    }

    private func signIn() {
        isSigningIn = true
        signInError = nil
        Task {
            do {
                try await accountStore.signIn(appleID: appleID, password: password)
                password = ""
            } catch {
                signInError = error.localizedDescription
            }
            isSigningIn = false
        }
    }

    private func importCertificate() {
        guard let pendingP12URL, let pendingProfileURL else { return }
        do {
            try importedStore.importCertificate(p12URL: pendingP12URL, password: p12Password, profileURL: pendingProfileURL)
            certificateMessage = nil
            self.pendingP12URL = nil
            self.pendingProfileURL = nil
            p12Password = ""
        } catch {
            certificateMessage = error.localizedDescription
        }
    }

    /// Certificate package (ZIP) import. With no password,
    /// the store tries the passwords inside the package
    /// first; only when the certificate still cannot be
    /// opened does the password field appear (the picked ZIP
    /// is kept and retried with the entered password).
    private func importPackage(password: String?) {
        guard let pendingPackageURL else { return }
        do {
            _ = try importedStore.importPackage(zipURL: pendingPackageURL, password: password)
            // Success is visible as the new pair(s) in the
            // list above; certificateMessage is error-only
            // (rendered red).
            certificateMessage = nil
            self.pendingPackageURL = nil
            packageNeedsPassword = false
            packagePassword = ""
        } catch CertificatePackageError.passwordRequired {
            packageNeedsPassword = true
            certificateMessage = CertificatePackageError.passwordRequired.localizedDescription
        } catch {
            certificateMessage = error.localizedDescription
        }
    }
}

/// Files handed to the share sheet (certificate export).
private struct SharePayload: Identifiable {
    let id = UUID()
    let urls: [URL]
}

private struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
