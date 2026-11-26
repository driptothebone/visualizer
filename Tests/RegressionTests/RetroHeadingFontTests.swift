import Foundation

// Issue #7 (owner review 2026-09-29): in the Retro theme every heading draws in
// the pixel font. The theme root sets `.fontDesign(.monospaced)` for body text,
// and that design REPLACES a custom face, so a pixel role that does not reset
// it draws in SF Mono. Only the wordmark reset it; every section, panel and
// page title and every compact count drew in SF Mono. Headings that set their
// own font instead of a themed role never reached the pixel face at all.

private func headingExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: Retro heading font \(message)\n", stderr); exit(1) }
}

private func headingSource(_ path: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? sourceText(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

private let headingViewsDirectory = "visualizer/visualizer/ClaudeVisualizer/Views/"

func runRetroHeadingFontTests() {
    testEveryRetroPixelRoleResetsTheRootMonospacedDesign()
    testNoLiteralHeadingSetsItsOwnHeadingFont()
    testNamedHeadingsUseAThemedRole()
    print("Retro heading font checks passed")
}

/// Each place the skin applies the pixel face must reset the root's design on
/// the next modifier, or the face is replaced by SF Mono. The pixel roles live
/// in the vendored theme kit now (ThemedStyles.swift, Wordmark.swift).
private func testEveryRetroPixelRoleResetsTheRootMonospacedDesign() {
    let root = headingSource("Sources/TicToolsTheme/ThemeRoot.swift")
    headingExpect(root.contains(".fontDesign(retro ? .monospaced : nil)"),
                  "the kit root still sets the monospaced body design (the reason for the reset)")
    var pixelUses = 0
    for file in ["Sources/TicToolsTheme/ThemedStyles.swift", "Sources/TicToolsTheme/Wordmark.swift"] {
        let text = headingSource(file)
        headingExpect(!text.isEmpty, "\(file) is readable")
        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() where line.contains("TicToolsPixelFont.font(size:") && line.contains(".font(") {
            pixelUses += 1
            let next = index + 1 < lines.count ? lines[index + 1].trimmingCharacters(in: .whitespaces) : ""
            headingExpect(next == ".fontDesign(nil)",
                          "\(file):\(index + 1) applies the pixel face without `.fontDesign(nil)` next")
        }
    }
    headingExpect(pixelUses >= 3, "the heading, count and wordmark roles apply the pixel face (\(pixelUses))")
    // Standard keeps the exact pre-kit fonts: the app passes them as `standard:`.
    let app = headingSource(headingViewsDirectory + "VisualizerTheme.swift")
    headingExpect(app.contains("static let sectionTitle = Font.subheadline.weight(.semibold)")
                  && app.contains("static let panelTitle = Font.caption.weight(.semibold)"),
                  "the Standard heading fonts are unchanged")
}

/// A literal heading (a `Text("Word…")`) must not set the panel-title style or
/// a system-monospaced font itself; it goes through `.themedText(_:)`, which
/// keeps the identical Standard font and draws the pixel face in Retro.
/// Values and numbers (interpolated text) may stay monospaced for alignment.
private func testNoLiteralHeadingSetsItsOwnHeadingFont() {
    let views = headingSourceFiles()
    headingExpect(views.count > 20, "the app view sources are readable (\(views.count) files)")
    var offenders: [String] = []
    for (name, text) in views {
        offenders += literalHeadingOffenders(in: text).map { "\(name):\($0)" }
    }
    headingExpect(offenders.isEmpty,
                  "literal headings set their own font instead of a themed role: \(offenders.joined(separator: ", "))")

    // The scan itself catches each bad shape (so it cannot pass vacuously).
    let bad = [
        "Text(\"Budgets\")\n    .font(.system(.caption, design: .monospaced))",
        "Text(\"Costs by kind\")\n    .font(.caption.weight(.semibold))",
        "Text(\"Exit codes\")\n    .font(.caption)\n    .fontWeight(.semibold)",
        "Text(\"Where it went\")\n    .font(isRetro ? .system(.caption, design: .monospaced) : .caption)",
    ]
    for snippet in bad {
        headingExpect(literalHeadingOffenders(in: snippet).count == 1, "the scan flags: \(snippet)")
    }
    let fine = [
        "Text(\"Where it went\")\n    .themedText(.heading, standard: .panelTitle)",
        "Text(\"\\(count)\")\n    .font(.system(.caption2, design: .monospaced))",
        "Text(usdText(balance))\n    .font(.system(.caption, design: .monospaced))",
    ]
    for snippet in fine {
        headingExpect(literalHeadingOffenders(in: snippet).isEmpty, "the scan accepts: \(snippet)")
    }
}

/// The headings named in issue #7 and the ones found with it, by text.
private func testNamedHeadingsUseAThemedRole() {
    let checks: [(file: String, heading: String, role: String)] = [
        ("UsageReportsView.swift", "Text(\"Where it went\")", ".themedText(.heading, standard: .panelTitle)"),
        ("UsageReportsView.swift", "Text(\"Budgets\")", ".themedText(.heading, standard: .panelTitle)"),
        ("UsageReportsView.swift", "Text(\"Costs by kind\")", ".themedText(.heading, standard: .panelTitle)"),
        ("UsageReportsView.swift", "Text(\"How precisely it was measured\")", ".themedText(.heading, standard: .panelTitle)"),
        ("UsageReportsView.swift", "Text(\"Hermes counts usage two ways\")", ".themedText(.heading, standard: .panelTitle)"),
        ("UsageReportsView.swift", "Text(\"Subscription limits\")", ".themedText(.heading, standard: .panelTitle)"),
        ("BlobWorldView.swift", "Text(\"Blob World\")", ".themedText(.heading)"),
        ("WeeklyDetailView.swift", "Text(weekDateRange)", ".themedText(.heading)"),
        ("DashboardOverviewView.swift", "Label(title, systemImage: icon)", ".themedText(.heading, standard: .panelTitle)"),
        ("SettingsStyle.swift", "Text(title)", ".themedText(.heading, standard: .sectionTitle)"),
        ("ReportComponents.swift", "Text(title)", ".themedText(.heading, standard: .panelTitle)"),
        ("DetailSessionRowView.swift", "Text(title)", ".themedText(.heading, standard: .panelTitle)"),
    ]
    for check in checks {
        let text = headingSource(headingViewsDirectory + check.file)
        let pattern = NSRegularExpression.escapedPattern(for: check.heading)
            + "\\s*\\n\\s*" + NSRegularExpression.escapedPattern(for: check.role)
        headingExpect(text.range(of: pattern, options: .regularExpression) != nil,
                      "\(check.file): \(check.heading) uses \(check.role)")
    }
}

private func headingSourceFiles() -> [(String, String)] {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(headingViewsDirectory)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    return names.filter { $0.hasSuffix(".swift") && $0 != "VisualizerTheme.swift" }.sorted().map {
        ($0, (try? sourceText(contentsOf: root.appendingPathComponent($0), encoding: .utf8)) ?? "")
    }
}

/// Line numbers of literal `Text("Word…")` views whose next modifiers (up to
/// the first non-font modifier) set system monospace or caption semibold.
private func literalHeadingOffenders(in text: String) -> [Int] {
    let lines = text.components(separatedBy: "\n")
    var offenders: [Int] = []
    for (index, line) in lines.enumerated() {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.range(of: #"^Text\("[A-Za-z][^"\\]*"\)$"#, options: .regularExpression) != nil else { continue }
        var modifiers: [String] = []
        var cursor = index + 1
        while cursor < lines.count {
            let next = lines[cursor].trimmingCharacters(in: .whitespaces)
            guard next.hasPrefix(".font(") || next.hasPrefix(".fontWeight(") else { break }
            modifiers.append(next)
            cursor += 1
        }
        let joined = modifiers.joined(separator: " ")
        let systemMono = joined.contains("design: .monospaced")
        let panelStyle = joined.contains(".font(.caption.weight(.semibold))")
            || (modifiers.contains(".font(.caption)") && modifiers.contains(".fontWeight(.semibold)"))
        if systemMono || panelStyle { offenders.append(index + 1) }
    }
    return offenders
}
