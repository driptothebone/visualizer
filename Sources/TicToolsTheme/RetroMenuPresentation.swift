import AppKit
import Observation
import SwiftUI

// MARK: - Themed menu panel (#203)
//
// The open list of `ThemedMenuPicker`: a separate, nonactivating child window,
// so a SettingsGroup, ScrollView or sheet never clips or stacks it.
//
// #203: the panel used to receive a new root view on every SwiftUI update and
// to measure and re-frame itself from the anchor's `layout()`. With hundreds
// of rows that re-dirtied the panel's constraints inside its own layout pass
// until AppKit raised "more Update Constraints passes than views" and quit the
// app. Now the hosting view's root never changes: it observes one model, which
// changes only when the list, the choice or the style really change, always
// outside a layout pass. Rows are lazy. The frame is computed when the menu
// opens, when its list changes and when the window moves or resizes; never
// from layout.

/// What the panel looks like: the Retro pixel panel, or Standard's own menu look
/// (used when a Standard list is too long for a native menu).
enum ThemedMenuStyle: Equatable, Sendable {
    case retro, standard
}

/// The panel's fixed geometry. Rows have a fixed height, so the panel's size
/// is known without measuring the SwiftUI content.
enum ThemedMenuMetrics {
    /// A list with more entries than this gets a search field; in Standard it
    /// opens the themed panel instead of a native menu.
    static let searchThreshold = 12
    /// The most rows shown at once; the rest scroll.
    static let visibleRows = 13
    /// The widest the panel grows for long names (they truncate in the middle).
    static let maximumWidth: CGFloat = 460
    /// The narrowest a searchable panel gets, so the field has room to type.
    static let searchMinimumWidth: CGFloat = 220
    static let verticalPadding: CGFloat = 4
    static let gap: CGFloat = 3
    static func rowHeight(small: Bool) -> CGFloat { small ? 20 : 24 }
    static func searchHeight(small: Bool) -> CGFloat { small ? 28 : 32 }
    /// Leading inset, chosen marker and its spacing, trailing inset, scroller.
    static let horizontalChrome: CGFloat = 8 + 12 + 7 + 14 + 12

    static func font(style: ThemedMenuStyle, small: Bool) -> NSFont {
        let size: CGFloat = small ? 10 : 12  // SwiftUI .caption / .callout
        return style == .retro ? .monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size)
    }

    /// The width the longest label needs, capped at `maximumWidth`.
    static func contentWidth(labels: [String], style: ThemedMenuStyle, small: Bool, searchable: Bool) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: font(style: style, small: small)]
        var widest: CGFloat = 0
        for label in labels {
            widest = max(widest, ceil((label as NSString).size(withAttributes: attributes).width))
            if widest + horizontalChrome >= maximumWidth { break }
        }
        return min(maximumWidth, max(widest + horizontalChrome, searchable ? searchMinimumWidth : 0))
    }

    /// The full height for `count` rows, before any cap by the window.
    static func contentHeight(count: Int, small: Bool, searchable: Bool) -> CGFloat {
        2 * verticalPadding + CGFloat(min(max(count, 1), visibleRows)) * rowHeight(small: small)
            + (searchable ? searchHeight(small: small) + 1 : 0)
    }
}

/// Everything the open panel shows. The hosting view observes it; nothing
/// else ever replaces the panel's content.
@MainActor @Observable
final class ThemedMenuModel {
    private(set) var labels: [String] = []
    private(set) var query = ""
    /// The option indices that match `query`, in list order.
    private(set) var visible: [Int] = []
    var selectedIndex: Int?
    var highlighted: Int?
    var searchable = false
    var style: ThemedMenuStyle = .retro
    var small = true
    var accent: Color = .accentColor
    /// Bumped to scroll the highlighted row into view.
    private(set) var scrollRequest = 0
    private(set) var scrollCentered = false
    /// The row tapped or chosen by keyboard (option index).
    @ObservationIgnored var choose: (Int) -> Void = { _ in }

