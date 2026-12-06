//
//  Components.swift
//  StickContainer (integrated store) — StikStore-style UI components
//
//  Shared building blocks ported from the StikStore screenshots:
//  top status pills, large title header, floating pill tab bar,
//  expiry pill, GET pill button and card rows.
//
//  9.4.8 readability overhaul: the page backdrop used to be a
//  hardcoded near-white gradient in BOTH color schemes, so in
//  dark mode the white primary title and section headers sat on
//  a light background and effectively vanished (device report:
//  「タイトル文字が背景に溶けて見えない」). The backdrop is now
//  color-scheme aware, cards and the search field are opaque
//  system surfaces instead of glass, and Liquid Glass is kept
//  only for decorative chrome (tab bar, status pills) that does
//  not carry body text.
//

import SwiftUI
import UniformTypeIdentifiers

// MARK: - IPA file picking

/// Content types for the .ipa file importer.
///
/// Until 9.0.0 the importer used only
/// `UTType(filenameExtension: "ipa")`. On device, an .ipa that no
/// installed app declares a UTI for (e.g. one the host itself
/// packed for a multi-container install) carries a dynamic UTI
/// that does not conform to that type, so the Files picker showed
/// it greyed out and unselectable. Listing the registered iTunes
/// IPA type plus `.item` makes every file selectable; the caller
/// validates the extension after the pick.
enum IPAPicker {
    static var contentTypes: [UTType] {
        // 9.4.0: on device (9.3.3 video) every .ipa was still
        // greyed out in this picker even with .item listed, as
        // long as the dynamic UTType(filenameExtension:) was in
        // the list and no installed app declared the ipa type.
        // The host and store Info.plists now declare
        // com.apple.itunes.ipa as an imported type, and the
        // picker asks for the broad data/archive/item types
        // only — no dynamic type that can poison the filter.
        // The caller validates the extension after the pick.
        var types: [UTType] = []
        if let itunes = UTType("com.apple.itunes.ipa") { types.append(itunes) }
        types.append(.archive)
        types.append(.data)
        types.append(.item)
        return types
    }

    static func isIPA(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "ipa"
    }
}

// MARK: - Colors (StikStore palette)

extension Color {
    /// Fallback flat page background (behind the gradient).
    static let stikBackground = Color(red: 0.93, green: 0.945, blue: 0.985)
    /// Light green used by the status / expiry pills.
    static let stikPillGreen = Color(red: 0.885, green: 0.965, blue: 0.90)
    static let stikPillGreenText = Color(red: 0.10, green: 0.52, blue: 0.24)
    static let stikDotGreen = Color(red: 0.16, green: 0.68, blue: 0.30)
}

// MARK: - Liquid Glass helpers

extension View {
    /// Liquid Glass capsule (status pills, expiry pills, segments).
    func glassCapsule(tint: Color? = nil) -> some View {
        let glass: Glass = tint.map { .regular.tint($0) } ?? .regular
        return glassEffect(glass, in: Capsule())
    }

    /// Liquid Glass circle (floating + button, round icon buttons).
    func glassCircle(tint: Color? = nil) -> some View {
        let glass: Glass = tint.map { .regular.tint($0) } ?? .regular
        return glassEffect(glass, in: Circle())
    }

    /// Liquid Glass rounded rectangle (cards, search field).
    func glassRounded(_ cornerRadius: CGFloat, tint: Color? = nil) -> some View {
        let glass: Glass = tint.map { .regular.tint($0) } ?? .regular
        return glassEffect(glass, in: RoundedRectangle(cornerRadius: cornerRadius))
    }
}

