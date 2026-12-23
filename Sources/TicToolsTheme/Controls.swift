import AppKit
import SwiftUI

// MARK: - Retro controls
//
// Every control here is the real native control in Standard. In Retro there
// is no native-looking leftover: switches, menus, segmented controls, fields,
// sliders and meters are square pixel panels with the accent as the active
// chrome. Two patterns keep identity across a theme switch:
//
// - Pickers, sliders and meters keep the native control IN PLACE in both
//   themes (invisible, disabled and hidden from VoiceOver in Retro, so the
//   layout and its state never change) and draw the Retro control over it
//   (Visualizer round 3, `ThemedMenuPicker`).
// - Leaf styles (switch, text field) pick their body inside the style, like
//   `ThemedButtonStyle`: the value lives in the binding, so nothing is lost.

// MARK: Switch

/// Retro: a square pixel switch — accent track and knob when on, a grey knob
/// on the bare panel when off, and a pixel "I" (on) or "O" (off) in the
/// track's empty side, so the state never rests on colour or knob position
/// alone. Disabled never shows the accent (a disabled switch must not read as
/// active), but on and off stay plain to tell apart: a filled grey track with
/// a light knob and "I", against an empty track with a dim knob and "O".
/// Standard: the native switch.
public struct ThemedToggleStyle: ToggleStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        ThemedSwitch(configuration: configuration)
    }
}

public extension ToggleStyle where Self == ThemedToggleStyle {
    /// Retro pixel switch; native switch in Standard.
    static var themedSwitch: ThemedToggleStyle { ThemedToggleStyle() }
}

private struct ThemedSwitch: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    let configuration: ToggleStyleConfiguration

    var body: some View {
        if theme.isRetro {
            HStack(spacing: 8) {
                configuration.label
                PixelSwitch(isOn: configuration.isOn, enabled: isEnabled,
                            small: controlSize == .small || controlSize == .mini)
            }
            .contentShape(Rectangle())
            .onTapGesture { if isEnabled { configuration.isOn.toggle() } }
            .focusable(isEnabled)
            .onKeyPress(.space) { configuration.isOn.toggle(); return .handled }
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
            }
        } else {
            // A real Toggle, so the native switch reads its environment
            // (control size, tint) like any other.
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}

/// The switch artwork alone (also used by the settings rows).
struct PixelSwitch: View {
    @Environment(\.ticToolsBrand) private var brand
    let isOn: Bool
    let enabled: Bool
    var small = false

    var body: some View {
        let w: CGFloat = small ? 24 : 30, h: CGFloat = small ? 12 : 16
        let inset: CGFloat = 2, knob = h - 2 * inset
        let accent = brand.accentColor
        let lit = isOn && enabled
        let track: Color = lit ? accent.opacity(0.28) : (isOn ? CRTPalette.dim.opacity(0.38) : CRTPalette.panel)
        let border: Color = lit ? accent : (isOn ? CRTPalette.dim : CRTPalette.controlLine.opacity(enabled ? 1 : 0.7))
        let knobFill: Color = lit ? accent : (isOn ? CRTPalette.muted : CRTPalette.dim.opacity(enabled ? 1 : 0.55))
        let mark: Color = lit ? accent : (isOn ? CRTPalette.muted : CRTPalette.dim.opacity(enabled ? 1 : 0.7))
        ZStack(alignment: isOn ? .trailing : .leading) {
            Rectangle()
                .fill(track)
                .overlay(Rectangle().strokeBorder(border, lineWidth: 1))
            // "I" / "O" in the empty half, centred between the edge and the knob.
            SwitchStateMark(on: isOn, small: small)
                .fill(mark)
                .frame(width: w - knob - 2 * inset, height: h - 2 * inset)
                .frame(maxWidth: .infinity, alignment: isOn ? .leading : .trailing)
                .padding(.horizontal, inset)
            Rectangle()
                .fill(knobFill)
                .overlay(alignment: .top) {
                    // One-pixel highlight on the knob's top edge.
                    Rectangle().fill(Color.white.opacity(lit ? 0.35 : 0.18)).frame(height: 1)
                }
                .frame(width: knob, height: knob)
                .padding(inset)
        }
        .frame(width: w, height: h)
        .shadow(color: lit ? accent.opacity(0.45) : .clear, radius: 3)
        .accessibilityHidden(true)
    }
}

