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
/// state on the right, then a chevron. The whole row is the button.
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
                VStack(alignment: .leading, spacing: 2) {
                    Text(VisualizerLocalization.text(title))
                        .themedText(.label)
                        .foregroundStyle(.primary)
                    if let detail, !detail.isEmpty {
                        Text(VisualizerLocalization.text(detail))
                            .themedText(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if let status {
                    SettingsStatusLine(status: status)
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

    private var expanded: Bool { isExpanded ?? initiallyExpanded }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.15)) { isExpanded = !expanded }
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
                    }
                    Spacer(minLength: 8)
                    if let summary {
                        Text(summary)
                            .themedText(.caption)
                            .multilineTextAlignment(.trailing)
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
}

/// Label (and detail) on the left, any control on the right: pickers, buttons.
struct SettingsControlRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    var icon: String? = nil
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let icon {
                SettingsRowIcon(name: icon)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(VisualizerLocalization.text(title))
                    .font(.callout)
                    .foregroundStyle(.primary)
                if let detail, !detail.isEmpty {
                    Text(VisualizerLocalization.text(detail))
                        .themedText(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
    }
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