/// Page backdrop: a soft gradient plus two blurred accent blobs.
/// Color-scheme aware since 9.4.8 — the previous hardcoded
/// near-white gradient stayed light in dark mode, so white
/// primary text (screen titles, section headers) disappeared
/// into it. The dark variant stays close to the system grouped
/// background so .primary / .secondary text keeps full contrast,
/// and the blobs are dimmer so they never sit behind body text
/// as a bright wash.
struct GlassPageBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            LinearGradient(
                colors: colorScheme == .dark
                    ? [
                        Color(red: 0.055, green: 0.065, blue: 0.10),
                        Color(red: 0.075, green: 0.085, blue: 0.125),
                        Color(red: 0.06, green: 0.07, blue: 0.105)
                    ]
                    : [
                        Color(red: 0.93, green: 0.95, blue: 0.99),
                        Color(red: 0.885, green: 0.915, blue: 0.98),
                        Color(red: 0.915, green: 0.93, blue: 0.975)
                    ],
                startPoint: .top, endPoint: .bottom
            )
            Circle()
                .fill(SettingsStore.accentColor.opacity(colorScheme == .dark ? 0.10 : 0.14))
                .frame(width: 460, height: 460)
                .blur(radius: 100)
                .offset(x: 300, y: -340)
            Circle()
                .fill(Color(red: 0.30, green: 0.72, blue: 0.95).opacity(colorScheme == .dark ? 0.07 : 0.11))
                .frame(width: 420, height: 420)
                .blur(radius: 100)
                .offset(x: -300, y: 420)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Status pills header

/// The two pills at the very top (remaining days / connection) plus
/// the large bold screen title, as seen on every StikStore screen.
struct StatusHeaderView: View {
    let title: String
    /// Left pill text, e.g. "あと6日". Nil hides the pill.
    var leftPillText: String?
    var leftPillIsWarning: Bool = false
    @State private var connected = DeviceLink.shared.isConnected

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if let leftPillText {
                    StatusPill(text: leftPillText,
                               dotColor: leftPillIsWarning ? .orange : .stikDotGreen,
                               textColor: leftPillIsWarning ? .orange : .stikPillGreenText,
                               tint: leftPillIsWarning ? Color.orange.opacity(0.35) : Color.stikPillGreen.opacity(0.55))
                }
                Spacer()
                StatusPill(text: connected ? "接続中" : "未接続",
                           dotColor: connected ? .stikDotGreen : .gray,
                           textColor: connected ? .stikPillGreenText : .primary,
                           tint: connected ? Color.stikPillGreen.opacity(0.55) : Color.gray.opacity(0.25))
            }
            Text(title)
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(.primary)
        }
        .task {
            // Keep the connection pill fresh while the header is on screen.
            while !Task.isCancelled {
                connected = DeviceLink.shared.isConnected
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
}

struct StatusPill: View {
    let text: String
    let dotColor: Color
    let textColor: Color
    var tint: Color = Color.stikPillGreen.opacity(0.55)

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 9, height: 9)
            Text(text)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(textColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassCapsule(tint: tint)
    }
}

// MARK: - Expiry pill (My Apps rows)

/// Green "あと7日" pill shown on managed app rows. Turns orange at
/// 2 days or less, red once expired.
struct ExpiryPill: View {
    let daysRemaining: Int

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "calendar")
                .font(.system(size: 12, weight: .semibold))
            Text(daysRemaining > 0 ? "あと\(daysRemaining)日" : "期限切れ")
                .font(.system(size: 14, weight: .semibold))
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        // Opaque light fill (not glass): the dark text on it
        // stays readable in both color schemes.
        .background(background, in: Capsule())
    }

    private var foreground: Color {
        if daysRemaining <= 0 { return Color(red: 0.75, green: 0.18, blue: 0.15) }
        if daysRemaining <= 2 { return Color(red: 0.80, green: 0.45, blue: 0.06) }
        return .stikPillGreenText
    }

    private var background: Color {
        if daysRemaining <= 0 { return Color(red: 0.99, green: 0.90, blue: 0.89) }
        if daysRemaining <= 2 { return Color(red: 0.99, green: 0.94, blue: 0.86) }
        return .stikPillGreen
    }
}

// MARK: - GET pill button (Browse rows)

struct GetPillButton: View {
    var title: String = "入手"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 20)
                .padding(.vertical, 9)
                // Filled accent capsule (9.4.8): accent text on a
                // translucent glass tint was washed out in dark
                // mode; white on solid accent reads at a glance
                // and marks the button as tappable.
                .background(SettingsStore.accentColor, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Search field (StikStore style)

struct StikSearchField: View {
    @Binding var text: String
    var prompt: String = "検索"

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .font(.body)
                .foregroundStyle(.primary)
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        // Opaque system surface (9.4.8): the glass field rendered
        // as a dark translucent bar in dark mode with a barely
        // visible placeholder.
        .background(Color(UIColor.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color(UIColor.separator), lineWidth: 0.5)
        }
    }
}

// MARK: - Floating pill tab bar

