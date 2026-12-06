//
//  AppDetailView.swift
//  AltContainer integrated store
//
//  Metadata screen shown before installing (StikStore's Metadata
//  Reader equivalent): name, bundle ID (editable), version,
//  extensions and entitlements read from the IPA itself, then the
//  signing method and the install button.
//

import SwiftUI

struct AppDetailView: View {
    @EnvironmentObject private var coordinator: InstallCoordinator
    @EnvironmentObject private var accountStore: AccountStore
    @EnvironmentObject private var importedStore: ImportedCertificateStore

    @State private var bundleID: String = ""
    @State private var method: SigningMethod = .appleID
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let prepared = coordinator.preparedApp {
                    List {
                        Section {
                            HStack(spacing: 14) {
                                if let icon = prepared.application.icon {
                                    Image(uiImage: icon)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 60, height: 60)
                                        .clipShape(RoundedRectangle(cornerRadius: 14))
                                } else {
                                    AppIconView(urlString: coordinator.sourceApp?.iconURL)
                                        .frame(width: 60, height: 60)
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(prepared.name)
                                        .font(.headline)
                                    Text("バージョン \(prepared.version)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    if let developer = coordinator.sourceApp?.developerName {
                                        Text(developer)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }

                        Section("バンドルID") {
                            TextField("バンドルID", text: $bundleID)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .font(.system(.body, design: .monospaced))
                            Text("証明書インポートで署名する場合、プロファイルのバンドルIDに合わせる必要があります。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }

                        if let description = coordinator.sourceApp?.localizedDescription, !description.isEmpty {
                            Section("説明") {
                                Text(description)
                                    .font(.subheadline)
                            }
                        }

                        let extensions = Array(prepared.application.appExtensions)
                        if !extensions.isEmpty {
                            Section("拡張機能") {
                                ForEach(extensions, id: \.bundleIdentifier) { ext in
                                    HStack {
                                        Text(ext.name)
                                        Spacer()
                                        Text(ext.bundleIdentifier)
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }

                        let entitlements = prepared.application.entitlements.keys.map { $0.rawValue }.sorted()
                        if !entitlements.isEmpty {
                            Section("権限（エンタイトルメント）") {
                                ForEach(entitlements, id: \.self) { entitlement in
                                    Text(entitlement)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        Section("署名方法") {
                            Picker("署名方法", selection: $method) {
                                Text("Apple ID").tag(SigningMethod.appleID)
                                Text("証明書インポート").tag(SigningMethod.importedCertificate)
                            }
                            .pickerStyle(.segmented)
                            switch method {
                            case .appleID:
                                if accountStore.isSignedIn {
                                    Text("サインイン中: \(accountStore.appleID ?? "")")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("設定タブでApple IDにサインインしてください。")
                                        .stikMessage(.orange)
                                }
                            case .importedCertificate:
                                if importedStore.hasCertificate {
                                    Text("プロファイル: \(importedStore.profileBundleIdentifier ?? "")")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("設定タブで証明書パッケージ（.zip）または.p12と.mobileprovisionを取り込んでください。")
                                        .stikMessage(.orange)
                                }
                            }
                        }

                        Section {
                            Button {
                                coordinator.install(
                                    method: method,
                                    bundleIDOverride: bundleID == prepared.bundleID ? nil : bundleID,
                                    accountStore: accountStore,
                                    importedStore: importedStore
                                )
                            } label: {
                                Text("インストール")
                                    .font(.body.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(coordinator.isWorking || !canInstall)
                        }
                    }
                    .listRowBackground(Color(UIColor.secondarySystemGroupedBackground))
                    .scrollContentBackground(.hidden)
                    .listStyle(.insetGrouped)
                    .background(Color(UIColor.systemGroupedBackground))
                } else {
                    ProgressView("読み込んでいます…")
                }
            }
            .navigationTitle("アプリの情報")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") {
                        coordinator.dismissDetail()
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let prepared = coordinator.preparedApp {
                    bundleID = prepared.bundleID
                }
                if !accountStore.isSignedIn && importedStore.hasCertificate {
                    method = .importedCertificate
                }
            }
        }
    }

    private var canInstall: Bool {
        switch method {
        case .appleID:
            return accountStore.isSignedIn
        case .importedCertificate:
            return importedStore.hasCertificate
        }
    }
}
