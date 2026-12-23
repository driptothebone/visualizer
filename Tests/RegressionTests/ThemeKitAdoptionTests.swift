import Foundation
import CoreText
import ClaudeVisualizerCore
import VisualizerTestSupport
import TicToolsTheme

// Theme adoption (2026-10-04, owner green light): Visualizer wears the shared
// suite theme kit (vendored at Sources/TicToolsTheme, kit 1.2.1). Retro CRT
// stays the default and Standard is opt-in; the CRT refresh sweep is a
// Settings switch, on by default and off under Reduce Motion; Standard
// controls use the app's colour unless the owner picks the system accent.
// These checks carry the earlier wordmark / scanline / sweep locks over to the
// kit's copies and lock how the app uses them.

private func themeExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: theme kit adoption: \(message)\n", stderr); exit(1) }
}

private let themeRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func themeSource(_ path: String) -> String {
    (try? sourceText(contentsOf: themeRepositoryRoot.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

private let themeViews = "visualizer/visualizer/ClaudeVisualizer/Views/"

func runThemeKitAdoptionTests() {
    testThemeSettingsDefaults()
    testThemeSettingsInTheCatalogue()
    testVendoredKitIsTheOnlyThemeSource()
    testAppSurfacesUseTheKitRoot()
    testKitWordmarkIsTheApprovedTitle()
    testKitScanlinesFollowTheGlass()
    testKitTitleEdgesFadeOverThreeShades()
    testKitSweepScheduleAlwaysAdvances()
    print("Theme kit adoption checks passed")
}

/// Existing owners keep their stored theme; missing or unknown values are
/// Retro; the sweep defaults on; the accent defaults to the app's colour.
private func testThemeSettingsDefaults() {
    let scratch = IsolatedDefaults("theme-defaults")
    defer { scratch.remove() }
    let defaults = scratch.defaults

    let fresh = ThemePreferences.resolve(defaults: defaults)
    themeExpect(fresh.theme == .retro && fresh.crtSweepEnabled && fresh.accentChoice == .app,
                "a new install is Retro CRT, sweep on, app colour")
    themeExpect(VisualTheme.defaultsKey == "visualTheme", "the key Visualizer always used, so stored choices carry over")

    defaults.set("standard", forKey: VisualTheme.defaultsKey)
    themeExpect(ThemePreferences.resolve(defaults: defaults).theme == .standard, "an owner's stored Standard is kept")
    defaults.set("retro", forKey: VisualTheme.defaultsKey)
    themeExpect(ThemePreferences.resolve(defaults: defaults).theme == .retro, "an owner's stored Retro is kept")
    for unknown in ["purple", "", "Retro", "dark"] {
        defaults.set(unknown, forKey: VisualTheme.defaultsKey)
        themeExpect(ThemePreferences.resolve(defaults: defaults).theme == .retro, "unknown theme \(unknown.debugDescription) is Retro")
    }
    defaults.set(42, forKey: VisualTheme.defaultsKey)
    themeExpect(ThemePreferences.resolve(defaults: defaults).theme == .retro, "a non-text theme value is Retro")

    defaults.set(false, forKey: ThemePreferences.sweepDefaultsKey)
    themeExpect(!ThemePreferences.resolve(defaults: defaults).crtSweepEnabled, "a stored sweep Off is kept")
    defaults.set("yes", forKey: ThemePreferences.sweepDefaultsKey)
    themeExpect(ThemePreferences.resolve(defaults: defaults).crtSweepEnabled, "a non-boolean sweep value is On")

    defaults.set("system", forKey: AccentChoice.defaultsKey)
    themeExpect(ThemePreferences.resolve(defaults: defaults).accentChoice == .system, "a stored System accent is kept")
    defaults.set("pink", forKey: AccentChoice.defaultsKey)
    themeExpect(ThemePreferences.resolve(defaults: defaults).accentChoice == .app, "an unknown accent choice is the app colour")

    // The sweep runs only in Retro, with the switch on, and never under Reduce Motion.
    themeExpect(ThemePreferences.effectiveSweep(theme: .retro, crtSweepEnabled: true, reduceMotion: false),
                "Retro + on + motion allowed sweeps")
    themeExpect(!ThemePreferences.effectiveSweep(theme: .retro, crtSweepEnabled: true, reduceMotion: true),
                "Reduce Motion stops the sweep")
    themeExpect(!ThemePreferences.effectiveSweep(theme: .standard, crtSweepEnabled: true, reduceMotion: false),
                "Standard never sweeps")
    themeExpect(!ThemePreferences.effectiveSweep(theme: .retro, crtSweepEnabled: false, reduceMotion: false),
                "the switch turns it off")

    // Standard tints controls with Visualizer's purple unless the owner picks the system accent.
    themeExpect(TicToolsBrand.visualizer.accent.hex == "#E24BFF", "Visualizer's accent is its chrome purple")
    themeExpect(TicToolsBrand.visualizer.standardAccent(dark: false) == TicToolsBrand.visualizer.accent
                && TicToolsBrand.visualizer.standardAccent(dark: true) == TicToolsBrand.visualizer.accent,
                "the purple holds 3:1 on white, so Standard uses it as is in both modes")
    themeExpect(ThemePreferences.controlTint(brand: .visualizer, theme: .standard, accentChoice: .system) == nil,
                "System accent adds no tint at all")
    themeExpect(AppearanceSettingsSection<EmptyViewStandIn>.accentPickerShows(stored: "system", theme: .retro) == .app,
                "Retro always shows (and wears) the app colour")
}

/// `AppearanceSettingsSection`'s statics need a concrete generic argument; the
/// rows themselves are never built here.
private typealias EmptyViewStandIn = Never

/// The two new appearance settings are first-class settings: the CLI reads and
/// writes them, with the same defaults as the app.
private func testThemeSettingsInTheCatalogue() {
    let accent = SettingsCatalog.spec("display.accent-colour")
    themeExpect(accent?.page == "display" && accent?.defaultValue == .string("app"), "display.accent-colour defaults to app")
    let sweep = SettingsCatalog.spec("display.crt-sweep")
    themeExpect(sweep?.page == "display" && sweep?.defaultValue == .bool(true), "display.crt-sweep defaults to on")
    themeExpect(SettingsCatalog.spec("display.theme")?.defaultValue == .string("retro"), "display.theme still defaults to retro")

    let control = themeSource("visualizer/visualizer/ClaudeVisualizer/Services/AppControlSettings.swift")
    themeExpect(control.contains("case \"display.accent-colour\": defaults.set(text, forKey: AccentChoice.defaultsKey)")
                && control.contains("case \"display.crt-sweep\": defaults.set(on, forKey: ThemePreferences.sweepDefaultsKey)"),
                "the CLI writes the kit's own keys")
    themeExpect(control.contains("VisualTheme(storedValue: defaults.string(forKey: VisualTheme.defaultsKey))"),
                "the CLI reads the theme leniently, like the app (unknown = Retro)")
}

/// One theme source: the vendored kit. The app's own copies are gone.
private func testVendoredKitIsTheOnlyThemeSource() {
    themeExpect(TicToolsThemeKit.version == "1.2.4", "the vendored kit is 1.2.4")
    let fm = FileManager.default
    let kit = themeRepositoryRoot.appendingPathComponent("Sources/TicToolsTheme")
    for file in ["TicToolsTheme.swift", "ThemeRoot.swift", "Controls.swift", "RetroMenuPresentation.swift", "Wordmark.swift",
                 "Resources/PressStart2P-Regular.ttf", "Resources/PressStart2P-OFL.txt"] {
        themeExpect(fm.fileExists(atPath: kit.appendingPathComponent(file).path), "the kit copy has \(file)")
    }
    for gone in [themeViews + "RetroTheme.swift", themeViews + "ThemedMenuPicker.swift",
                 "Sources/ClaudeVisualizerCore/RetroTitlePixels.swift", "Sources/ClaudeVisualizerCore/RetroScanlines.swift",
                 "Sources/ClaudeVisualizerCore/RetroSweepTiming.swift", "Sources/ClaudeVisualizerCore/RetroWordmarkGeometry.swift"] {
        themeExpect(!fm.fileExists(atPath: themeRepositoryRoot.appendingPathComponent(gone).path), "\(gone) is removed")
    }
    let package = themeSource("Package.swift")
    themeExpect(package.contains("name: \"TicToolsTheme\"") && package.contains(".copy(\"Resources/PressStart2P-Regular.ttf\")")
                && package.contains("dependencies: [\"ClaudeVisualizerCore\", \"TicToolsTheme\"]"),
                "SwiftPM builds the kit with its font and the app links it")
    let project = themeSource("visualizer/visualizer.xcodeproj/project.pbxproj")
    themeExpect(project.contains("productName = TicToolsTheme;") && project.contains("TicToolsTheme in Frameworks"),
                "the Xcode app target links the kit too")
}

/// Every surface root is the kit's, with Visualizer's brand; the popover and
/// the Blob World window stay still; the web views carve out the glass.
private func testAppSurfacesUseTheKitRoot() {
    let detail = themeSource(themeViews + "DetailWindowView.swift")
    themeExpect(detail.contains(".themeRoot(brand: .visualizer, allowsSweep: EnergySaverRules.admitsSweep(pausesDisplay: EnergySaver.shared.pausesDisplay))\n"),
                "the dashboard root (sweep allowed unless the energy saver pauses the display)")
    themeExpect(detail.contains(".background(VisualizerWindowChrome(theme: visualTheme))"), "the dashboard window chrome")
    themeExpect(detail.contains("ThemedBrandHeader(brand: .visualizer) { AppGlyph() }"), "the dashboard header")
    themeExpect(detail.contains("ThemedSectionHeader(title, summary: summary, isExpanded: isExpanded)"),
                "dashboard sections use the kit's section header")
    themeExpect(detail.contains(".crtGlassExclusion()"), "the embedded Blob World carves out the glass")

    let popover = themeSource(themeViews + "SessionListView.swift")
    themeExpect(popover.contains(".themeRoot(brand: .visualizer, allowsSweep: false)")
                && popover.contains("ThemedBrandHeader(brand: .visualizer) { AppGlyph() }"),
                "the popover: kit root without the sweep, kit header")
    let window = themeSource(themeViews + "BlobWorldWindowView.swift")
    themeExpect(window.contains(".themeRoot(brand: .visualizer, allowsSweep: false)")
                && window.contains(".crtGlassExclusion()"), "the Blob World window")
    themeExpect(themeSource(themeViews + "BlobWorldView.swift").contains(".crtGlassExclusion()"),
                "the full Blob World page carves out the glass")

    let display = themeSource(themeViews + "DisplaySettingsView.swift")
    themeExpect(display.contains("AppearanceSettingsSection {") && display.contains("title: \"Colour menu-bar icon\""),
                "Settings › Appearance uses the kit's Appearance group with the menu-bar row inside")

    let appearance = themeSource("Sources/TicToolsTheme/AppearanceSettingsSection.swift")
    themeExpect(!appearance.contains("theme.detail") && !appearance.contains("sweepDetail")
                && !appearance.contains("accentDetail") && !appearance.contains("title: \"Appearance\"")
                && appearance.contains("detail: theme.isRetro ? label(\"Fixed in Retro CRT\") : nil")
                && display.contains(".localized(in: VisualizerLocalization.bundle)"),
                "the appearance controls keep only the fixed Retro accent note, in the app's language")

    let chrome = themeSource(themeViews + "VisualizerTheme.swift")
    themeExpect(chrome.contains("window.titleVisibility = .hidden")
                && chrome.contains("window.titlebarAppearsTransparent = retro")
                && chrome.contains("window.backgroundColor = retro ? NSColor(CRTPalette.floor) : .windowBackgroundColor"),
                "the title text stays hidden in both themes (#61); Retro blends the title bar into the floor")

    let style = themeSource(themeViews + "SettingsStyle.swift")
    themeExpect(style.contains(".toggleStyle(.themedSwitch)") && style.contains("buttonStyle(.themed)")
                && style.contains("StatusIndicator(status.statusTone)"),
                "Settings rows use the kit switch, button and status glyphs")

    // No native-looking controls left on the converted surfaces.
    let viewsURL = themeRepositoryRoot.appendingPathComponent(themeViews)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: viewsURL.path)) ?? []
    var leftovers: [String] = []
    for name in names where name.hasSuffix(".swift") {
        let text = (try? sourceText(contentsOf: viewsURL.appendingPathComponent(name), encoding: .utf8)) ?? ""
        for pattern in [".textFieldStyle(.roundedBorder)", ".toggleStyle(.switch)", ".pickerStyle(.segmented)",
                        ".pickerStyle(.menu)", ".buttonStyle(.bordered)", "visualThemeRoot", "RetroPalette", "retroHUD"]
            where text.contains(pattern) {
            leftovers.append("\(name): \(pattern)")
        }
    }
    themeExpect(leftovers.isEmpty, "no pre-kit controls or theme calls left: \(leftovers.joined(separator: ", "))")
}

/// The kit's wordmark is Visualizer's approved title: VISUALIZER in the
/// #F6F3FF face, teal left and chrome purple right, 2pt per font pixel.
private func testKitWordmarkIsTheApprovedTitle() {
    let brand = TicToolsBrand.visualizer
    themeExpect(brand.name == "Visualizer" && brand.wordmark == "VISUALIZER", "name and wordmark")
    themeExpect(brand.wordmarkFace.hex == "#F6F3FF", "the face Visualizer ships")
    themeExpect(PixelTitleGeometry.width(for: brand.wordmark, fontPixel: 2) == 160,
                "one 16pt cell per letter at the header size")
}

/// The glass's raster (a 1pt row every 3pt from y=1 at 20%), unchanged.
private func testKitScanlinesFollowTheGlass() {
    typealias R = RetroScanlines
    themeExpect(R.pitch == 3 && R.firstRow == 1 && R.thickness == 1 && R.glassOpacity == 0.2,
                "the glass raster is unchanged: a 1pt row every 3pt from y=1 at 20%")
    themeExpect(R.rows(originY: 0, height: 10) == [1, 4, 7], "the glass rows from the root's top")
    themeExpect(R.rows(originY: 13, height: 16) == [0, 3, 6, 9, 12, 15], "a view's rows are the root's rows, shifted")
    themeExpect(R.rows(originY: 14, height: 4) == [2], "a row ending at the view's top is not counted")
    themeExpect(R.rows(originY: 13.5, height: 3) == [-0.5, 2.5], "a row straddling the top edge is kept")
    themeExpect(R.rows(originY: 5, height: 0).isEmpty, "no rows for an empty view")
    for origin in stride(from: -7.0, through: 40, by: 1) {
        let rows = R.rows(originY: origin, height: 16)
        themeExpect(rows.allSatisfy { $0 == $0.rounded() && Int($0 + origin - R.firstRow) % 3 == 0 },
                    "on whole-point origins every row is on the root's raster (\(origin))")
    }
    themeExpect(R.wordmarkOpacity > 0 && R.wordmarkOpacity <= 0.35, "the wordmark's extra dimming stays subtle")
}

/// The approved three-shade edge fade (80/50/22 % toward the floor), now one
/// POINT per step at every scale (owner, 2026-10-04: the chunky 1x look).
private func testKitTitleEdgesFadeOverThreeShades() {
    typealias P = RetroTitlePixels
    themeExpect(P.floor.hex == "#06050B" && P.teal.hex == "#26E8FF", "floor and the shared teal edge")
    themeExpect(P.fadeKeep == [0.80, 0.50, 0.22], "the approved strength, inner to outer")
    themeExpect(P.fade(P.teal).map(\.hex) == ["#20BBCE", "#167785", "#0D3741"], "teal shades")
    themeExpect(P.fade(TicToolsBrand.visualizer.accent).map(\.hex) == ["#B63DCE", "#742885", "#361441"], "purple shades")
    themeExpect((0..<3).map { P.stepOffset($0) } == [1, 2, 3] && P.fadeReach == 3,
                "one point per step on every display (the 1x title, scaled 2x2 on Retina)")

    let fontURL = themeRepositoryRoot.appendingPathComponent("Sources/TicToolsTheme/Resources/PressStart2P-Regular.ttf")
    guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(fontURL as CFURL) as? [CTFontDescriptor],
          let descriptor = descriptors.first else {
        themeExpect(false, "the kit's pixel font loads for the block check")
        return
    }
    let font = CTFontCreateWithFontDescriptor(descriptor, 8, nil)
    let blocks = P.blocks(for: "VISUALIZER", font: font, fontPixel: 2)
    themeExpect(!blocks.isEmpty, "the face's own bitmaps give the letters")
    themeExpect(blocks.allSatisfy { b in [b.x, b.y, b.w, b.h].allSatisfy { $0 == $0.rounded() } },
                "every block is whole points: crisp at 1x and 2x")
    themeExpect(blocks.allSatisfy { $0.y >= 0 && $0.y + $0.h <= 14 && $0.x >= 0 && $0.x + $0.w <= 160 },
                "blocks stay inside the capitals and the word's cells")
    let e = P.glyphBitmap("E", font: font).map { $0.map { $0 ? "#" : "." }.joined() }
    themeExpect(e[0] == "#######." && e[1] == "##......" && e[3] == "######.." && e[7] == "........",
                "E from the face's own 8x8 bitmap")
}

/// s125 hang: the sweep schedule once repeated one date forever and pinned the
/// main thread. Walk the kit's schedule across real cycles, including the exact
/// rest→travel boundaries: every step moves forward, within one rest period.
private func testKitSweepScheduleAlwaysAdvances() {
    let period = RetroSweepTiming.period
    let cycle = (811_000_000 / period).rounded(.down) * period
    let starts: [TimeInterval] = [0, 811_000_000, 811_000_000.123_456, cycle, cycle + RetroSweepTiming.travel, cycle - 1e-7]
    for start in starts {
        for lowFrequency in [false, true] {
            var date = Date(timeIntervalSinceReferenceDate: start)
            for step in 0..<2_000 {
                let next = RetroSweepTiming.nextEntry(after: date, lowFrequency: lowFrequency)
                let delta = next.timeIntervalSince(date)
                guard delta > 0 && delta <= RetroSweepTiming.rest + 0.2 else {
                    themeExpect(false, "sweep schedule must advance by (0, rest]: start \(start) step \(step) delta \(delta)")
                    return
                }
                date = next
            }
        }
    }
    themeExpect(RetroSweepTiming.travel == 9 && RetroSweepTiming.rest == 2.6, "Blob World's rhythm: 9s travel, 2.6s rest")
    themeExpect(RetroSweepTiming.progress(at: Date(timeIntervalSinceReferenceDate: 0)) == 0, "a pass starts at progress 0")
    themeExpect(RetroSweepTiming.progress(at: Date(timeIntervalSinceReferenceDate: RetroSweepTiming.travel + 1)) == nil,
                "the band is off-screen during rest")
}
