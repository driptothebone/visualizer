import ClaudeVisualizerCore
import SwiftUI
import TicToolsTheme

// One look for every Settings page (s120 readability pass; #65 macOS layout).
//
// The pages used to each carry their own header, toggle and note styles —
// 10pt captions, right-aligned tertiary details after a Spacer, a mix of mini
// switches, check circles and checkboxes. Everything here is the single shared
// vocabulary, laid out like macOS System Settings (#65): rows sit in a grouped
// box (`SettingsGroup`), label on the left and control on the right. There is
// ONE kind of switch row (whole row clickable, title over a plain-language
// detail, mini switch at the right edge), a navigation row that opens a detail
// page, a disclosure row that is collapsed by default, a label/control row,
// a plain note, a status line with a colored dot, a collapsed "Technical
// details" disclosure, and a small bordered action button. `.tertiary` is
// reserved for decoration (chevrons), never for text the owner has to read.

/// A section header: a readable title with an optional one-line note under it.
struct SettingsSectionHeader: View {
    let title: String
    var note: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(VisualizerLocalization.text(title))
                .themedText(.heading, standard: .sectionTitle)
                .foregroundStyle(.primary)
            if let note, !note.isEmpty {
                Text(VisualizerLocalization.text(note))
                    .themedText(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A plain status: colored dot plus words ("Running", "Off", "Can't reach").
struct SettingsStatus: Equatable {
    enum Tone: Equatable { case good, warning, problem, off }

    let text: String
    let tone: Tone
    /// Raw technical detail (an error string, a port), shown only as a tooltip.
    var help: String? = nil

    var tint: Color {
        switch tone {
        case .good: return .green
        case .warning: return .orange
        case .problem: return .red
        case .off: return .secondary
        }
    }

    /// The kit's semantic tone: its own colour per theme and its own shape
    /// (disc, cross, triangle, ring), never the accent.
    var statusTone: StatusTone {
        switch tone {
        case .good: return .good
        case .warning: return .warning
        case .problem: return .problem
        case .off: return .off
        }
    }
}

struct SettingsStatusLine: View {
    let status: SettingsStatus

    var body: some View {
        HStack(spacing: 5) {
            StatusIndicator(status.statusTone)
            Text(VisualizerLocalization.text(status.text))
                .font(.caption)
                .foregroundStyle(status.tone == .off ? Color.secondary : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .help(status.help ?? "")
        .accessibilityElement(children: .combine)
    }
}

/// The one switch row. The mini switch is decoration inside a full-width
/// button, so the whole comfortably padded row is the hit target. Label on
/// the left, switch on the right, as in System Settings (#65).
struct SettingsSwitchRow: View {
    let title: String
    var detail: String? = nil
    var status: SettingsStatus? = nil
    var icon: String? = nil
    let isOn: Binding<Bool>
    /// Spoken name, when it must differ from the visible title.
    var accessibilityName: String? = nil
    var onValue = String(localized: "On", bundle: VisualizerLocalization.bundle)
    var offValue = String(localized: "Off", bundle: VisualizerLocalization.bundle)

    var body: some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(alignment: .center, spacing: 10) {
                if let icon {
                    SettingsRowIcon(name: icon)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(VisualizerLocalization.text(title))
                        .themedText(.label)
                        .foregroundStyle(.primary)
                    if let detail, !detail.isEmpty {
                        Text(VisualizerLocalization.text(detail))
                            .themedText(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let status {
                        SettingsStatusLine(status: status)
                            .padding(.top, 1)
                    }
                }
                Spacer(minLength: 8)
                // No label: the kit's Retro switch draws its label beside it
                // (it does not read `labelsHidden`); the row's text is the label.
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
        .accessibilityLabel(accessibilityName ?? title)
        .accessibilityHint(detail ?? "")
        .accessibilityValue(isOn.wrappedValue ? onValue : offValue)
    }
}

/// A plain explanatory line: readable size, secondary color, wraps.
struct SettingsNote: View {
    @Environment(\.visualTheme) private var theme
    let text: String
    var tint: Color? = nil

    init(_ text: String, tint: Color? = nil) {
        self.text = text
        self.tint = tint
    }

    var body: some View {
        // The kit's caption role (muted monospace in Retro, caption secondary
        // in Standard) unless the note carries a status tint.
        Text(VisualizerLocalization.text(text))
            .font(theme.isRetro ? .system(.caption, design: .monospaced) : .caption)
            .foregroundStyle(tint.map { AnyShapeStyle($0) }
                             ?? (theme.isRetro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary)))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Everything an owner does not need day to day, collapsed by default.
struct SettingsDetailsDisclosure<Content: View>: View {
    @Environment(\.visualTheme) private var theme
    var title = String(localized: "Technical details", bundle: VisualizerLocalization.bundle)
    @ViewBuilder var content: () -> Content
    @State private var isExpanded = false

    // Not a `DisclosureGroup`: on macOS its only hit target is the tiny
    // arrow. The whole header row is the button, like every other row.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                        .frame(width: 8)
                    Text(VisualizerLocalization.text(title))
                        .themedText(.caption)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? VisualizerLocalization.format("Hide %@", VisualizerLocalization.argument(title.lowercased())) : VisualizerLocalization.format("Show %@", VisualizerLocalization.argument(title.lowercased())))

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    content()
                }
                .font(theme.isRetro ? .system(.caption, design: .monospaced) : .caption)
                .foregroundStyle(theme.isRetro ? AnyShapeStyle(CRTPalette.muted) : AnyShapeStyle(.secondary))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 14)
                .padding(.top, 4)
            }
        }
    }
}

// MARK: - Grouped rows (#65)

/// The small secondary glyph at a row's leading edge.
struct SettingsRowIcon: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(width: 18)
            .accessibilityHidden(true)
    }
}

