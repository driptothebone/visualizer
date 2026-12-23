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
        let webView = Self.makeWebView(configuration: configuration, coordinator: context.coordinator)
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

    @MainActor static func makeWebView(configuration: WKWebViewConfiguration, coordinator: Coordinator) -> MotionResumingWebView {
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.blobWorldNativeClock = true",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        let webView = MotionResumingWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        coordinator.attach(to: webView)
        return webView
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.detach()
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
        var visibilityChanged: (() -> Void)?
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
            visibilityChanged?()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            visibilityChanged?()
        }

        override func viewDidHide() {
            super.viewDidHide()
            visibilityChanged?()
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
        private static let frameScript = "window.blobWorldNativeFrame?.()"
        private static let idleFPS = 7.5
        private static let watchdogFPS = 2.0

        private var lastLoadedURL: URL?
        private var lastReloadToken: Int?
        private weak var webView: MotionResumingWebView?
        private var pageReady = false
        private var frameTimer: Timer?
        private var frameRate = watchdogFPS
        private var frameInFlight = false
        private var activity: NSObjectProtocol?
        private let pausesDisplay: @MainActor () -> Bool

        init(pausesDisplay: @escaping @MainActor () -> Bool = { EnergySaver.shared.pausesDisplay }) {
            self.pausesDisplay = pausesDisplay
        }

        func attach(to webView: MotionResumingWebView) {
            guard self.webView !== webView else { return }
            detach()
            self.webView = webView
            webView.postsFrameChangedNotifications = true
            webView.visibilityChanged = { [weak self] in self?.viewVisibilityChanged() }
            viewVisibilityChanged()
            let center = NotificationCenter.default
            for name in [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification
            ] {
                center.addObserver(self, selector: #selector(windowVisibilityChanged), name: name, object: nil)
            }
            center.addObserver(self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: nil)
            center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: nil)
            center.addObserver(self, selector: #selector(viewResized), name: NSView.frameDidChangeNotification, object: webView)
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

        func detach() {
            NotificationCenter.default.removeObserver(self)
            stopFrameClock()
            pageReady = false
            webView?.visibilityChanged = nil
            webView = nil
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
            frameTimer?.invalidate()
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
        }

        private func viewVisibilityChanged() {
            webView?.enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
            updateFrameClock()
        }

        @objc private func scrolled(_ notification: Notification) {
            guard let clip = notification.object as? NSClipView,
                  clip === webView?.enclosingScrollView?.contentView else { return }
            updateFrameClock()
        }

        @objc private func viewResized(_ notification: Notification) {
            updateFrameClock()
        }

        @objc private func windowVisibilityChanged(_ notification: Notification) {
            guard notification.object as? NSWindow === webView?.window else { return }
            updateFrameClock()
        }

        @objc private func windowWillClose(_ notification: Notification) {
            guard notification.object as? NSWindow === webView?.window else { return }
            stopFrameClock()
        }

        private func isViewExposed(_ view: MotionResumingWebView) -> Bool {
            guard !view.isHiddenOrHasHiddenAncestor, !view.visibleRect.isEmpty else { return false }
            guard let clip = view.enclosingScrollView?.contentView else { return true }
            // NSView.visibleRect can include the document's offscreen area.
            return view.convert(view.bounds, to: clip).intersects(clip.bounds)
        }

        private var canDraw: Bool {
            guard pageReady, let webView, let window = webView.window else { return false }
            return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
                && isViewExposed(webView) && !pausesDisplay()
        }

        func updateFrameClock() {
            guard canDraw, let webView else {
                stopFrameClock()
                return
            }
            guard frameTimer == nil else { return }
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Animate visible Blob World"
            )
            signalVisibility(true)
            webView.evaluateJavaScript(Self.resumeScript, completionHandler: nil)
            scheduleFrames(at: Self.watchdogFPS)
        }

        private func scheduleFrames(at fps: Double) {
            frameTimer?.invalidate()
            frameRate = fps
            let timer = Timer(timeInterval: 1.0 / fps, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.drawFrame() }
            }
            timer.tolerance = fps == Self.idleFPS ? 0.01 : 0
            RunLoop.main.add(timer, forMode: .common)
            frameTimer = timer
        }

        private func stopFrameClock() {
            frameTimer?.invalidate()
            frameTimer = nil
            if let activity {
                signalVisibility(false)
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
        }

        private func signalVisibility(_ visible: Bool) {
            webView?.evaluateJavaScript(
                "window.blobWorldNativeVisible = \(visible); window.dispatchEvent(new Event('blob-world-visibility'))",
                completionHandler: nil
            )
        }

        private func drawFrame() {
            guard canDraw, let webView else {
                stopFrameClock()
                return
            }
            // A slow or suspended web process must never build up a queue.
            guard !frameInFlight else { return }
            frameInFlight = true
            webView.evaluateJavaScript(Self.frameScript) { [weak self] result, _ in
                guard let self else { return }
                self.frameInFlight = false
                guard self.frameTimer != nil, self.canDraw else { return }
                let requestedRate = (result as? NSNumber)?.doubleValue
                let fps = [Self.idleFPS, 60].first { $0 == requestedRate } ?? Self.watchdogFPS
                if fps != self.frameRate { self.scheduleFrames(at: fps) }
            }
        }

        @objc private func blobWorldStateChanged(_ notification: Notification) {
            signalStateChanged()
        }

        /// Skip views that cannot currently draw. Returning to view sends the
        /// resume event, so the scene always picks up the latest state.
        func signalStateChanged() {
            guard let webView,
                  isViewExposed(webView),
                  BlobWorldRuntimePolicy.hostSignalsStateChange(
                      windowVisible: webView.window?.isVisible == true,
                      windowOccluded: webView.window?.occlusionState.contains(.visible) != true,
                      viewHidden: webView.isHiddenOrHasHiddenAncestor
                  ) else { return }
            webView.evaluateJavaScript(BlobWorldRuntimePolicy.hostStateChangedScript, completionHandler: nil)
        }

        @objc private func energySaverChanged(_ notification: Notification) {
            signalEnergySaver()
            updateFrameClock()
        }

        /// Sent whatever the window's state: a paused page is by definition
        /// not looked at, and the page must hear the pause to stop polling.
        func signalEnergySaver() {
            guard let webView else { return }
            webView.evaluateJavaScript(
                BlobWorldRuntimePolicy.hostEnergySaverScript(paused: pausesDisplay()),
                completionHandler: nil)
        }

        func needsLoad(url: URL, reloadToken: Int) -> Bool {
            lastLoadedURL != url || lastReloadToken != reloadToken
        }

        func recordLoad(url: URL, reloadToken: Int) {
            pageReady = false
            stopFrameClock()
            lastLoadedURL = url
            lastReloadToken = reloadToken
            webView?.setLoading(true)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            (webView as? MotionResumingWebView)?.setLoading(false)
            pageReady = true
            signalEnergySaver()
            updateFrameClock()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            pageReady = false
            stopFrameClock()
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