/// The switch's state mark, centred in its rect: a 1×(4|6) pixel bar for on,
/// a (4|5)-pixel square ring for off (macOS's "I" / "O" switch labels).
struct SwitchStateMark: Shape {
    let on: Bool
    let small: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if on {
            let barHeight: CGFloat = small ? 4 : 6
            path.addRect(CGRect(x: (rect.midX - 0.5).rounded(.down), y: (rect.midY - barHeight / 2).rounded(.down),
                                width: 1, height: barHeight))
        } else {
            let side: CGFloat = small ? 4 : 6
            let x = (rect.midX - side / 2).rounded(.down), y = (rect.midY - side / 2).rounded(.down)
            path.addRect(CGRect(x: x, y: y, width: side, height: 1))
            path.addRect(CGRect(x: x, y: y + side - 1, width: side, height: 1))
            path.addRect(CGRect(x: x, y: y + 1, width: 1, height: side - 2))
            path.addRect(CGRect(x: x + side - 1, y: y + 1, width: 1, height: side - 2))
        }
        return path
    }
}

// MARK: Menu picker

/// A menu picker that wears the active skin (Visualizer round 3). Standard
/// draws exactly the native menu picker. Retro keeps that picker in place,
/// invisible, and draws over it a square pixel button (accent pixel chevron —
/// readable on every accent, including yellow) that opens a square panel of
/// choices with an accent hairline and highlighted row.
///
/// #203: a list longer than `ThemedMenuMetrics.searchThreshold` opens the
/// themed panel in both themes (a native menu of hundreds of entries runs off
/// the screen and cannot be searched): it scrolls inside the window, shows at
/// most a dozen or so rows and has a search field. Short Standard lists stay
/// the native menu, unchanged.
///
/// Keyboard: Space, Return or Down opens it; Up/Down move; Return (or Space
/// before any search) chooses; typing searches a long list; Escape clears the
/// search, then closes; a click elsewhere closes it. VoiceOver reads a short
/// list as the native pop-up button and a long one as an adjustable button
/// whose rows are buttons. Only one is open at a time when several share
/// `openMenu`. A nonactivating child panel escapes ancestor stacking/clipping
/// and opens above the button when the sheet/window has no room below it.
public struct ThemedMenuPicker<Value: Hashable>: View {
    private let title: String
    @Binding private var selection: Value
    private let options: [(value: Value, label: String)]
    private let sharedOpen: Binding<String?>?
    // Local vendored-kit extension; reconcile with the shared theme kit on update.
    private let allowsCompression: Bool
    /// #203 (local extension): the label the control is sized for, so it
    /// keeps its width when its list changes (a filtered list).
    private let widthLabel: String?
    private let alwaysSearchable: Bool

    @Environment(\.visualTheme) private var theme
    @State private var nativeWidth: CGFloat = 0
    @State private var localOpen: String?

    public init(_ title: String, selection: Binding<Value>, options: [(value: Value, label: String)],
                openMenu: Binding<String?>? = nil, allowsCompression: Bool = false, widthLabel: String? = nil,
                alwaysSearchable: Bool = false) {
        self.title = title
        self._selection = selection
        self.options = options
        self.sharedOpen = openMenu
        self.allowsCompression = allowsCompression
        self.widthLabel = widthLabel
        self.alwaysSearchable = alwaysSearchable
    }

    private var openMenu: Binding<String?> {
        sharedOpen ?? Binding(get: { localOpen }, set: { localOpen = $0 })
    }

