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

        /// A non-clipping WKWebView can report a nonempty visibleRect
        /// entirely outside its own bounds. It has pixels on screen only
        /// where its bounds and all enclosing scroll viewports overlap.
        var hasVisibleContent: Bool {
            var area = bounds.intersection(visibleRect)
            guard !area.isEmpty else { return false }
            var ancestor = superview
            while let view = ancestor {
                if let clip = view as? NSClipView {
                    area = area.intersection(convert(clip.bounds, from: clip))
                    if area.isEmpty { return false }
                }
                ancestor = view.superview
            }
            return true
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
        private static let idleFPS = 5

        private var lastLoadedURL: URL?
        private var lastReloadToken: Int?
        private weak var webView: MotionResumingWebView?
        private var pageReady = false
        private var pendingRecovery = false
        private var lastRetry: TimeInterval?
        private var retryDelay: TimeInterval = 0.5
        private var recoveryTimer: Timer?
        private var pagePaused: Bool?
        private var frameTimer: Timer?
        private var frameRate = idleFPS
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
            pendingRecovery = false
            webView?.visibilityChanged = nil
            webView = nil
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
            frameTimer?.invalidate()
            recoveryTimer?.invalidate()
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
        }

        private func viewVisibilityChanged() {
            var ancestor = webView?.superview
            while let view = ancestor {
                if let clip = view as? NSClipView { clip.postsBoundsChangedNotifications = true }
                ancestor = view.superview
            }
            updateFrameClock()
        }

        @objc private func scrolled(_ notification: Notification) {
            guard let clip = notification.object as? NSClipView,
                  webView?.isDescendant(of: clip) == true else { return }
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

        private var canDraw: Bool { pageReady && canDisplay }

        private var canDisplay: Bool {
            guard let webView, let window = webView.window else { return false }
            return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
                && !webView.isHiddenOrHasHiddenAncestor && webView.hasVisibleContent && !pausesDisplay()
        }

        func updateFrameClock() {
            if pendingRecovery && canDisplay {
                recoverWhenReady()
                return
            }
            guard canDraw, let webView else {
                stopFrameClock()
                return
            }
            guard frameTimer == nil else { return }
            let resuming = pagePaused == true
            setPagePaused(false)
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Animate visible Blob World"
            )
            // Lifting a pause already fetches state and wakes the scene.
            if !resuming { webView.evaluateJavaScript(Self.resumeScript, completionHandler: nil) }
            scheduleFrames(at: Self.idleFPS)
            drawFrame()
        }

        private func scheduleFrames(at fps: Int) {
            frameTimer?.invalidate()
            frameRate = fps
            let timer = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.drawFrame() }
            }
            timer.tolerance = fps <= Self.idleFPS ? 0.01 : 0
            RunLoop.main.add(timer, forMode: .common)
            frameTimer = timer
        }

        private func stopFrameClock() {
            setPagePaused(true)
            recoveryTimer?.invalidate()
            recoveryTimer = nil
            frameTimer?.invalidate()
            frameTimer = nil
            if let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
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
                // Accept only rates defined by the bundled FrameGovernor.
                let fps: Int
                switch (result as? NSNumber)?.intValue {
                case 60: fps = 60
                case 30: fps = 30
                case 2: fps = 2 // Verify the page clock while WebKit supplies frames.
                case 0: fps = 1 // Reduced Motion draws on demand.
                default: fps = Self.idleFPS
                }
                if fps != self.frameRate { self.scheduleFrames(at: fps) }
            }
        }

        @objc private func blobWorldStateChanged(_ notification: Notification) {
            signalStateChanged()
        }

        /// Returning to view fetches the latest state.
        func signalStateChanged() {
            guard canDraw, let webView,
                  BlobWorldRuntimePolicy.hostSignalsStateChange(
                      windowVisible: webView.window?.isVisible == true,
                      windowOccluded: webView.window?.occlusionState.contains(.visible) != true,
                      viewHidden: webView.isHiddenOrHasHiddenAncestor
                  ) else { return }
            webView.evaluateJavaScript(BlobWorldRuntimePolicy.hostStateChangedScript, completionHandler: nil)
        }

        @objc private func energySaverChanged(_ notification: Notification) {
            updateFrameClock()
        }

        /// The same visibility decision drives frames and polling. Scrolling
        /// the last pixel out of view also stops the page's fallback timer.
        private func setPagePaused(_ paused: Bool) {
            guard pageReady, let webView, pagePaused != paused else { return }
            pagePaused = paused
            webView.evaluateJavaScript(
                BlobWorldRuntimePolicy.hostEnergySaverScript(paused: paused),
                completionHandler: nil)
        }

        func needsLoad(url: URL, reloadToken: Int) -> Bool {
            lastLoadedURL != url || lastReloadToken != reloadToken
        }

        func recordLoad(url: URL, reloadToken: Int) {
            pendingRecovery = false
            lastRetry = nil
            retryDelay = 0.5
            pageReady = false
            stopFrameClock()
            lastLoadedURL = url
            lastReloadToken = reloadToken
            webView?.setLoading(true)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard self.webView === webView else { return }
            recoveryTimer?.invalidate()
            recoveryTimer = nil
            pendingRecovery = false
            (webView as? MotionResumingWebView)?.setLoading(false)
            pageReady = true
            pagePaused = nil
            updateFrameClock()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            lostPage(webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            // A new URL or explicit Refresh cancels its predecessor.
            let failure = error as NSError
            guard failure.domain == NSURLErrorDomain, failure.code != NSURLErrorCancelled else { return }
            lostPage(webView)
        }

        private func lostPage(_ view: WKWebView) {
            guard webView === view, lastLoadedURL != nil else { return }
            pageReady = false
            frameInFlight = false
            stopFrameClock()
            pendingRecovery = true
            webView?.setLoading(true)
            updateFrameClock()
        }

        // A discarded WebKit process has no frame callback left to wake.
        // Use the URL supplied by the host, including the display switches.
        // Never spin up a hidden page or repeatedly restart a broken one.
        private func recoverWhenReady() {
            guard recoveryTimer == nil else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let lastRetry, now - lastRetry >= 60 { retryDelay = 0.5 }
            let delay = max(0.5, (lastRetry ?? now) + retryDelay - now)
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.recoveryTimer = nil
                    guard self.pendingRecovery, self.canDisplay, let view = self.webView,
                          let url = self.lastLoadedURL else { return }
                    self.pendingRecovery = false
                    self.lastRetry = ProcessInfo.processInfo.systemUptime
                    self.retryDelay = min(60, self.retryDelay * 4)
                    view.load(URLRequest(url: url))
                }
            }
            recoveryTimer = timer
            RunLoop.main.add(timer, forMode: .common)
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