    init() {}

    func setLabels(_ labels: [String]) {
        guard labels != self.labels else { return }
        self.labels = labels
        refilter()
    }

    func setQuery(_ text: String) {
        guard text != query else { return }
        query = text
        refilter()
        requestScroll(centered: false)
    }

    /// The menu just opened: no query, the current choice highlighted and centred.
    func reset(selected: Int?) {
        selectedIndex = selected
        query = ""
        refilter()
        highlighted = selected.flatMap { labels.indices.contains($0) ? $0 : nil } ?? visible.first
        requestScroll(centered: true)
    }

    func requestScroll(centered: Bool) {
        scrollCentered = centered
        scrollRequest &+= 1
    }

    private func refilter() {
        if query.isEmpty {
            visible = Array(labels.indices)
        } else {
            let search = MenuSearchQuery(query)
            visible = labels.indices.filter { search.matches(labels[$0]) }
        }
        if let highlighted, visible.contains(highlighted) { return }
        highlighted = visible.first
    }

    /// Moves the highlight `step` rows through the visible list, clamped.
    func move(_ step: Int) {
        guard !visible.isEmpty else { return }
        let position = highlighted.flatMap { visible.firstIndex(of: $0) } ?? (step > 0 ? -1 : visible.count)
        highlighted = visible[min(visible.count - 1, max(0, position + step))]
        requestScroll(centered: false)
    }

    func moveToEdge(first: Bool) {
        guard let edge = first ? visible.first : visible.last else { return }
        highlighted = edge
        requestScroll(centered: false)
    }
}

/// The panel's content: a search field for long lists and the lazy rows.
struct ThemedMenuPanel: View {
    let model: ThemedMenuModel

    private var retro: Bool { model.style == .retro }
    private var font: Font { model.small ? .caption : .callout }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.searchable {
                ThemedMenuSearchField(model: model)
                    .frame(height: ThemedMenuMetrics.searchHeight(small: model.small))
                Rectangle()
                    .fill(retro ? CRTPalette.line : Color(nsColor: .separatorColor))
                    .frame(height: 1)
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.visible, id: \.self) { index in
                            ThemedMenuRow(model: model, index: index)
                                .id(index)
                        }
                        if model.visible.isEmpty {
                            Text("No matches")
                                .font(font)
                                .foregroundStyle(retro ? CRTPalette.dim : Color.secondary)
                                .padding(.horizontal, 12)
                                .frame(height: ThemedMenuMetrics.rowHeight(small: model.small))
                        }
                    }
                    .padding(.vertical, ThemedMenuMetrics.verticalPadding)
                }
                .scrollIndicators(.automatic)
                .onAppear { scroll(proxy, centered: true) }
                .onChange(of: model.scrollRequest) { _, _ in scroll(proxy, centered: model.scrollCentered) }
            }
        }
        .fontDesign(retro ? .monospaced : nil)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if retro {
                Rectangle().fill(CRTPalette.panel).background(CRTPalette.overlay)
            } else {
                RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .windowBackgroundColor))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: retro ? 0 : 7))
        .overlay {
            if retro {
                Rectangle().strokeBorder(model.accent.opacity(0.85), lineWidth: 1)
            } else {
                RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, centered: Bool) {
        guard let highlighted = model.highlighted else { return }
        proxy.scrollTo(highlighted, anchor: centered ? .center : nil)
    }
}

private struct ThemedMenuRow: View {
    let model: ThemedMenuModel
    let index: Int