    public var body: some View {
        let retro = theme.isRetro
        let long = alwaysSearchable || options.count > ThemedMenuMetrics.searchThreshold
        let themed = retro || long
        ZStack(alignment: .leading) {
            nativePicker(long ? sizingOptions : options)
                .modifier(MenuStableWidth(label: widthLabel, compress: allowsCompression))
                .opacity(themed ? 0 : 1)
                .allowsHitTesting(!themed)
                .disabled(themed)
                .accessibilityHidden(themed)
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { nativeWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in nativeWidth = width }
                })
            if themed {
                RetroMenuButton(title: title, selection: $selection, options: options, openMenu: openMenu,
                                minWidth: nativeWidth, allowsCompression: allowsCompression,
                                style: retro ? .retro : .standard, searchable: long)
                    .modifier(MenuAccessibility(long: long, native: nativePicker(options)))
            }
        }
        .onChange(of: retro) { _, _ in
            if openMenu.wrappedValue == title { openMenu.wrappedValue = nil }
        }
    }

    /// A long list's hidden native picker only keeps the layout: the current
    /// choice and the longest label (a native popup is as wide as its widest
    /// item), not hundreds of menu items rebuilt on every update.
    private var sizingOptions: [(value: Value, label: String)] {
        var kept = options.filter { $0.value == selection }.prefix(1).map { $0 }
        if let widest = options.max(by: { $0.label.count < $1.label.count }), widest.value != kept.first?.value {
            kept.append(widest)
        }
        return kept
    }

    private func nativePicker(_ list: [(value: Value, label: String)]) -> some View {
        Picker(title, selection: $selection) {
            ForEach(list.indices, id: \.self) { index in
                Text(list[index].label)
                    .modifier(MenuLabelCompression(enabled: allowsCompression, label: list[index].label))
                    .tag(list[index].value)
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .modifier(MenuWidthCompression(enabled: allowsCompression))
        .modifier(MenuLabelCompression(enabled: allowsCompression,
            label: options.first(where: { $0.value == selection })?.label ?? "—"))
    }
}

/// #203: the footprint of a menu sized for `label` (or its own, if wider),
/// so a list that changes with another control never moves its neighbours.
private struct MenuStableWidth: ViewModifier {
    let label: String?
    let compress: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if let label {
            MenuWidestChild {
                Picker("", selection: .constant(0)) { Text(label).tag(0) }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .modifier(MenuWidthCompression(enabled: compress))
                    .hidden()
                    .accessibilityHidden(true)
                content.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            content
        }
    }
}

/// As wide as its widest child wants (never wider than offered); every child
/// is placed at that width.
private struct MenuWidestChild: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let natural = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let width = min(natural, max(0, proposal.width ?? natural))
        let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
        }
    }
}

/// A short list reads as the native pop-up button. A long one is the themed
/// button itself (adjustable, its value the current choice); its open rows are
/// buttons of their own.
private struct MenuAccessibility<Native: View>: ViewModifier {
    let long: Bool
    let native: Native

    @ViewBuilder func body(content: Content) -> some View {
        if long {
            content
        } else {
            content.accessibilityRepresentation { native }
        }
    }
}

/// Preserve the old ideal width (including native menu chrome) until the
/// parent actually proposes less room. A flexible frame alone expands short menus.
private struct MenuNaturalWidth: Layout {
    var minWidth: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(.unspecified)
        let natural = min(max(minWidth, ideal.width), ThemedMenuMetrics.maximumWidth)
        let width = min(natural, max(0, proposal.width ?? natural))
        let height = child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

private struct MenuWidthCompression: ViewModifier {
    let enabled: Bool
    var minWidth: CGFloat = 0

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            MenuNaturalWidth(minWidth: minWidth) {
                content.fixedSize(horizontal: false, vertical: true)
            }
        } else {
            content.fixedSize()
        }
    }
}

private struct MenuLabelCompression: ViewModifier {
    let enabled: Bool
    let label: String

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content.lineLimit(1).truncationMode(.middle).help(label)
        } else {
            content
        }
    }
}

