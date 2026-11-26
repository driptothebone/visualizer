import SwiftUI
import TicToolsTheme
import WebKit
import ClaudeVisualizerCore

/// Embeds the Blob World Phaser bundle served by Visualizer's loopback listener.
struct BlobWorldView: NSViewRepresentable {
    var compact = true
    /// The detached window (round 2, #25): the scene picks compact or desktop
    /// metrics from its own size (`?compact=auto`) as the window resizes.
    var adaptiveLayout = false
    /// Hide sleeping/idle blobs (s111 owner toggle) — carried to the scene as
    /// `?awake=1`; a URL change triggers a reload via `needsLoad`.
    var awakeOnly = false
    /// Hide every blob name (round 2, #24) — carried as `?names=0`.
    var hideNames = false
    var reloadToken = 0
    @Environment(\.visualTheme) private var theme

    /// ONE in-memory store for every Blob World web view in this process, so
    /// the scene's small page state (the 100 celebration's "already played"
    /// flag) survives a pane collapse, a Hide idle / Hide names reload and a
    /// detach. Still never written to disk.
    @MainActor private static let sharedDataStore = WKWebsiteDataStore.nonPersistent()

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.sharedDataStore
        let webView = MotionResumingWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.requestMotionResume = { [weak coordinator = context.coordinator] in
            coordinator?.signalMotionResume()
        }
        context.coordinator.attach(to: webView)
        let loading = NSHostingView(rootView:
            Text("Loading Blob World…")
                .themedText(.caption)
                .foregroundStyle(.secondary)
                .padding(12)
                .environment(\.visualTheme, theme))
        webView.installLoadingIndicator(loading)
        webView.underPageBackgroundColor = .clear
        webView.setAccessibilityLabel(String(localized: "Blob World live activity field", bundle: VisualizerLocalization.bundle))
        context.coordinator.recordLoad(url: presentationURL, reloadToken: reloadToken)
        webView.load(URLRequest(url: presentationURL))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        guard context.coordinator.needsLoad(url: presentationURL, reloadToken: reloadToken) else { return }
        context.coordinator.recordLoad(url: presentationURL, reloadToken: reloadToken)
        webView.load(URLRequest(url: presentationURL))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private var presentationURL: URL {
        adaptiveLayout
            ? BlobWorldRuntimePolicy.windowPageURL(awakeOnly: awakeOnly, hideNames: hideNames)
            : BlobWorldRuntimePolicy.pageURL(compact: compact, awakeOnly: awakeOnly, hideNames: hideNames)
    }

    final class MotionResumingWebView: WKWebView {
        var requestMotionResume: (() -> Void)?
        private(set) var loadingIndicator: NSView?

