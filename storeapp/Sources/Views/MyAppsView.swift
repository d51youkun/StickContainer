//
//  MyAppsView.swift
//  StickContainer (integrated store) — StikStore "My Apps" port
//
//  REPLACES InstalledView.swift + JITView.swift (8.2.0). Installed
//  apps come from installation_proxy; apps this store manages are
//  grouped by signing method (Apple ID / imported certificate) and
//  carry the green expiry pill, exactly like the StikStore shot.
//  Refresh and uninstall live on the rows. JIT is NOT here: its
//  targets are the container's guest apps, and it is handled by
//  the host (auto-JIT records + JIT scripts), not for apps
//  installed on the device (8.4.0).
//

import SwiftUI
import UniformTypeIdentifiers

struct MyAppsView: View {
    @EnvironmentObject private var coordinator: InstallCoordinator
    @EnvironmentObject private var accountStore: AccountStore
    @EnvironmentObject private var importedStore: ImportedCertificateStore
    @EnvironmentObject private var sourceStore: SourceStore

    @State private var apps: [DeviceLink.InstalledAppInfo] = []
    @State private var isLoading = false
    /// Load generation (9.5.0): .task, pull-to-refresh, the
    /// toolbar button and post-uninstall reload can overlap;
    /// only the newest load may publish its result.
    @State private var loadGeneration = 0
    @State private var errorText: String?
    @State private var searchText = ""
    @State private var confirmUninstall: DeviceLink.InstalledAppInfo?
    @State private var importingIPA = false
    @State private var otherAppsExpanded = false
    /// Safe mode (9.5.2): the previous launch died during
    /// deferred launch work, so this launch runs none of it
    /// automatically. The banner below offers each step
    /// manually; leaving safe mode runs them and marks the
    /// launch complete.
    @State private var isSafeMode = LaunchDiagnostics.isSafeModeLaunch
    @State private var safeModeStep = LaunchDiagnostics.safeModeInterruptedStep