/// The button of a themed menu: the Retro pixel button, or (for a long
/// Standard list) a button drawn like the native pop-up button. The open
/// list is `RetroMenuPresentation`.
private struct RetroMenuButton<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    @Binding var openMenu: String?
    var minWidth: CGFloat = 0
    var allowsCompression = false
    var style: ThemedMenuStyle = .retro
    var searchable = false

    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.ticToolsMenuPreviewOpen) private var previewOpen
    @State private var hovering = false
    @State private var buttonHeight: CGFloat = 0

    private var isOpen: Bool { openMenu == title || previewOpen }
    private var selectedIndex: Int? { options.firstIndex { $0.value == selection } }
    private var selectedLabel: String { selectedIndex.map { options[$0].label } ?? "—" }
    private var small: Bool { controlSize == .small || controlSize == .mini }
    private var font: Font { small ? .caption : .callout }
    private var retro: Bool { style == .retro }

    private var configuration: ThemedMenuConfiguration {
        ThemedMenuConfiguration(labels: options.map(\.label), selectedIndex: selectedIndex, searchable: searchable,
                                style: style, small: small, accent: retro ? brand.accentColor : .accentColor)
    }

    var body: some View {
        let accent = brand.accentColor
        Button(action: toggle) {
            HStack(spacing: retro ? 8 : 4) {
                Text(selectedLabel)
                    .font(retro ? font : .system(size: small ? 11 : 13))
                    .foregroundStyle(isEnabled ? Color.primary : (retro ? CRTPalette.dim : Color.secondary))
                    .lineLimit(1)
                    .modifier(MenuLabelCompression(enabled: allowsCompression, label: selectedLabel))
                    .fixedSize(horizontal: !allowsCompression, vertical: true)
                Spacer(minLength: 0)
                if retro {
                    PixelChevron(open: isOpen)
                        .fill(isEnabled ? accent : CRTPalette.dim)
                        .frame(width: 7, height: 4)
                } else {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: small ? 7 : 9, weight: .bold))
                        .foregroundStyle(isEnabled ? Color.secondary : Color.secondary.opacity(0.5))
                }
            }
            .padding(.leading, retro ? 8 : 7)
            .padding(.trailing, retro ? 8 : 5)
            .padding(.vertical, retro ? (small ? 3 : 4) : (small ? 2 : 3))
            .frame(minWidth: allowsCompression ? nil : minWidth)
            .background(buttonBackground(accent: accent))
            .overlay(buttonBorder(accent: accent))
            .shadow(color: accent.opacity(retro && isOpen ? 0.45 : 0), radius: 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(MenuWidthCompression(enabled: allowsCompression, minWidth: minWidth))
        .onHover { hovering = $0 && isEnabled }
        .onKeyPress(.downArrow) {
            if !isOpen { open() }
            return .handled
        }
        .help(allowsCompression ? selectedLabel : title)
        .accessibilityLabel(title)
        .accessibilityValue(selectedLabel)
        .accessibilityAdjustableAction { direction in
            guard isEnabled, !options.isEmpty else { return }
            let current = selectedIndex ?? 0
            let next = direction == .increment ? min(options.count - 1, current + 1) : max(0, current - 1)
            selection = options[next].value
        }
        .background(GeometryReader { proxy in
            Color.clear
                .onAppear { buttonHeight = proxy.size.height }
                .onChange(of: proxy.size.height) { _, height in buttonHeight = height }
        })
        .overlay(alignment: .topLeading) {
            // The headless style-sheet artwork is not an interactive menu.
            if previewOpen {
                previewPanel.offset(y: max(buttonHeight, small ? 20 : 24) + ThemedMenuMetrics.gap)
            }
        }
        .background {
            RetroMenuPresentation(title: title, isPresented: isOpen && !previewOpen && isEnabled,
                                  configuration: configuration,
                                  onChoose: choose, onDismiss: { openMenu = nil })
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled, openMenu == title { openMenu = nil }
        }
        .onDisappear { if openMenu == title { openMenu = nil } }
    }

    @ViewBuilder private func buttonBackground(accent: Color) -> some View {
        if retro {
            Rectangle().fill(isOpen ? accent.opacity(0.14) : CRTPalette.panel)
        } else {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color(nsColor: .controlColor))
                .shadow(color: .black.opacity(0.2), radius: 0.5, y: 0.5)
        }
    }

    @ViewBuilder private func buttonBorder(accent: Color) -> some View {
        if retro {
            Rectangle().strokeBorder(isOpen || hovering ? accent : CRTPalette.controlLine, lineWidth: 1)
        } else {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(isOpen ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: isOpen ? 1 : 0.5)
        }
    }

    /// The SPI artwork: the production panel, drawn in place.
    private var previewPanel: some View {
        let configuration = self.configuration
        let model = ThemedMenuModel()
        model.setLabels(configuration.labels)
        model.searchable = configuration.searchable
        model.style = configuration.style
        model.small = configuration.small
        model.accent = configuration.accent
        model.reset(selected: configuration.selectedIndex)
        model.highlighted = configuration.labels.isEmpty ? nil : min(1, configuration.labels.count - 1)
        let width = ThemedMenuMetrics.contentWidth(labels: configuration.labels, style: style, small: small,
                                                   searchable: searchable)
        return ThemedMenuPanel(model: model)
            .frame(width: width,
                   height: ThemedMenuMetrics.contentHeight(count: configuration.labels.count, small: small,
                                                           searchable: searchable))
    }

    private func toggle() {
        if isOpen { openMenu = nil } else { open() }
    }

    private func open() {
        guard isEnabled, !options.isEmpty else { return }
        openMenu = title
    }

    private func choose(_ index: Int) {
        guard isEnabled, options.indices.contains(index) else { return }
        selection = options[index].value
        openMenu = nil
    }
}