    var body: some View {
        let retro = model.style == .retro
        let accent = model.accent
        let chosen = index == model.selectedIndex
        let lit = index == model.highlighted
        let label = model.labels.indices.contains(index) ? model.labels[index] : ""
        HStack(spacing: 7) {
            Group {
                if retro {
                    PixelMarker().fill(accent).frame(width: 4, height: 7)
                } else {
                    Image(systemName: "checkmark").font(.system(size: model.small ? 8 : 10, weight: .bold))
                }
            }
            .frame(width: 12)
            .opacity(chosen ? 1 : 0)
            Text(label)
                .font(model.small ? .caption : .callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .foregroundStyle(retro ? (lit || chosen ? Color.primary : CRTPalette.muted)
                               : (lit ? Color.white : Color.primary))
        .padding(.leading, retro ? 6 : 4)
        .padding(.trailing, 14)
        .frame(height: ThemedMenuMetrics.rowHeight(small: model.small))
        .background {
            if retro {
                Rectangle().fill(accent.opacity(lit ? 0.22 : 0))
            } else {
                RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(lit ? 1 : 0)).padding(.horizontal, 5)
            }
        }
        .overlay(alignment: .leading) {
            Rectangle().fill(accent).frame(width: 2).opacity(retro && lit ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onHover { inside in if inside, model.highlighted != index { model.highlighted = index } }
        .onTapGesture { model.choose(index) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.choose(index) }
    }
}

/// The search line. The panel never takes keyboard focus (the window behind
/// it keeps it, so nothing there closes or changes), so the typing arrives
/// through the panel's key monitor and this only draws the text.
private struct ThemedMenuSearchField: View {
    let model: ThemedMenuModel

    var body: some View {
        let retro = model.style == .retro
        let empty = model.query.isEmpty
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: model.small ? 9 : 11, weight: .semibold))
                .foregroundStyle(retro ? CRTPalette.dim : Color.secondary)
            HStack(spacing: 0) {
                Text(empty ? "Search" : model.query)
                    .font(model.small ? .caption : .callout)
                    .foregroundStyle(empty ? (retro ? CRTPalette.dim : Color.secondary) : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .layoutPriority(1)
                Rectangle()
                    .fill(retro ? model.accent : Color.accentColor)
                    .frame(width: retro ? 5 : 1.5, height: model.small ? 11 : 14)
                    .opacity(empty ? 0 : 1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 7)
        .frame(maxHeight: .infinity)
        .background {
            if retro {
                Rectangle().fill(CRTPalette.floor.opacity(0.6))
                    .overlay(Rectangle().strokeBorder(CRTPalette.controlLine, lineWidth: 1))
            } else {
                RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Search")
        .accessibilityValue(model.query)
    }
}

// MARK: - Presentation

/// What the button hands the panel on each update; compared before anything
/// reaches the panel, so an unchanged re-render does no work there.
struct ThemedMenuConfiguration: Equatable {
    var labels: [String]
    var selectedIndex: Int?
    var searchable: Bool
    var style: ThemedMenuStyle
    var small: Bool
    var accent: Color
}

struct RetroMenuPresentation: NSViewRepresentable {
    let title: String
    var isPresented: Bool
    var configuration: ThemedMenuConfiguration
    var onChoose: (Int) -> Void
    var onDismiss: () -> Void

    /// Marks where the button is. It never measures, frames or lays out the
    /// panel (#203).
    final class Anchor: NSView {
        weak var coordinator: Coordinator?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { coordinator?.windowWentAway() }
        }
    }

    final class MenuPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    @MainActor final class Coordinator {
        weak var anchor: Anchor?
        let model = ThemedMenuModel()
        private(set) var panel: MenuPanel?
        private var host: NSHostingView<ThemedMenuPanel>?
        var onChoose: (Int) -> Void = { _ in }
        var onDismiss: () -> Void = {}
        private var wanted = false
        private var configuration: ThemedMenuConfiguration?
        private(set) var isOpen = false
        private var flushScheduled = false
        private var keyMonitor: Any?
        private var observations: [NSObjectProtocol] = []
        private weak var owner: NSWindow?

        init() {
            model.choose = { [weak self] index in self?.choose(index) }
        }

        /// From `updateNSView`, which can run inside a layout pass: only
        /// remember, and apply on the next turn of the main loop.
        func update(presented: Bool, configuration: ThemedMenuConfiguration) {
            guard presented != wanted || configuration != self.configuration else { return }
            if !presented, !wanted, !isOpen {
                self.configuration = configuration
                return
            }
            wanted = presented
            self.configuration = configuration
            guard !flushScheduled else { return }
            flushScheduled = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.flush() }
            }
        }

        private func flush() {
            flushScheduled = false
            guard let configuration else { return }
            if !wanted { close(); return }
            if !isOpen { open(configuration); return }
            let countChanged = configuration.labels.count != model.labels.count
                || configuration.searchable != model.searchable || configuration.small != model.small
            apply(configuration)
            if model.selectedIndex != configuration.selectedIndex { model.selectedIndex = configuration.selectedIndex }
            if countChanged { position() }
        }

        private func apply(_ configuration: ThemedMenuConfiguration) {
            model.setLabels(configuration.labels)
            if model.searchable != configuration.searchable { model.searchable = configuration.searchable }
            if model.style != configuration.style { model.style = configuration.style }
            if model.small != configuration.small { model.small = configuration.small }
            if model.accent != configuration.accent { model.accent = configuration.accent }
        }

        private func open(_ configuration: ThemedMenuConfiguration) {
            guard let anchor, let owner = anchor.window, anchor.bounds.width > 0, anchor.bounds.height > 0 else {
                onDismiss()
                return
            }
            apply(configuration)
            model.reset(selected: configuration.selectedIndex)
            let menu: MenuPanel
            if let panel {
                menu = panel
            } else {
                menu = MenuPanel(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
                menu.isReleasedWhenClosed = false
                menu.isOpaque = false
                menu.backgroundColor = .clear
                menu.hasShadow = true
                menu.hidesOnDeactivate = true
                menu.isFloatingPanel = true
                let host = NSHostingView(rootView: ThemedMenuPanel(model: model))
                // The window's frame is set here; the content never sizes it.
                host.sizingOptions = []
                menu.contentView = host
                self.host = host
                panel = menu
            }
            self.owner = owner
            isOpen = true
            menu.appearance = owner.effectiveAppearance
            // Respect hidden/offscreen fixture owners; never activate the app.
            menu.alphaValue = owner.alphaValue
            guard position() else { dismiss(); return }
            if menu.parent !== owner {
                menu.parent?.removeChildWindow(menu)
                owner.addChildWindow(menu, ordered: .above)
            }
            menu.orderFront(nil)
            observe(owner)

            // SwiftUI may lay out the rows before the panel has its final
            // frame. Recenter once at the actual height. A keypress, search
            // or another opening always takes priority.
            let openingRequest = model.scrollRequest
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isOpen, self.model.scrollRequest == openingRequest else { return }
                self.model.requestScroll(centered: true)
            }
        }

        /// Places the panel under the button (or above it when there is more
        /// room there), inside both the window and the screen, never over the
        /// button. Returns false when there is no room at all.
        @discardableResult
        func position() -> Bool {
            guard isOpen, let panel, let anchor, let owner = anchor.window,
                  anchor.bounds.width > 0, anchor.bounds.height > 0 else { return false }
            let button = owner.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            let windowBounds = owner.convertToScreen(owner.contentLayoutRect)
            let visible = owner.screen?.visibleFrame ?? windowBounds
            let intersection = windowBounds.intersection(visible)
            let available = intersection.isEmpty ? visible : intersection
            let gap = ThemedMenuMetrics.gap
            let below = max(0, button.minY - available.minY - gap)
            let above = max(0, available.maxY - button.maxY - gap)
            let wantedHeight = ThemedMenuMetrics.contentHeight(count: model.labels.count, small: model.small,
                                                               searchable: model.searchable)
            let placeBelow = below >= wantedHeight || below >= above
            let height = min(wantedHeight, placeBelow ? below : above)
            let contentWidth = ThemedMenuMetrics.contentWidth(labels: model.labels, style: model.style,
                                                              small: model.small, searchable: model.searchable)
            let width = min(max(button.width, contentWidth), available.width)
            guard height >= ThemedMenuMetrics.rowHeight(small: model.small), width > 0 else { return false }
            let y = placeBelow ? button.minY - gap - height : button.maxY + gap
            let x = min(max(button.minX, available.minX), available.maxX - width)
            // Rounding both edges out can add a point to a 460 pt menu.
            let frame = NSRect(x: x.rounded(), y: y.rounded(), width: width.rounded(.down), height: height.rounded(.down))
            if panel.frame != frame { panel.setFrame(frame, display: false) }
            return true
        }

        private func observe(_ owner: NSWindow) {
            if observations.isEmpty {
                let center = NotificationCenter.default
                for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
                    observations.append(center.addObserver(forName: name, object: owner, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { if self?.position() == false { self?.dismiss() } }
                    })
                }
                for (name, object) in [(NSApplication.didResignActiveNotification, NSApp as AnyObject),
                                       (NSWindow.willCloseNotification, owner as AnyObject),
                                       (NSWindow.didResignKeyNotification, owner as AnyObject)] {
                    observations.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.dismiss() }
                    })
                }
            }
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                    var swallow = false
                    MainActor.assumeIsolated { swallow = self?.swallows(event) ?? false }
                    return swallow ? nil : event
                }
            }
        }

        /// The key and click monitor: true swallows the event. A click
        /// outside the panel and its button closes the menu and goes on.
        func swallows(_ event: NSEvent) -> Bool {
            guard isOpen, let owner, let anchor else { return false }
            if event.type == .keyDown {
                guard event.window === owner || event.window === panel else { return false }
                return handleKey(event)
            }
            if event.window === panel { return false }
            let button = owner.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            let point = event.window?.convertPoint(toScreen: event.locationInWindow)
            if event.window !== owner || !button.contains(point ?? NSEvent.mouseLocation) {
                dismiss()
            }
            return false
        }

        /// Up/Down (Page Up/Down, Home/End) move, Return or Space chooses,
        /// Escape clears the search and then closes, Tab closes. In a
        /// searchable list, typing filters and Delete takes a character back.
        func handleKey(_ event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            if model.searchable, modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
                let pasted = NSPasteboard.general.string(forType: .string)?
                    .split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                model.setQuery(model.query + pasted)
                return true
            }
            guard modifiers.isEmpty else { return false }
            let page = ThemedMenuMetrics.visibleRows - 1
            switch event.keyCode {
            case 125: model.move(1)
            case 126: model.move(-1)
            case 121: model.move(page)
            case 116: model.move(-page)
            case 115: model.moveToEdge(first: true)
            case 119: model.moveToEdge(first: false)
            case 36, 76:
                if let highlighted = model.highlighted { choose(highlighted) }
            case 49 where !model.searchable || model.query.isEmpty:
                if let highlighted = model.highlighted { choose(highlighted) }
            case 53:
                if model.query.isEmpty { dismiss() } else { model.setQuery("") }
            case 48:
                dismiss()
                return false
            case 51:
                guard model.searchable else { return false }
                if !model.query.isEmpty { model.setQuery(String(model.query.dropLast())) }
            default:
                guard model.searchable, let text = event.characters, !text.isEmpty,
                      text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0)
                          && !(0xF700...0xF8FF).contains($0.value) }) else { return false }
                model.setQuery(model.query + text)
            }
            return true
        }

        /// Types `text` into the search (tests and the SPI inspector).
        func type(_ text: String) {
            guard isOpen, model.searchable else { return }
            model.setQuery(model.query + text)
        }

        func choose(_ index: Int) {
            guard isOpen, model.labels.indices.contains(index) else { return }
            onChoose(index)
            wanted = false
            close()
        }

        func dismiss() {
            guard isOpen else { return }
            wanted = false
            onDismiss()
            close()
        }

        func windowWentAway() {
            guard isOpen else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.anchor?.window == nil else { return }
                    self.dismiss()
                }
            }
        }

        func close() {
            observations.forEach { NotificationCenter.default.removeObserver($0) }
            observations.removeAll()
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            isOpen = false
            ThemedMenuInspector.forget(self)
            guard let panel else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }

        func tearDown() {
            close()
            panel?.contentView = nil
            panel = nil
            host = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.coordinator = context.coordinator
        context.coordinator.anchor = anchor
        return anchor
    }

    func updateNSView(_ view: Anchor, context: Context) {
        let coordinator = context.coordinator
        #if DEBUG
        view.identifier = NSUserInterfaceItemIdentifier(title)
        #endif
        coordinator.onChoose = onChoose
        coordinator.onDismiss = onDismiss
        coordinator.update(presented: isPresented, configuration: configuration)
        if isPresented { ThemedMenuInspector.remember(coordinator) }
    }

    static func dismantleNSView(_ view: Anchor, coordinator: Coordinator) {
        view.coordinator = nil
        coordinator.tearDown()
    }
}