        func installLoadingIndicator(_ indicator: NSView) {
            loadingIndicator = indicator
            indicator.translatesAutoresizingMaskIntoConstraints = false
            addSubview(indicator)
            NSLayoutConstraint.activate([
                indicator.centerXAnchor.constraint(equalTo: centerXAnchor),
                indicator.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
        }

        func setLoading(_ loading: Bool) {
            loadingIndicator?.isHidden = !loading
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            requestMotionResume?()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            requestMotionResume?()
        }

        /// The Blob World page never scrolls (a fixed full-viewport canvas), but
        /// a WKWebView still captures every wheel/trackpad event that lands on
        /// it — so with the cursor resting over this pane, the dashboard behind
        /// it silently stopped scrolling. Hand wheel events up to the enclosing
        /// SwiftUI ScrollView instead. Mouse clicks/drags are untouched: the
        /// blob-dragging interaction inside the page keeps working.
        override func scrollWheel(with event: NSEvent) {
            nextResponder?.scrollWheel(with: event)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private static let resumeScript = "window.dispatchEvent(new Event('blob-world-resume'))"

        private var lastLoadedURL: URL?
        private var lastReloadToken: Int?
        private weak var webView: MotionResumingWebView?

        func attach(to webView: MotionResumingWebView) {
            guard self.webView !== webView else { return }
            NotificationCenter.default.removeObserver(self)
            self.webView = webView
            let center = NotificationCenter.default
            center.addObserver(
                self,
                selector: #selector(applicationDidBecomeActive),
                name: NSApplication.didBecomeActiveNotification,
                object: nil
            )
            center.addObserver(
                self,
                selector: #selector(windowBecameVisible),
                name: NSWindow.didBecomeKeyNotification,
                object: nil
            )
            center.addObserver(
                self,
                selector: #selector(windowBecameVisible),
                name: NSWindow.didDeminiaturizeNotification,
                object: nil
            )
            // #135: posted on the main actor after the app publishes a changed
            // Blob World state, so the page fetches it at once even while
            // WebKit throttles its poll timer (an unfocused, quiet window).
            center.addObserver(
                self,
                selector: #selector(blobWorldStateChanged),
                name: BlobWorldRuntimePolicy.stateChangedNotification,
                object: nil
            )
            // #194: Energy saver pauses the page (no poll, no frames) while
            // nothing of visualizer is looked at, and resumes it on the next look.
            center.addObserver(
                self,
                selector: #selector(energySaverChanged),
                name: EnergySaverRules.displayPauseChangedNotification,
                object: nil
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc private func applicationDidBecomeActive(_ notification: Notification) {
            signalMotionResume()
        }

        @objc private func windowBecameVisible(_ notification: Notification) {
            guard notification.object as? NSWindow === webView?.window else { return }
            signalMotionResume()
        }

        func signalMotionResume() {
            guard let webView,
                  webView.window?.isVisible == true,
                  !webView.isHiddenOrHasHiddenAncestor else { return }
            webView.evaluateJavaScript(Self.resumeScript, completionHandler: nil)
        }

        @objc private func blobWorldStateChanged(_ notification: Notification) {
            signalStateChanged()
        }

        /// Focused or not: only a hidden view or a closed, minimised or fully
        /// covered window is skipped (its page runs no frames anyway).
        func signalStateChanged() {
            guard let webView,
                  BlobWorldRuntimePolicy.hostSignalsStateChange(
                      windowVisible: webView.window?.isVisible == true,
                      windowOccluded: webView.window?.occlusionState.contains(.visible) != true,
                      viewHidden: webView.isHiddenOrHasHiddenAncestor
                  ) else { return }
            webView.evaluateJavaScript(BlobWorldRuntimePolicy.hostStateChangedScript, completionHandler: nil)
        }

        @objc private func energySaverChanged(_ notification: Notification) {
            signalEnergySaver()
        }

        /// Sent whatever the window's state: a paused page is by definition
        /// not looked at, and the page must hear the pause to stop polling.
        func signalEnergySaver() {
            guard let webView else { return }
            webView.evaluateJavaScript(
                BlobWorldRuntimePolicy.hostEnergySaverScript(paused: EnergySaver.shared.pausesDisplay),
                completionHandler: nil)
        }

        func needsLoad(url: URL, reloadToken: Int) -> Bool {
            lastLoadedURL != url || lastReloadToken != reloadToken
        }

        func recordLoad(url: URL, reloadToken: Int) {
            lastLoadedURL = url
            lastReloadToken = reloadToken
            webView?.setLoading(true)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            (webView as? MotionResumingWebView)?.setLoading(false)
            // A page loads unpaused; tell it only when the saver is pausing.
            if EnergySaver.shared.pausesDisplay { signalEnergySaver() }
            signalMotionResume()
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let target = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(
                BlobWorldRuntimePolicy.allowsMainFrameNavigation(to: target)
                    ? .allow
                    : .cancel
            )
        }
    }
}

/// Full-size Blob World surface inside the Visualizer dashboard window.
struct BlobWorldPageView: View {
    let services: ExternalServicesController
    let onClose: () -> Void
    @State private var reloadRevision = 0
    @Environment(\.visualTheme) private var theme
    /// Shared with the dashboard pane's toggle via the same defaults key.
    @AppStorage(BlobWorldRuntimePolicy.awakeOnlyDefaultsKey) private var awakeOnly = BlobWorldRuntimePolicy.awakeOnlyByDefault
    @AppStorage(BlobWorldRuntimePolicy.hideNamesDefaultsKey) private var hideNames = BlobWorldRuntimePolicy.hideNamesByDefault

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: onClose) {
                    Label(String(localized: "Dashboard", bundle: VisualizerLocalization.bundle), systemImage: "chevron.left")
                }
                .buttonStyle(.themed)

                Divider()
                    .frame(height: 18)

                Image(systemName: "circle.hexagongrid.fill")
                    .foregroundStyle(.tint)
                Text("Blob World")
                    .themedText(.heading)
                Text(services.blobWorldReachable ? String(localized: "Running", bundle: VisualizerLocalization.bundle) : String(localized: "Off", bundle: VisualizerLocalization.bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                BlobWorldDisplayToggles(awakeOnly: $awakeOnly, hideNames: $hideNames)

                Button {
                    services.refreshStatuses()
                    reloadRevision &+= 1
                } label: {
                    Label(String(localized: "Refresh", bundle: VisualizerLocalization.bundle), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.themed)
            }
            .padding(.horizontal, 18)
            .frame(height: 50)

            Divider()

            if services.blobWorldReachable {
                BlobWorldView(
                    compact: false,
                    awakeOnly: awakeOnly,
                    hideNames: hideNames,
                    reloadToken: reloadRevision
                )
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    // It paints its own CRT: no second raster over it.
                    .crtGlassExclusion()
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
                    )
                    .padding(16)
            } else {
                ThemedEmptyState(String(localized: "Blob World isn't running.", bundle: VisualizerLocalization.bundle), message: String(localized: "Restart it in Settings.", bundle: VisualizerLocalization.bundle),
                                 systemImage: "circle.hexagongrid")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // The technical reason stays reachable on hover, without
                // printing a loopback address at the owner.
                .help(services.blobWorldFailure ?? String(localized: "Blob World isn't running.", bundle: VisualizerLocalization.bundle))
            }
        }
        .frame(width: 960)
        .frame(minHeight: 640)
        // Retro shows the kit's backdrop behind the page; Standard the window colour.
        .background(theme.isRetro ? Color.clear : Color(nsColor: .windowBackgroundColor))
        .background(FixedWidthWindowAccessor(width: 960))
        .onAppear {
            services.refreshStatuses()
        }
    }
}