/// A down (closed) or up (open) chevron of square pixels, 7 wide, 4 high.
struct PixelChevron: Shape {
    var open = false
    /// Points right instead (a collapsed disclosure).
    var right = false

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if right {
            let unit = rect.height / 7
            for column in 0..<4 {
                let inset = CGFloat(column) * unit
                path.addRect(CGRect(x: rect.minX + inset, y: rect.minY + inset, width: unit,
                                    height: rect.height - 2 * inset))
            }
            return path
        }
        let unit = rect.width / 7
        for row in 0..<4 {
            let y = open ? rect.minY + CGFloat(3 - row) * unit : rect.minY + CGFloat(row) * unit
            path.addRect(CGRect(x: rect.minX + CGFloat(row) * unit, y: y, width: CGFloat(7 - 2 * row) * unit,
                                height: unit))
        }
        return path
    }
}

/// The chosen row's pixel arrow: a 4×7 right-pointing triangle.
struct PixelMarker: Shape {
    func path(in rect: CGRect) -> Path { PixelChevron(right: true).path(in: rect) }
}

// MARK: Segmented control

/// A segmented picker that wears the active skin. Standard: the native
/// segmented control. Retro: square pixel segments on the panel, hairline
/// dividers, the chosen segment lit in the accent with a pixel underline.
/// Left/Right move the choice when focused; VoiceOver reads the native control.
public struct ThemedSegmentedPicker<Value: Hashable>: View {
    private let title: String
    @Binding private var selection: Value
    private let options: [(value: Value, label: String)]

    @Environment(\.visualTheme) private var theme
    @State private var nativeWidth: CGFloat = 0

    public init(_ title: String, selection: Binding<Value>, options: [(value: Value, label: String)]) {
        self.title = title
        self._selection = selection
        self.options = options
    }

    public var body: some View {
        let retro = theme.isRetro
        ZStack(alignment: .leading) {
            nativePicker
                .opacity(retro ? 0 : 1)
                .allowsHitTesting(!retro)
                .disabled(retro)
                .accessibilityHidden(retro)
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { nativeWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in nativeWidth = width }
                })
            if retro {
                RetroSegments(selection: $selection, options: options, minWidth: nativeWidth)
                    .accessibilityRepresentation { nativePicker }
            }
        }
    }

    private var nativePicker: some View {
        Picker(title, selection: $selection) {
            ForEach(options.indices, id: \.self) { index in
                Text(options[index].label).tag(options[index].value)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(title)
    }
}

private struct RetroSegments<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    var minWidth: CGFloat = 0

    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.controlSize) private var controlSize
    @State private var hovered: Int?

    private var selectedIndex: Int? { options.firstIndex { $0.value == selection } }

    var body: some View {
        let accent = brand.accentColor
        let small = controlSize == .small || controlSize == .mini
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let chosen = index == selectedIndex
                Button {
                    selection = options[index].value
                } label: {
                    Text(options[index].label)
                        .font(small ? .caption : .callout)
                        .foregroundStyle(chosen ? Color.primary : CRTPalette.muted)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .padding(.vertical, small ? 3 : 4)
                        .frame(maxWidth: .infinity)
                        .background(chosen ? accent.opacity(0.24) : (hovered == index ? accent.opacity(0.08) : Color.clear))
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(accent).frame(height: 2).opacity(chosen ? 1 : 0)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in hovered = inside ? index : (hovered == index ? nil : hovered) }
                if index < options.count - 1 {
                    Rectangle().fill(CRTPalette.controlLine).frame(width: 1)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: minWidth)
        .background(CRTPalette.panel)
        .overlay(Rectangle().strokeBorder(CRTPalette.controlLine, lineWidth: 1))
        .fixedSize()
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
    }

    private func step(_ delta: Int) {
        guard !options.isEmpty else { return }
        let next = min(options.count - 1, max(0, (selectedIndex ?? 0) + delta))
        selection = options[next].value
    }
}

