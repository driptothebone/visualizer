import Foundation

/// Pure policy shared by the app controller, WebKit surface, and regression suite.
/// Visualizer owns the listener; no client or optional control surface may broaden
/// its origin or silently override an explicit user choice.
///
/// Plan 13 scope freeze: Blob World is an optional bundled surface that stays
/// **off and hidden by default** until its accepted control (Settings ->
/// Connections -> Blob World) turns it on. `defaultEnabled` is therefore `false`;
/// an explicit stored opt-in is honored, and an explicit stored opt-out is not
/// second-guessed. Nothing else may flip this — the Plan 13 release-hardening
/// contract's scope freeze is the authority.
public enum BlobWorldRuntimePolicy {
    public static let defaultEnabled = false
    public static let port = 7777
    public static let serviceURL = URL(string: "http://127.0.0.1:\(port)/")!

    public static func isEnabled(storedValue: Bool?) -> Bool {
        storedValue ?? defaultEnabled
    }

    /// The persisted "Hide idle" switch, shared by the dashboard pane and the
    /// full Blob World page.
    public static let awakeOnlyDefaultsKey = "blobWorldAwakeOnly"
    /// Owner call 2026-11-18 (#215, replaces s127): asleep agents are blobs too,
    /// so Blob World SHOWS them unless the owner hides them; with every agent
    /// asleep the scene must never look empty. `@AppStorage` applies this only
    /// while the key has never been written, so a stored choice is honored.
    public static let awakeOnlyByDefault = false

    /// The persisted "Hide names" switch (round 2, #24), shared by the dashboard
    /// pane, the full Blob World page and the detached window. Names show
    /// until the owner hides them.
    public static let hideNamesDefaultsKey = "blobWorldHideNames"
    public static let hideNamesByDefault = false

    /// The detachable Blob World window (round 2, #25).
    public static let windowID = "blob-world"
    public static let windowMinimumSize = (width: 360.0, height: 280.0)
    public static let windowDefaultSize = (width: 900.0, height: 620.0)

    /// `awakeOnly` (s111 owner ask) hides sleeping/idle blobs so only sessions
    /// with actual activity render — the scene reads the flag as `?awake=1`.
    /// `hideNames` (round 2) drops every name — the scene reads `?names=0`.
    public static func pageURL(compact: Bool, awakeOnly: Bool = false, hideNames: Bool = false) -> URL {
        url(compactValue: compact ? "1" : nil, awakeOnly: awakeOnly, hideNames: hideNames)
    }

    /// The detached window resizes from a pane-sized sliver to a full screen,
    /// so the scene picks compact or desktop metrics itself (`?compact=auto`)
    /// and re-decides live as the window resizes.
    public static func windowPageURL(awakeOnly: Bool = false, hideNames: Bool = false) -> URL {
        url(compactValue: "auto", awakeOnly: awakeOnly, hideNames: hideNames)
    }

    private static func url(compactValue: String?, awakeOnly: Bool, hideNames: Bool) -> URL {
        var query: [URLQueryItem] = []
        if let compactValue { query.append(URLQueryItem(name: "compact", value: compactValue)) }
        if awakeOnly { query.append(URLQueryItem(name: "awake", value: "1")) }
        if hideNames { query.append(URLQueryItem(name: "names", value: "0")) }
        guard !query.isEmpty,
              var components = URLComponents(url: serviceURL, resolvingAgainstBaseURL: false) else {
            return serviceURL
        }
        components.queryItems = query
        return components.url ?? serviceURL
    }

    /// #135: the app posts this on the main actor after every Blob World state
    /// change it publishes (a new launch-private export, a new peer feed).
    /// The embedded web view hears it and tells the page to fetch `/state` now.
    ///
    /// The page's own 1.5 s poll is a timer, and WebKit throttles the timers
    /// of a page that is visible but "visually idle" (the app's windows have
    /// stopped changing) while its window is not active, and lets its Web
    /// Content process nap. Once Blob World's frame loop sleeps (#127), that
    /// is exactly the state of an unfocused Blob World window, so a change
    /// could wait until a click made the window active. A message from the
    /// app is delivered at once, napping or not.
    public static let stateChangedNotification = Notification.Name("VisualizerBlobWorldStateChanged")
    /// The page event the host dispatches; `lifecycle.js` names the same one.
    public static let hostStateChangedEvent = "blob-world-state"
    public static let hostStateChangedScript = "window.dispatchEvent(new Event('\(hostStateChangedEvent)'))"

    /// #194 Energy saver: the host tells the page whether anything of
    /// visualizer is looked at. Paused, the page stops its `/state` poll and
    /// runs no frames, keeping the last world on screen; resumed, it fetches
    /// at once. `lifecycle.js` names the same event and global; the global
    /// covers a scene that starts after the event was sent.
    public static let hostEnergySaverEvent = "blob-world-energy"
    public static let hostEnergySaverGlobal = "blobWorldEnergyPaused"
    public static func hostEnergySaverScript(paused: Bool) -> String {
        "window.\(hostEnergySaverGlobal) = \(paused); "
            + "window.dispatchEvent(new CustomEvent('\(hostEnergySaverEvent)', { detail: { paused: \(paused) } }))"
    }

    /// Only a web view someone can see is told to fetch: a hidden view, a
    /// closed or minimised window, or one that is fully covered runs no
    /// frames anyway (the page sleeps while `document.hidden`), so waking its
    /// process for a fetch would only cost CPU. It catches up when shown.
    public static func hostSignalsStateChange(windowVisible: Bool, windowOccluded: Bool, viewHidden: Bool) -> Bool {
        windowVisible && !windowOccluded && !viewHidden
    }

    public static func allowsMainFrameNavigation(to url: URL) -> Bool {
        guard let origin = URLComponents(url: serviceURL, resolvingAgainstBaseURL: false),
              let candidate = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        return candidate.scheme == origin.scheme
            && candidate.host == origin.host
            && candidate.port == origin.port
            && candidate.user == nil
            && candidate.password == nil
    }
}
