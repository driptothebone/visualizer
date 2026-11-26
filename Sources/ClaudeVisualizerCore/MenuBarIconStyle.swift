/// The in-app brand marks (owner spec 2026-10-01): the theme picks the artwork
/// family, the sessions pick the state, and the Settings › Appearance switch
/// "Colour menu-bar icon" picks the treatment in BOTH themes.
///
/// | Where       | Retro CRT                          | Standard                        |
/// |-------------|------------------------------------|---------------------------------|
/// | Header      | pixel blob, awake, coloured        | SF `brain.fill`, purple         |
/// | Menu bar    | pixel blob: awake / sleeping       | SF `brain.fill` / `brain`       |
///
/// The dock icon (blob inside the CRT) is never drawn inside the app. The blob
/// asset names are the app's `Assets.xcassets` image sets, copied byte for byte
/// from `assets/identity/menubar/`.
public enum MenuBarIconStyle {
    public static let defaultsKey = "colourMenuBarIcon"

    public enum ArtworkState: Equatable { case awake, sleeping }
    public enum Treatment: Equatable { case coloured, monochromeTemplate }
    public enum Artwork: Equatable { case pixelBlob, brainSymbol }

    /// What the header brand slot (popover + dashboard) draws.
    public enum HeaderGlyph: Equatable {
        case asset(String)
        case symbol(String)
    }

    /// Retro draws the pixel blob, Standard the SF Symbol brain. The two
    /// themes must never look identical in the header or the menu bar.
    public static func artwork(retroTheme: Bool) -> Artwork {
        retroTheme ? .pixelBlob : .brainSymbol
    }

    /// Independent of the theme: colour on is the purple blob or purple brain,
    /// colour off is the template the menu bar tints for light or dark.
    public static func treatment(colourEnabled: Bool) -> Treatment {
        colourEnabled ? .coloured : .monochromeTemplate
    }

    /// All providers contribute; even one session with active work (its own
    /// turn or its running agents) wakes the icon. None → sleeping/idle.
    public static func artworkState(activeSessions: [Bool]) -> ArtworkState {
        activeSessions.contains(true) ? .awake : .sleeping
    }

    /// Standard menu bar: filled brain while agents run, outline when idle.
    public static func symbolName(state: ArtworkState) -> String {
        switch state {
        case .awake: return "brain.fill"
        case .sleeping: return "brain"
        }
    }

    /// Header: the small awake pixel blob in Retro (never the blob-in-CRT dock
    /// icon), the filled brain in Standard (drawn in the purple accent).
    public static func headerGlyph(retroTheme: Bool) -> HeaderGlyph {
        switch artwork(retroTheme: retroTheme) {
        case .pixelBlob: return .asset(assetName(state: .awake, treatment: .coloured))
        case .brainSymbol: return .symbol(symbolName(state: .awake))
        }
    }

    /// The blob image set for one state and treatment. The template sets carry
    /// `template-rendering-intent: template`, so macOS tints them for a light or
    /// dark menu bar; the coloured sets render as drawn.
    public static func assetName(state: ArtworkState, treatment: Treatment) -> String {
        switch (state, treatment) {
        case (.awake, .coloured): return "MenuBarBlobAwakeColour"
        case (.sleeping, .coloured): return "MenuBarBlobSleepingColour"
        case (.awake, .monochromeTemplate): return "MenuBarBlobAwakeTemplate"
        case (.sleeping, .monochromeTemplate): return "MenuBarBlobSleepingTemplate"
        }
    }
}