// MARK: Text field

/// Retro: a square field on the panel with the control hairline, monospaced
/// text, and the accent hairline + glow while it has focus. Disabled
/// (read-only) keeps its text readable — `muted` on the bare floor with a
/// dotted hairline, never faded out — and shows no accent. Standard: the
/// native rounded-border field. The text lives in the binding; a theme switch
/// keeps it (only keyboard focus may drop, and themes switch in Settings).
public struct ThemedTextFieldStyle: @preconcurrency TextFieldStyle {
    public init() {}

    @MainActor public func _body(configuration: TextField<Self._Label>) -> some View {
        ThemedTextFieldBody(field: configuration)
    }
}

public extension TextFieldStyle where Self == ThemedTextFieldStyle {
    /// Retro square CRT field; native rounded-border field in Standard.
    static var themed: ThemedTextFieldStyle { ThemedTextFieldStyle() }
}

private struct ThemedTextFieldBody: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.ticToolsFieldPreviewFocused) private var previewFocused
    @FocusState private var focused: Bool
    let field: TextField<ThemedTextFieldStyle._Label>

    var body: some View {
        if theme.isRetro {
            let lit = (focused || previewFocused) && isEnabled
            field
                .textFieldStyle(.plain)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(isEnabled ? Color.primary : CRTPalette.muted)
                .focused($focused)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(isEnabled ? CRTPalette.panel : Color.clear)
                .overlay(Rectangle().strokeBorder(lit ? brand.accentColor : CRTPalette.controlLine,
                                                  style: StrokeStyle(lineWidth: 1, dash: isEnabled ? [] : [2, 2])))
                .shadow(color: lit ? brand.accentColor.opacity(0.4) : .clear, radius: 4)
        } else {
            field.textFieldStyle(.roundedBorder)
        }
    }
}

// MARK: Slider

/// Standard: the native slider. Retro: a block-segment track (the meters'
/// 3pt-lit / 1pt-gap blocks) lit in the accent up to a square thumb.
public struct ThemedSlider: View {
    private let title: String
    @Binding private var value: Double
    private let range: ClosedRange<Double>

    @Environment(\.visualTheme) private var theme

    public init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double> = 0...1) {
        self.title = title
        self._value = value
        self.range = range
    }

    public var body: some View {
        let retro = theme.isRetro
        ZStack {
            native
                .opacity(retro ? 0 : 1)
                .allowsHitTesting(!retro)
                .disabled(retro)
                .accessibilityHidden(retro)
            if retro {
                RetroSlider(value: $value, range: range)
                    .accessibilityRepresentation { native }
            }
        }
    }

    private var native: some View {
        Slider(value: $value, in: range) { Text(title) }.labelsHidden()
    }
}