/// A System Settings-style group: an optional header above one inset box of
/// rows. Rows are separated with `SettingsRowDivider()`. Retro draws the box as
/// its square raised panel; Standard as a soft rounded surface. Both are
/// values on unconditional modifiers, so switching theme never rebuilds rows.
struct SettingsGroup<Content: View>: View {
    var title: String? = nil
    var note: String? = nil
    @ViewBuilder var content: () -> Content
    @Environment(\.visualTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                SettingsSectionHeader(title: title, note: note)
                    .padding(.horizontal, 2)
            } else if let note {
                SettingsNote(note)
                    .padding(.horizontal, 2)
            }
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            // The kit's group padding (its Appearance group sits among these):
            // rows pad themselves 7–8pt, so text sits ~14pt from every edge.
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: theme.isRetro ? 0 : 8, style: .continuous)
                    .fill(theme.isRetro ? CRTPalette.panel : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: theme.isRetro ? 0 : 8, style: .continuous)
                    .strokeBorder(theme.isRetro ? CRTPalette.line : Color.primary.opacity(0.08), lineWidth: 1)
            )
        }
    }
}

/// The hairline between two rows of a group.
struct SettingsRowDivider: View {
    var body: some View { Divider() }
}

/// A row that opens a detail page: label (and detail) on the left, the current
/// state on the right, then a chevron. The whole row is the button. When the
/// state does not fit beside the label it moves under it, so the label never
/// wraps to a word per line.
struct SettingsNavigationRow: View {
    let title: String
    var detail: String? = nil
    var icon: String? = nil
    var status: SettingsStatus? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                if let icon {
                    SettingsRowIcon(name: icon)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 8) {
                        labels(fixed: true)
                        Spacer(minLength: 8)
                        if let status {
                            SettingsStatusLine(status: status).fixedSize()
                        }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        labels(fixed: false)
                        if let status {
                            SettingsStatusLine(status: status)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(status?.text ?? "")
        .accessibilityHint(detail ?? "")
    }

    private func labels(fixed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(VisualizerLocalization.text(title))
                .themedText(.label)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: fixed, vertical: true)
            if let detail, !detail.isEmpty {
                Text(VisualizerLocalization.text(detail))
                    .themedText(.caption)
                    .fixedSize(horizontal: fixed, vertical: true)
            }
        }
    }
}

private struct SettingsDisclosuresExpandedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Opens every `SettingsDisclosureRow` below; for render tests only.
    var settingsDisclosuresExpanded: Bool {
        get { self[SettingsDisclosuresExpandedKey.self] }
        set { self[SettingsDisclosuresExpandedKey.self] = newValue }
    }
}

/// A row that expands in place. Collapsed by default (#65: "stuff that comes
/// collapsed that we can expand"); the summary on the right says what is
/// inside, so the owner rarely needs to open it. Not a `DisclosureGroup`: on
/// macOS its only hit target is the tiny arrow.
struct SettingsDisclosureRow<Content: View>: View {
    let title: String
    var detail: String? = nil
    var icon: String? = nil
    var summary: String? = nil
    var initiallyExpanded = false
    @ViewBuilder var content: () -> Content
    @State private var isExpanded: Bool?
    /// Render tests open every row to show what is inside; the app never sets it.
    @Environment(\.settingsDisclosuresExpanded) private var allExpanded

