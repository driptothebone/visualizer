import Foundation
import ClaudeVisualizerCore

// Source-structure checks care about controls and wiring, not whether a label
// is a literal or its standard Apple localization wrapper. Keep their old
// assertions intact; remove only our display wrapper from read source text.
func sourceText(contentsOf url: URL, encoding: String.Encoding = .utf8) throws -> String {
    let text = try String(contentsOf: url, encoding: encoding)
    return text.replacingOccurrences(
        of: #"String\(localized:\s*("(?:\\.|[^"\\])*"),\s*bundle:\s*VisualizerLocalization\.bundle\)"#,
        with: "$1", options: .regularExpression)
        .replacingOccurrences(
            of: #"VisualizerLocalization\.text\(("(?:\\.|[^"\\])*")\)"#,
            with: "$1", options: .regularExpression)
        .replacingOccurrences(
            of: #"VisualizerLocalization\.text\(([A-Za-z_][A-Za-z0-9_.]*)\)"#,
            with: "$1", options: .regularExpression)
}

func sourceText(contentsOfFile path: String, encoding: String.Encoding = .utf8) throws -> String {
    try sourceText(contentsOf: URL(fileURLWithPath: path), encoding: encoding)
}

func runNativeLocalizationTests() {
    func check(_ condition: Bool, _ message: String) {
        if !condition { fputs("FAIL: localization: \(message)\n", stderr); exit(1) }
    }
    let bundle = VisualizerLocalization.bundle
    check(bundle.localizations.contains("en") && bundle.localizations.contains("fr"), "both languages are packaged")
    let en = Bundle(path: bundle.path(forResource: "en", ofType: "lproj")!)!
    let fr = Bundle(path: bundle.path(forResource: "fr", ofType: "lproj")!)!
    check(VisualizerLocalization.text("Settings", bundle: en) == "Settings", "English fallback")
    check(VisualizerLocalization.text("Settings", bundle: fr) == "Réglages", "French lookup")
    check(VisualizerLocalization.text("Theme", bundle: fr) == "Thème"
          && VisualizerLocalization.text("Accent colour", bundle: fr) == "Couleur d’accent"
          && VisualizerLocalization.text("CRT refresh sweep", bundle: fr) == "Balayage CRT",
          "the shared Appearance controls use the French app bundle")
    check(VisualizerLocalization.text("Active tasks", bundle: fr) == "Tâches actives", "French dashboard")
    check(VisualizerLocalization.text("Show in Dock", bundle: fr) == "Afficher dans le Dock", "French Settings")
    check(VisualizerLocalization.text("claude-fable-5", bundle: fr) == "claude-fable-5", "unknown identifiers are unchanged")
    check(String(format: VisualizerLocalization.text("Different %@ account on %@", bundle: fr), "Claude", "Studio") == "Compte Claude distinct sur Studio"
          && VisualizerLocalization.text("No reading yet", bundle: fr) == "Aucun relevé",
          "Diagnostics distinguishes an additional account from a missing reading")
    let formatted = String(format: VisualizerLocalization.text("%@ min ago", bundle: fr), "5")
    check(formatted == "il y a 5 min", "interpolation")
    check(Bundle.preferredLocalizations(from: ["en", "fr"], forPreferences: ["fr-CH"]).first == "fr", "regional French follows system preference")
    check(Bundle.preferredLocalizations(from: ["en", "fr"], forPreferences: ["de"]).first == "en", "unsupported language falls back to English")
    print("Native localization checks passed: packaged en/fr, system preference, fallback, Settings, Dashboard and interpolation")
}