private struct RetroSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let accent = isEnabled ? brand.accentColor : CRTPalette.dim
        GeometryReader { proxy in
            let span = range.upperBound - range.lowerBound
            let fraction = span > 0 ? min(max((value - range.lowerBound) / span, 0), 1) : 0
            let thumbWidth: CGFloat = 6
            let travel = max(proxy.size.width - thumbWidth, 1)
            let thumbX = (travel * fraction).rounded()
            ZStack(alignment: .leading) {
                BlockMeterShape(gapsOnly: false)
                    .fill(Color.secondary.opacity(0.22))
                    .frame(height: 6)
                BlockMeterShape(gapsOnly: false)
                    .fill(accent)
                    .frame(width: thumbX + thumbWidth / 2, height: 6)
                    .shadow(color: accent.opacity(0.6), radius: 3)
                Rectangle()
                    .fill(CRTPalette.overlay)
                    .overlay(Rectangle().strokeBorder(accent, lineWidth: 1))
                    .overlay(Rectangle().fill(accent).frame(width: 2, height: 6))
                    .frame(width: thumbWidth, height: 14)
                    .offset(x: thumbX)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                guard isEnabled else { return }
                let f = min(max((drag.location.x - thumbWidth / 2) / travel, 0), 1)
                value = range.lowerBound + span * Double(f)
            })
        }
        .frame(height: 16)
        .focusable(isEnabled)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { nudge(-1); return .handled }
        .onKeyPress(.rightArrow) { nudge(1); return .handled }
    }

    private func nudge(_ direction: Double) {
        let step = (range.upperBound - range.lowerBound) / 20
        value = min(max(value + direction * step, range.lowerBound), range.upperBound)
    }
}

// MARK: Meter / progress

/// Block segments: 3pt lit, 1pt dark, across the rect (the web skin's block
/// meters, Visualizer s127).
struct BlockMeterShape: Shape {
    var gapsOnly = false

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX
        while x < rect.maxX {
            path.addRect(CGRect(x: x, y: rect.minY, width: min(3, rect.maxX - x), height: rect.height))
            x += 4
        }
        return path
    }
}

/// A progress / level bar. Standard: the native `ProgressView`, untouched.
/// Retro: hides it (it keeps its slot and accessibility value) under square
/// block segments in `tint` with a soft bloom in the same colour. `tint`
/// defaults to the accent; pass a `StatusTone` colour for a severity meter
/// (a meter's colour is its channel, never swapped for the accent).
public struct ThemedMeter: View {
    @Environment(\.visualTheme) private var theme
    @Environment(\.ticToolsBrand) private var brand
    @Environment(\.controlActiveState) private var controlActiveState
    private let value: Double
    private let tint: Color?

    public init(value: Double, tint: Color? = nil) {
        self.value = value
        self.tint = tint
    }

    public var body: some View {
        let retro = theme.isRetro
        let color = tint ?? (retro ? brand.accentColor : Color.accentColor)
        ProgressView(value: min(max(value, 0), 1))
            .modifier(OptionalTint(color: tint))
            .opacity(retro ? 0 : 1)
            .overlay {
                if retro {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.secondary.opacity(0.2))
                            BlockMeterShape()
                                .fill(color)
                                .frame(width: proxy.size.width * CGFloat(min(max(value, 0), 1)))
                                .shadow(color: color.opacity(0.7), radius: 3)
                        }
                    }
                    .frame(height: 5)
                }
            }
    }
}

/// `.tint(color)` only when there is one: `.tint(nil)` would drop the
/// root's tint (the app's colour) for the system accent. `color` is fixed
/// per call site, so the branch never flips at run time.
struct OptionalTint: ViewModifier {
    let color: Color?

    func body(content: Content) -> some View {
        if let color { content.tint(color) } else { content }
    }
}

// MARK: - Render hooks

private struct MenuPreviewOpenKey: EnvironmentKey { static let defaultValue = false }
private struct FieldPreviewFocusedKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Render hook: draws every Retro menu picker below it open (the style
    /// sheet), with the second row highlighted.
    @_spi(Rendering) public var ticToolsMenuPreviewOpen: Bool {
        get { self[MenuPreviewOpenKey.self] }
        set { self[MenuPreviewOpenKey.self] = newValue }
    }

    /// Render hook: draws every Retro themed text field below it focused.
    @_spi(Rendering) public var ticToolsFieldPreviewFocused: Bool {
        get { self[FieldPreviewFocusedKey.self] }
        set { self[FieldPreviewFocusedKey.self] = newValue }
    }
}
