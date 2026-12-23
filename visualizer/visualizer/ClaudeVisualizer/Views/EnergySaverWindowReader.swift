import AppKit
import SwiftUI
import ClaudeVisualizerCore

/// #194: tells the energy saver whether this window can be seen: visible and
/// not fully covered (`occlusionState`), so a minimised, hidden (⌘H), closed
/// or covered window counts as not looked at. Put it in the window content's
/// background: an empty view that draws nothing and takes no clicks, so both
/// themes render exactly as before. Key status and app activation do not
/// affect whether someone can see the window.
struct EnergySaverWindowReader: NSViewRepresentable {
    let surface: EnergySaverSurface

    func makeNSView(context: Context) -> ReaderView {
        ReaderView(surface: surface)
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {}

    static func dismantleNSView(_ nsView: ReaderView, coordinator: ()) {
        nsView.stopObserving()
    }

    final class ReaderView: NSView {
        private let surface: EnergySaverSurface
        private var observers: [NSObjectProtocol] = []

        init(surface: EnergySaverSurface) {
            self.surface = surface
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObservers()
            guard let window else {
                EnergySaver.shared.setVisible(surface, false)
                return
            }
            let center = NotificationCenter.default
            observers = [
                NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
            ].map { name in
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    let closing = note.name == NSWindow.willCloseNotification
                    MainActor.assumeIsolated { self?.report(closing: closing) }
                }
            }
            report(closing: false)
        }

        func stopObserving() {
            removeObservers()
            EnergySaver.shared.setVisible(surface, false)
        }

        private func report(closing: Bool) {
            let visible = !closing && window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } == true
            EnergySaver.shared.setVisible(surface, visible)
        }

        private func removeObservers() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
        }
    }
}