// MARK: - Test inspector

/// Lets the native view tests drive and read an open themed menu without
/// synthesising window-server events.
@_spi(Rendering) @MainActor
public enum ThemedMenuInspector {
    private static var coordinators: [ObjectIdentifier: WeakCoordinator] = [:]
    private final class WeakCoordinator {
        weak var value: RetroMenuPresentation.Coordinator?
        init(_ value: RetroMenuPresentation.Coordinator) { self.value = value }
    }

    static func remember(_ coordinator: RetroMenuPresentation.Coordinator) {
        coordinators[ObjectIdentifier(coordinator)] = WeakCoordinator(coordinator)
    }

    static func forget(_ coordinator: RetroMenuPresentation.Coordinator) {
        coordinators[ObjectIdentifier(coordinator)] = nil
    }

    private static var open: RetroMenuPresentation.Coordinator? {
        coordinators = coordinators.filter { $0.value.value != nil }
        return coordinators.values.compactMap(\.value).first { $0.isOpen }
    }

    /// The open menu's panel window, if one is open.
    public static var panel: NSWindow? { open?.panel }
    #if DEBUG
    /// The actual AppKit anchor in window coordinates. Global SwiftUI
    /// preferences can describe another layout pass or a flipped coordinate space.
    public static func buttonFrame(in window: NSWindow, title: String) -> NSRect? {
        func find(_ view: NSView) -> NSRect? {
            if view is RetroMenuPresentation.Anchor, view.identifier?.rawValue == title,
               !view.isHiddenOrHasHiddenAncestor {
                // On an unclipped NSView visibleRect may extend to the
                // hosting window. Hit only the part of the actual button
                // that is visible in the scroll view.
                let button = view.bounds.intersection(view.visibleRect)
                if !button.isEmpty { return view.convert(button, to: nil) }
            }
            for child in view.subviews {
                if let frame = find(child) { return frame }
            }
            return nil
        }
        return window.contentView.flatMap(find)
    }
    #endif
    /// The open menu's button, in screen coordinates.
    public static var buttonFrame: NSRect? {
        guard let anchor = open?.anchor, let window = anchor.window else { return nil }
        return window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
    }
    /// Whether the open menu has a search field.
    public static var isSearchable: Bool { open?.model.searchable ?? false }
    /// The labels of the rows the search leaves, in order.
    public static var visibleLabels: [String] {
        guard let model = open?.model else { return [] }
        return model.visible.map { model.labels[$0] }
    }
    /// The highlighted row's label.
    public static var highlightedLabel: String? {
        guard let model = open?.model, let index = model.highlighted, model.labels.indices.contains(index) else { return nil }
        return model.labels[index]
    }
    /// Types into the open menu's search field.
    public static func type(_ text: String) { open?.type(text) }
    /// Presses a key (a virtual key code: 125 Down, 126 Up, 36 Return, 53 Escape).
    @discardableResult
    public static func press(keyCode: UInt16, characters: String = "") -> Bool {
        guard let coordinator = open, let window = coordinator.panel?.parent,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
        else { return false }
        return coordinator.handleKey(event)
    }
}