    private var records: [String: RefreshRegistry.Record] {
        // uniquingKeysWith, not uniqueKeysWithValues (9.4.9):
        // a duplicated bundleID in the registry used to be a
        // fatal error the moment this view first rendered.
        Dictionary(RefreshRegistry.records().map { ($0.bundleID, $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    private func filtered(_ list: [DeviceLink.InstalledAppInfo]) -> [DeviceLink.InstalledAppInfo] {
        guard !searchText.isEmpty else { return list }
        return list.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
            $0.bundleID.localizedCaseInsensitiveContains(searchText)
        }
    }

    /// Only user apps are listed: the raw installation_proxy
    /// list also contains every system app (hundreds), which made
    /// "その他のアプリ" show ~400 entries in 9.0.0.
    private var userApps: [DeviceLink.InstalledAppInfo] {
        apps.filter { $0.isUserApp }
    }

    private var appleIDApps: [DeviceLink.InstalledAppInfo] {
        filtered(userApps.filter { records[$0.bundleID]?.method == SigningMethod.appleID.rawValue })
    }

    private var certificateApps: [DeviceLink.InstalledAppInfo] {
        filtered(userApps.filter { records[$0.bundleID]?.method == SigningMethod.importedCertificate.rawValue })
    }

    private var otherApps: [DeviceLink.InstalledAppInfo] {
        filtered(userApps.filter { records[$0.bundleID] == nil && !adoptableIDs.contains($0.bundleID) })
    }

    /// Apps that are on the device but were installed by another
    /// tool (e.g. E-Sign), matched against the sources' apps by
    /// bundle ID — an exact match, or the source ID plus a team
    /// suffix (".XXXXXXXXXX") the other installer appended. These
    /// get a real refresh action (download, sign, install over
    /// the same bundle ID), which is what makes refresh usable
    /// for StickContainer itself.
    private var adoptable: [(installed: DeviceLink.InstalledAppInfo, source: SourceApp)] {
        let sourceApps = sourceStore.sources.flatMap { $0.apps }.filter { $0.latestVersion != nil }
        guard !sourceApps.isEmpty else { return [] }
        return userApps.compactMap { app in
            guard records[app.bundleID] == nil else { return nil }
            let match = sourceApps.first { source in
                app.bundleID == source.bundleIdentifier || app.bundleID.hasPrefix(source.bundleIdentifier + ".")
            }
            return match.map { (installed: app, source: $0) }
        }
    }

    private var adoptableIDs: Set<String> {
        Set(adoptable.map { $0.installed.bundleID })
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    StatusHeaderView(
                        title: "マイアプリ",
                        leftPillText: headerPillText,
                        leftPillIsWarning: (ExpiryCalculator.nearestDaysRemaining(importedStore: importedStore) ?? 99) <= 2
                    )

                    StikSearchField(text: $searchText, prompt: "検索")

                    if isSafeMode {
                        safeModeBanner
                    }

                    if let errorText {
                        Text(errorText)
                            .stikMessage(.red)
                    }

                    appSection(title: "Apple IDで署名", apps: appleIDApps)
                    appSection(title: "証明書で署名", apps: certificateApps)
                    adoptableSection
                    otherAppsSection(apps: otherApps)

                    if apps.isEmpty && !isLoading {
                        Text("デバイス上のアプリを取得できていません。VPN（LocalDevVPN等）とペアリングを確認してください。")
                            .stikGuidance()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .frame(maxWidth: 780)
                .frame(maxWidth: .infinity)
            }
            .background(GlassPageBackground())
            .refreshable { load() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { load() } label: {
                        if isLoading { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                FloatingPlusButton { importingIPA = true }
                    .padding(.trailing, 22)
                    .padding(.bottom, 100)
            }
            .task {
                // Safe mode (9.5.2): no automatic device FFI,
                // inbox or source work at all. The banner's
                // buttons run each step manually.
                guard !isSafeMode else { return }
                // Safe launch (9.5.1): do not call the device
                // FFI, consume the inbox or fetch sources until
                // the first screen has had a chance to render.
                // Later appearances find the delay already
                // elapsed and proceed immediately.
                let delay = LaunchDiagnostics.initialDelayRemaining()
                if delay > 0 {
                    if apps.isEmpty { isLoading = true }
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                }
                if apps.isEmpty { load() }
                // Pick up a host hand-off (multi-container IPA,
                // refresh-all request) even when the store was
                // already open when the file arrived.
                await StoreInboxRunner.run(coordinator: coordinator, accountStore: accountStore, importedStore: importedStore)
                if sourceStore.sources.isEmpty {
                    LaunchDiagnostics.step("ソース更新")
                    await sourceStore.refresh()
                }
            }
            .fileImporter(isPresented: $importingIPA, allowedContentTypes: IPAPicker.contentTypes) { result in
                if case .success(let url) = result {
                    if IPAPicker.isIPA(url) {
                        coordinator.prepareFromLocalIPA(url)
                    } else {
                        coordinator.errorMessage = "IPAファイルを選んでください。"
                    }
                }
            }
            .sheet(isPresented: $coordinator.showDetail) {
                AppDetailView()
            }
            .confirmationDialog(
                "アンインストールしますか？",
                isPresented: Binding(get: { confirmUninstall != nil }, set: { if !$0 { confirmUninstall = nil } }),
                titleVisibility: .visible
            ) {
                Button("アンインストール", role: .destructive) {
                    if let app = confirmUninstall { uninstall(app) }
                    confirmUninstall = nil
                }
                Button("キャンセル", role: .cancel) { confirmUninstall = nil }
            } message: {
                Text(confirmUninstall?.name ?? "")
            }
        }
    }

    private var headerPillText: String? {
        if let days = ExpiryCalculator.nearestDaysRemaining(importedStore: importedStore) {
            return days > 0 ? "あと\(days)日" : "期限切れあり"
        }
        return accountStore.isSignedIn ? "サインイン中" : "未サインイン"
    }

    /// Safe-mode banner (9.5.2). The previous launch died
    /// during deferred launch work, so this launch skipped
    /// all of it. Each step can be run manually here; the
    /// breadcrumb recorded before each step names the one
    /// that kills the process, if any still does. Returning
    /// to normal launch runs the remaining steps and marks
    /// the launch complete.
    @ViewBuilder
    private var safeModeBanner: some View {
        StikCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("セーフモードで起動しています")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text("前回の起動は「\(safeModeStep ?? "開始直後")」の途中でアプリが終了したため、自動処理を止めています。下のボタンで1つずつ実行できます。設定タブやアカウントタブは通常どおり使えます。")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                safeModeButton("アプリ一覧を取得（デバイス接続）") {
                    load()
                }
                safeModeButton("ソースを更新") {
                    Task {
                        LaunchDiagnostics.step("ソース更新（手動）")
                        await sourceStore.refresh()
                    }
                }
                safeModeButton("証明書を確認") {
                    Task {
                        LaunchDiagnostics.step("証明書ensure（手動）")
                        await accountStore.ensureSigningCertificate()
                    }
                }
                Button {
                    exitSafeMode()
                } label: {
                    Text("通常起動に戻す")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(16)
        }
    }

    private func safeModeButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.body.weight(.semibold))
                Spacer()
                Image(systemName: "play.circle")
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }

    /// Leaves safe mode: runs the deferred launch steps
    /// now and marks the launch complete. If a step kills
    /// the process, the log stays BEGIN-without-END and
    /// the next launch is safe mode again.
    private func exitSafeMode() {
        LaunchDiagnostics.exitSafeMode()
        isSafeMode = false
        Task {
            LaunchDiagnostics.step("起動タスク開始")
            await StoreInboxRunner.run(coordinator: coordinator, accountStore: accountStore, importedStore: importedStore)
            if accountStore.isSignedIn {
                LaunchDiagnostics.step("証明書ensure")
                await accountStore.ensureSigningCertificate()
            }
            if apps.isEmpty { load() }
            if sourceStore.sources.isEmpty {
                LaunchDiagnostics.step("ソース更新")
                await sourceStore.refresh()
            }
            LaunchDiagnostics.end()
        }
    }

    // MARK: Sections

    @ViewBuilder
    private func appSection(title: String, apps sectionApps: [DeviceLink.InstalledAppInfo]) -> some View {
        if !sectionApps.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title)
                        .stikSectionHeader()
                    Spacer()
                    Text("\(sectionApps.count)個のアプリ")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)

                StikCard {
                    VStack(spacing: 0) {
                        ForEach(Array(sectionApps.enumerated()), id: \.element.id) { index, app in
                            if index > 0 {
                                Divider().padding(.leading, 76)
                            }
                            appRow(app)
                        }
                    }
                }
            }
        }
    }

    /// Apps installed by other tools but present in a source:
    /// refreshable from here (the newest IPA is downloaded,
    /// signed and installed over the same bundle ID). This is
    /// the section that makes refresh reach StickContainer
    /// itself, which most users installed through E-Sign.
    @ViewBuilder
    private var adoptableSection: some View {
        let items = adoptable.filter {
            searchText.isEmpty ||
            $0.installed.name.localizedCaseInsensitiveContains(searchText) ||
            $0.installed.bundleID.localizedCaseInsensitiveContains(searchText)
        }
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("リフレッシュできます")
                        .stikSectionHeader()
                    Spacer()
                    Text("\(items.count)個のアプリ")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)

                StikCard {
                    VStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.installed.id) { index, item in
                            if index > 0 {
                                Divider().padding(.leading, 76)
                            }
                            HStack(spacing: 12) {
                                ManagedAppIconView(bundleID: item.installed.bundleID, name: item.installed.name, managed: false)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.installed.name)
                                        .font(.body.weight(.semibold))
                                        .lineLimit(1)
                                    Text(item.installed.version.isEmpty ? item.installed.bundleID : "v\(item.installed.version)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button {
                                    coordinator.refreshAdoptable(installed: item.installed, sourceApp: item.source, accountStore: accountStore, importedStore: importedStore, sourceStore: sourceStore)
                                } label: {
                                    Text("リフレッシュ")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(SettingsStore.accentColor, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(coordinator.isWorking)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                    }
                }
                Text("他のツール（E-Signなど）で入れたアプリです。リフレッシュすると、ソースの最新版を署名して同じアプリに上書きインストールします（データは引き継がれます）。一度リフレッシュすると、次回からは通常の管理対象になります。")
                    .stikGuidance()
                    .padding(.horizontal, 6)
            }
        }
    }

    /// "その他のアプリ" lives behind an expand bar: the apps this
    /// store manages (above) are the ones that matter day to day.
    /// While searching, matches are shown without expanding.
    @ViewBuilder
    private func otherAppsSection(apps sectionApps: [DeviceLink.InstalledAppInfo]) -> some View {
        let expanded = otherAppsExpanded || !searchText.isEmpty
        if !sectionApps.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { otherAppsExpanded.toggle() }
                } label: {
                    HStack {
                        Text("その他のアプリ")
                            .stikSectionHeader()
                        Spacer()
                        Text("\(sectionApps.count)個のアプリ")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .stikSectionHeader()
                    }
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if expanded {
                    StikCard {
                        VStack(spacing: 0) {
                            ForEach(Array(sectionApps.enumerated()), id: \.element.id) { index, app in
                                if index > 0 {
                                    Divider().padding(.leading, 76)
                                }
                                appRow(app)
                            }
                        }
                    }
                }
            }
        }
    }

    private func appRow(_ app: DeviceLink.InstalledAppInfo) -> some View {
        let record = records[app.bundleID]
        return HStack(spacing: 12) {
            ManagedAppIconView(bundleID: app.bundleID, name: app.name, managed: record != nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Text(app.version.isEmpty ? app.bundleID : "v\(app.version)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let record {
                Button {
                    coordinator.refresh(record: record, accountStore: accountStore, importedStore: importedStore, sourceStore: sourceStore)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.body.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(9)
                        .background(SettingsStore.accentColor, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(coordinator.isWorking)
            }
            if let record, let days = ExpiryCalculator.daysRemaining(for: record, importedStore: importedStore) {
                ExpiryPill(daysRemaining: days)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .contextMenu {
            if let record {
                Button {
                    coordinator.refresh(record: record, accountStore: accountStore, importedStore: importedStore, sourceStore: sourceStore)
                } label: {
                    Label("更新（リフレッシュ）", systemImage: "arrow.clockwise")
                }
                .disabled(coordinator.isWorking)
            }
            Button(role: .destructive) {
                confirmUninstall = app
            } label: {
                Label("アンインストール", systemImage: "trash")
            }
        }
    }

    // MARK: Actions (logic carried over from InstalledView / JITView)

    private func load() {
        LaunchDiagnostics.step("マイアプリ一覧取得")
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        errorText = nil
        Task.detached(priority: .userInitiated) {
            do {
                let all = try DeviceLink.shared.installedApps()
                // Drop duplicate bundleIDs (9.4.9): row identity
                // is the bundleID, duplicates confuse SwiftUI
                // diffing and the records lookup.
                var seen = Set<String>()
                let fetched = all.filter { seen.insert($0.bundleID).inserted }
                await MainActor.run {
                    guard generation == loadGeneration else { return }
                    apps = fetched
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    guard generation == loadGeneration else { return }
                    errorText = error.localizedDescription
                    isLoading = false
                }
            }
        }
    }

    private func uninstall(_ app: DeviceLink.InstalledAppInfo) {
        Task.detached(priority: .userInitiated) {
            do {
                try DeviceLink.shared.uninstall(bundleID: app.bundleID)
                await MainActor.run {
                    RefreshRegistry.remove(bundleID: app.bundleID)
                    load()
                }
            } catch {
                await MainActor.run { errorText = error.localizedDescription }
            }
        }
    }
}

/// Row icon: the real app icon extracted from the cached IPA
/// for apps this store manages, the letter placeholder for the
/// rest (no icon source exists on device for those).
private struct ManagedAppIconView: View {
    let bundleID: String
    let name: String
    let managed: Bool

    @State private var icon: UIImage?

    var body: some View {
        Group {
            if let icon {
                Image(uiImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(SettingsStore.accentColor.opacity(0.22))
                    .overlay {
                        Text(String(name.prefix(1)))
                            .font(.title3.weight(.bold))
                            .foregroundStyle(SettingsStore.accentColor)
                    }
            }
        }
        .frame(width: 52, height: 52)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .task(id: bundleID) {
            if managed, icon == nil {
                icon = await ManagedAppIcon.loadIcon(bundleID: bundleID)
            }
        }
    }
}