enum StickTab: Int, CaseIterable {
    case myApps
    case browse
    case account
    case settings

    var title: String {
        switch self {
        case .myApps: return "マイアプリ"
        case .browse: return "見つける"
        case .account: return "アカウント"
        case .settings: return "設定"
        }
    }

    var systemImage: String {
        switch self {
        case .myApps: return "square.stack.3d.up.fill"
        case .browse: return "cart.fill"
        case .account: return "person.crop.circle.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

/// Liquid Glass capsule tab bar floating above the bottom edge,
/// centered, up to 440pt wide (four tabs since 9.4.0) — the
/// StikStore signature element.
struct FloatingTabBar: View {
    @Binding var selection: StickTab

    var body: some View {
        HStack(spacing: 4) {
            ForEach(StickTab.allCases, id: \.self) { tab in
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selection = tab
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 20))
                        Text(tab.title)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    // Unselected labels were .secondary on glass —
                    // nearly invisible in dark mode (9.4.8).
                    .foregroundStyle(selection == tab ? SettingsStore.accentColor : Color.primary.opacity(0.72))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background {
                        if selection == tab {
                            Capsule()
                                .fill(SettingsStore.accentColor.opacity(0.16))
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .frame(maxWidth: 440)
        .glassCapsule()
        .padding(.horizontal, 16)
    }
}

// MARK: - Floating + button

struct FloatingPlusButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                // Solid accent circle (9.4.8): the glass version
                // was a dim translucent disc in dark mode.
                .background(SettingsStore.accentColor, in: Circle())
                .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Card container

/// Opaque card (9.4.8): rows used to sit on Liquid Glass over
/// the gradient backdrop, which in dark mode rendered as dark
/// translucent slabs with washed-out secondary text. A solid
/// system surface with a hairline border keeps primary and
/// secondary text at full system contrast in both schemes.
struct StikCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .background(Color(UIColor.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 24))
            .overlay {
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(Color(UIColor.separator), lineWidth: 0.5)
            }
    }
}

// MARK: - Readable text styles (9.4.8)

extension View {
    /// Section heading above a card: headline-size primary text.
    /// Was subheadline secondary, which vanished against the
    /// old light backdrop in dark mode.
    func stikSectionHeader() -> some View {
        font(.headline)
            .foregroundStyle(.primary)
    }

    /// Error / warning message: subheadline semibold in a
    /// saturated color, instead of footnote regular.
    func stikMessage(_ color: Color) -> some View {
        font(.subheadline.weight(.semibold))
            .foregroundStyle(color)
    }

    /// Explanatory guidance text under a section.
    func stikGuidance() -> some View {
        font(.subheadline)
            .foregroundStyle(.secondary)
    }

    /// Opaque grouped row background, applied per Section
    /// (9.5.5). Until 9.5.4 this was applied to the Form
    /// container, where listRowBackground does not reach
    /// the rows: the translucent Liquid Glass rows kept
    /// showing the previous scroll position / previous
    /// screen through them, which reads as doubled text
    /// while scrolling and during navigation transitions
    /// on iOS 27. Section-level application reaches every
    /// row in the section.
    func stikOpaqueGroupedRows() -> some View {
        listRowBackground(Color(UIColor.secondarySystemGroupedBackground))
    }
}

// MARK: - Expiry calculation

@MainActor
enum ExpiryCalculator {
    /// Free Apple ID provisioning lasts 7 days from the last refresh.
    static func daysRemaining(for record: RefreshRegistry.Record,
                              importedStore: ImportedCertificateStore) -> Int? {
        if record.method == SigningMethod.importedCertificate.rawValue,
           let expiration = importedStore.signingPair(for: record.bundleID)?.profile.expirationDate {
            return Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: Date()),
                                                   to: Calendar.current.startOfDay(for: expiration)).day
        }
        let expiry = record.lastRefreshed.addingTimeInterval(7 * 24 * 60 * 60)
        return Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: Date()),
                                               to: Calendar.current.startOfDay(for: expiry)).day
    }

    /// Smallest remaining-days value across managed apps, for the
    /// header pill. Nil when nothing is managed yet.
    static func nearestDaysRemaining(importedStore: ImportedCertificateStore) -> Int? {
        RefreshRegistry.records()
            .compactMap { daysRemaining(for: $0, importedStore: importedStore) }
            .min()
    }
}