    private var expanded: Bool { isExpanded ?? (initiallyExpanded || allExpanded) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.15)) { isExpanded = !expanded }
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    if let icon {
                        SettingsRowIcon(name: icon)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 8) {
                            labels(fixed: true)
                            Spacer(minLength: 8)
                            if let summary {
                                Text(VisualizerLocalization.text(summary))
                                    .themedText(.caption)
                                    .fixedSize()
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            labels(fixed: false)
                            if let summary {
                                Text(VisualizerLocalization.text(summary))
                                    .themedText(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(summary ?? "")
            .accessibilityHint(expanded ? String(localized: "Collapse", bundle: VisualizerLocalization.bundle) : String(localized: "Expand", bundle: VisualizerLocalization.bundle))

            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, icon == nil ? 12 : 28)
                .padding(.bottom, 6)
            }
        }
    }

    private func labels(fixed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(VisualizerLocalization.text(title))
                .themedText(.label)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: fixed, vertical: true)
            if let detail, !detail.isEmpty {
                Text(VisualizerLocalization.text(detail))
                    .themedText(.caption)
                    .fixedSize(horizontal: fixed, vertical: true)
            }
        }
    }
}

/// Label (and detail) on the left, any control on the right: pickers, buttons.
/// A control that does not fit beside the label at its natural width moves
/// under the label instead, so a label never wraps to a word per line and a
/// control is never squeezed (#209).
///
/// Moving down is not enough for a menu: it keeps its natural width, so a
/// long choice drew past the page. A menu takes the `stacked` form and passes
/// it on as `allowsCompression`: natural width beside the label, at most the
/// row's width under it.
struct SettingsControlRow<Control: View>: View {
    private let title: String
    private let detail: String?
    private let icon: String?
    private let control: (_ stacked: Bool) -> Control

    init(title: String, detail: String? = nil, icon: String? = nil,
         @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.detail = detail
        self.icon = icon
        self.control = { _ in control() }
    }

    init(title: String, detail: String? = nil, icon: String? = nil,
         @ViewBuilder control: @escaping (_ stacked: Bool) -> Control) {
        self.title = title
        self.detail = detail
        self.icon = icon
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let icon {
                SettingsRowIcon(name: icon)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 10) {
                    labels(fixed: true)
                    Spacer(minLength: 8)
                    control(false)
                        .fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 6) {
                    labels(fixed: false)
                    control(true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
    }

    private func labels(fixed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(VisualizerLocalization.text(title))
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: fixed, vertical: true)
            if let detail, !detail.isEmpty {
                Text(VisualizerLocalization.text(detail))
                    .themedText(.caption)
                    .fixedSize(horizontal: fixed, vertical: true)
            }
        }
    }
}

/// A value under its label, full width: addresses, paths and other values
/// too long to share a line with their label.
struct SettingsValueRow: View {
    let title: String
    let value: String
    var tint: Color? = nil

    var body: some View {
        SettingsControlRow(title: title) {
            Text(value)
                .font(.callout)
                .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
                .textSelection(.enabled)
                .multilineTextAlignment(.leading)
        }
    }
}

/// The collapsed guide at the bottom of a page (#209): longer help, one
/// disclosure row per topic, closed until opened.
struct SettingsGuide: View {
    let topics: [(title: String, text: String)]

    var body: some View {
        SettingsGroup {
            ForEach(Array(topics.enumerated()), id: \.offset) { index, topic in
                if index > 0 { SettingsRowDivider() }
                SettingsDisclosureRow(title: topic.title, icon: index == 0 ? "questionmark.circle" : nil) {
                    SettingsNote(topic.text)
                        .padding(.vertical, 4)
                }
            }
        }
    }
}

/// The settings window's fixed geometry. The window is 520 points wide
/// (`DetailWindowView`); a page gets what the sidebar leaves.
enum SettingsLayout {
    static let windowWidth: CGFloat = 520
    static let sidebarWidth: CGFloat = 166
    static let pagePadding: CGFloat = 14
    /// The width a page lays out in: window, minus sidebar, divider and padding.
    static var pageWidth: CGFloat { windowWidth - sidebarWidth - 1 - 2 * pagePadding }
}

/// The way back from a detail page to its list: the whole row is the button.
struct SettingsBackRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left")
                    .font(.caption)
                    .frame(width: 14)
                Text(VisualizerLocalization.text(title))
                    .font(.callout)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(VisualizerLocalization.format("Back to %@", VisualizerLocalization.argument(title)))
        .accessibilityLabel(VisualizerLocalization.format("Back to %@", VisualizerLocalization.argument(title)))
    }
}

extension View {
    /// Real, small buttons for actions ("Open", "Save", "Set address…"): the
    /// kit's square CRT button in Retro, the native bordered button in
    /// Standard. Always their natural width: squeezed beside a long label, the
    /// wide Retro font truncated them ("Clear usage histo…"); the label wraps instead.
    func settingsActionButton() -> some View {
        buttonStyle(.themed).controlSize(.small).fixedSize()
    }
}
