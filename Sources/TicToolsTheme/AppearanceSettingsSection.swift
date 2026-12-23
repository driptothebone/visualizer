import SwiftUI

/// Appearance controls share the hosting view's defaultAppStorage. The
/// accent and sweep show their effective values while disabled, preserving
/// the stored choices until the theme or Reduce Motion allows them again.
public struct AppearanceSettingsSection<ExtraRows: View>: View {
    @AppStorage(VisualTheme.defaultsKey) private var theme: VisualTheme = .defaultTheme
    @AppStorage(ThemePreferences.sweepDefaultsKey) private var sweepEnabled = ThemePreferences.sweepDefault
    @AppStorage(AccentChoice.defaultsKey) private var accentRaw = AccentChoice.defaultChoice.rawValue
    private var strings: Bundle = .main
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.ticToolsReduceMotionOverride) private var reduceMotionOverride
    private let extraRows: ExtraRows
    private let hasExtraRows: Bool

    public init(@ViewBuilder extraRows: () -> ExtraRows) {
        self.extraRows = extraRows()
        self.hasExtraRows = true
    }

    /// A Swift package host may keep its translations in a resource bundle.
    public func localized(in bundle: Bundle) -> Self {
        var copy = self
        copy.strings = bundle
        return copy
    }

    private func label(_ key: String) -> String {
        strings.localizedString(forKey: key, value: nil, table: nil)
    }

    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

    public var body: some View {
        ThemedSettingsGroup {
            ThemedSettingsControlRow(title: label("Theme")) { stacked in
                ThemedMenuPicker(label("Theme"), selection: $theme,
                                 options: VisualTheme.allCases.map { ($0, label($0.title)) },
                                 allowsCompression: stacked)
            }
            .zIndex(2)
            Divider()
            ThemedSettingsControlRow(title: label("Accent colour"),
                                     detail: theme.isRetro ? label("Fixed in Retro CRT") : nil) { stacked in
                ThemedMenuPicker(label("Accent colour"),
                                 selection: Binding(get: { Self.accentPickerShows(stored: accentRaw, theme: theme) },
                                                    set: { accentRaw = $0.rawValue }),
                                 options: AccentChoice.allCases.map { ($0, label($0.title)) },
                                 allowsCompression: stacked)
            }
            .disabled(theme.isRetro)
            .zIndex(1)
            Divider()
            ThemedSettingsSwitchRow(
                title: label("CRT refresh sweep"),
                disabledReason: sweepDisabledReason,
                isOn: Binding(get: { Self.sweepSwitchShowsOn(stored: sweepEnabled, theme: theme, reduceMotion: reduceMotion) },
                              set: { sweepEnabled = $0 }),
                enabled: Self.sweepSwitchEnabled(theme: theme, reduceMotion: reduceMotion)
            )
            if hasExtraRows {
                Divider()
                extraRows
            }
        }
    }

    /// The accent picker shows the stored choice in Standard, where it acts,
    /// and "App colour" in Retro (Retro always wears the app's colour). A
    /// missing or unknown stored value is the app's colour.
    public static func accentPickerShows(stored: String?, theme: VisualTheme) -> AccentChoice {
        theme.isRetro ? .app : AccentChoice(storedValue: stored)
    }

    /// The switch can change something only in Retro with motion allowed.
    public static func sweepSwitchEnabled(theme: VisualTheme, reduceMotion: Bool) -> Bool {
        theme.isRetro && !reduceMotion
    }

    /// The switch shows what the sweep actually does: the stored choice when
    /// it can take effect, otherwise Off (never a dimmed "On").
    public static func sweepSwitchShowsOn(stored: Bool, theme: VisualTheme, reduceMotion: Bool) -> Bool {
        ThemePreferences.effectiveSweep(theme: theme, crtSweepEnabled: stored, reduceMotion: reduceMotion)
    }

    private var sweepDisabledReason: String {
        if !theme.isRetro { return label("Retro CRT only") }
        return reduceMotion ? label("Reduce Motion is on") : ""
    }
}

public extension AppearanceSettingsSection where ExtraRows == EmptyView {
    init() {
        self.extraRows = EmptyView()
        self.hasExtraRows = false
    }
}

// MARK: - Rows (Visualizer SettingsStyle, #65)

/// The Appearance tab already names this group.
private struct ThemedSettingsGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @Environment(\.visualTheme) private var theme

    var body: some View {
        let retro = theme.isRetro
        let shape = RoundedRectangle(cornerRadius: retro ? 0 : 8, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(retro ? CRTPalette.panel : Color.primary.opacity(0.04)))
        .overlay(shape.strokeBorder(retro ? CRTPalette.line : Color.primary.opacity(0.08), lineWidth: 1))
    }
}

/// Only place a menu beside its label when both fit at their natural width.
/// The disabled Retro accent picker can be wider than the label in French.
struct ThemedSettingsControlRow<Control: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var control: (_ stacked: Bool) -> Control

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                RowLabel(title: title, detail: detail).fixedSize()
                Spacer(minLength: 8)
                control(false).fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                RowLabel(title: title, detail: detail).fixedSize(horizontal: false, vertical: true)
                control(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
    }
}

/// The one switch row: the whole padded row is the button, the mini switch at
/// the right edge is decoration.
struct ThemedSettingsSwitchRow: View {
    let title: String
    let disabledReason: String
    let isOn: Binding<Bool>
    var enabled = true

    var body: some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(alignment: .center, spacing: 10) {
                RowLabel(title: title, detail: nil)
                Spacer(minLength: 8)
                Toggle(isOn: .constant(isOn.wrappedValue)) { EmptyView() }
                    .toggleStyle(.themedSwitch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(title)
        .help(disabledReason)
        .accessibilityHint(disabledReason)
        .accessibilityValue(isOn.wrappedValue ? "On" : "Off")
    }
}

private struct RowLabel: View {
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .themedText(.label)
                .foregroundStyle(isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            if let detail, !detail.isEmpty {
                Text(detail)
                    .themedText(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
