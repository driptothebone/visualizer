@testable import ClaudeVisualizerCore
import Foundation
import XCTest

/// Issue #5, PR #8 review 1 finding 4 (roster part), design check 3: the Mac
/// dashboard gets an Antigravity section like OpenCode's, right after it, with
/// one new optional Show / Auto / Hide setting, no limits and no week block,
/// and `antigravity` kept out of the web dashboard's `providerOrder`. These
/// cover the states the design check listed: fresh install, a saved order
/// from an older build, OpenCode moved or hidden, a downgrade, and the web
/// export. (The SwiftUI section itself is Mac-only; RegressionTests pin it.)
final class LinuxGemini5SectionTests: XCTestCase {
    /// The section order an older build (before Antigravity) knows.
    private static let olderBuildSections = ["overview", "claude", "codex", "otherPlans", "hermes", "opencode",
                                             "blobWorld", "analytics", "usageReports"]
    private static let olderBuildProviders = ["claude", "codex", "otherPlans", "hermes", "opencode"]

    /// An older build's parse of a saved order: unknown names are dropped
    /// (`compactMap(DashboardSection(rawValue:))` there), the rest kept as is.
    private func olderBuildReads(_ raw: String, known: [String]) -> [String] {
        raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter(known.contains)
    }

    private func names(_ order: DashboardSectionOrder) -> [String] { order.items.map(\.rawValue) }

    func testAFreshInstallListsAntigravityRightAfterOpenCode() throws {
        XCTAssertEqual(names(.standard), ["overview", "claude", "codex", "otherPlans", "hermes", "opencode",
                                          "antigravity", "blobWorld", "analytics", "usageReports"])
        XCTAssertEqual(ProviderOrder.standard.items.map(\.rawValue), Self.olderBuildProviders + ["antigravity"])
        XCTAssertEqual(DashboardSectionOrder.standard.providerOrder, .standard)
        XCTAssertEqual(DashboardSection.antigravity.title, "Antigravity")
        XCTAssertTrue(DashboardSection.antigravity.detail.contains("Auto"))
        XCTAssertTrue(DashboardSection.antigravity.isTool)
        XCTAssertTrue(DashboardSection.antigravity.autoFollowsActivity)
        XCTAssertFalse(DashboardSection.antigravity.hasLimits, "no source reports Google limits")
        XCTAssertEqual(DashboardSection.antigravity.providerItem, .antigravity)
        XCTAssertEqual(DashboardSection(.antigravity), .antigravity)

        // The agent CLI's catalogue lists the same sections and one new
        // Show / Auto / Hide setting that defaults to Auto.
        XCTAssertEqual(SettingsCatalog.sections, DashboardSection.allCases.map(\.rawValue))
        let spec = try XCTUnwrap(SettingsCatalog.spec("display.section-antigravity"))
        XCTAssertEqual(spec.kind, .enumeration(["auto", "show", "hide"]))
        XCTAssertEqual(spec.defaultValue, .string("auto"))
        XCTAssertEqual(SettingsCatalog.spec("display.section-order")?.defaultValue, .list(names(.standard)))
    }

    func testASavedOrderFromAnOlderBuildGetsAntigravityRightAfterOpenCode() {
        // The older build's default, saved as is.
        let oldDefault = Self.olderBuildSections.joined(separator: ",")
        XCTAssertEqual(DashboardSectionOrder(rawValue: oldDefault), .standard)

        // A custom order: everything the owner arranged stays put, and
        // Antigravity lands right after OpenCode.
        let custom = "usageReports,hermes,overview,claude,codex,opencode,otherPlans,blobWorld,analytics"
        XCTAssertEqual(names(DashboardSectionOrder(rawValue: custom)!),
                       ["usageReports", "hermes", "overview", "claude", "codex", "opencode", "antigravity",
                        "otherPlans", "blobWorld", "analytics"])

        // OpenCode moved to the top: Antigravity follows it there, not the
        // last of its default predecessors.
        let openCodeFirst = "opencode,overview,claude,codex,otherPlans,hermes,blobWorld,analytics,usageReports"
        XCTAssertEqual(names(DashboardSectionOrder(rawValue: openCodeFirst)!),
                       ["opencode", "antigravity", "overview", "claude", "codex", "otherPlans", "hermes",
                        "blobWorld", "analytics", "usageReports"])
        // OpenCode dragged to the bottom.
        let openCodeLast = "overview,claude,codex,otherPlans,hermes,blobWorld,analytics,usageReports,opencode"
        XCTAssertEqual(names(DashboardSectionOrder(rawValue: openCodeLast)!).suffix(2), ["opencode", "antigravity"])

        // The popover / analytics provider order of an older build.
        XCTAssertEqual(ProviderOrder(rawValue: "opencode,hermes,claude,codex,otherPlans")?.items.map(\.rawValue),
                       ["opencode", "antigravity", "hermes", "claude", "codex", "otherPlans"])
        XCTAssertEqual(ProviderOrder(rawValue: Self.olderBuildProviders.joined(separator: ",")), .standard)

        // A settings file from before #72 (no section order): the legacy
        // provider order carries over with Antigravity after OpenCode.
        let legacy = ProviderOrder(rawValue: "codex,opencode,claude,otherPlans,hermes")!
        let migrated = DashboardSectionOrder.resolved(stored: nil, legacyProviderOrder: legacy)
        XCTAssertEqual(names(migrated), ["overview", "codex", "opencode", "antigravity", "claude", "otherPlans",
                                         "hermes", "blobWorld", "analytics", "usageReports"])
        XCTAssertEqual(migrated.providerOrder, legacy)
    }

    func testOpenCodeHiddenOrEmptyLeavesTheAntigravitySectionOnItsOwnRule() {
        // Hiding OpenCode is a visibility choice, not an order: the saved
        // order still holds both, and the layouts draw Antigravity alone.
        let visible = DashboardSectionOrder.standard.items.filter { $0 != .opencode }
        XCTAssertEqual(DashboardSectionOrder.blocks(for: visible, limitsOnTop: false).filter { $0 == .section(.antigravity) }.count, 1)
        let onTop = DashboardSectionOrder.blocks(for: visible, limitsOnTop: true)
        XCTAssertNotNil(onTop.firstIndex(of: .section(.antigravity)))
        XCTAssertTrue(DashboardBlock.section(.antigravity).isToolGroup)
        XCTAssertEqual(onTop.filter { $0 == .limits }.count, 1, "the accounts' one limits block; Antigravity adds none")
        // Antigravity alone never makes a limits block.
        XCTAssertEqual(DashboardSectionOrder.blocks(for: [.overview, .antigravity], limitsOnTop: true),
                       [.section(.overview), .section(.antigravity)])

        // Show / Auto / Hide: Auto follows listed Antigravity rows (any
        // lifecycle), whatever OpenCode's choice is.
        func visibleFor(_ mode: ActivitySourceVisibilityMode, rows: Bool) -> Bool {
            ActivitySourceVisibilityRules.isVisible(source: .antigravity, mode: mode,
                                                    evidence: ActivitySourceEvidence(hasLiveActivity: rows))
        }
        XCTAssertTrue(visibleFor(.auto, rows: true))
        XCTAssertFalse(visibleFor(.auto, rows: false), "Auto hides a section with no row")
        XCTAssertTrue(visibleFor(.show, rows: false), "Show keeps an honest empty section")
        XCTAssertFalse(visibleFor(.hide, rows: true), "Hide removes it")
    }

    func testADowngradeDropsOnlyTheAntigravityNameAndTheNextUpgradePutsItBack() {
        // The owner's order in this build, with Antigravity moved to the top.
        let saved = DashboardSectionOrder.standard.moving(.antigravity, to: .overview).moving(.usageReports, to: .codex)
        XCTAssertEqual(saved.items.first, .antigravity)

        // An older build reads it: only the unknown name goes, every other
        // section keeps the owner's relative order.
        let olderRead = olderBuildReads(saved.rawValue, known: Self.olderBuildSections)
        XCTAssertEqual(olderRead, names(saved).filter { $0 != "antigravity" })
        XCTAssertEqual(Set(olderRead), Set(Self.olderBuildSections))

        // If the older build re-saves, the next upgrade reads that file:
        // Antigravity is back after OpenCode, nothing else moves.
        let upgraded = DashboardSectionOrder(rawValue: olderRead.joined(separator: ","))!
        XCTAssertEqual(names(upgraded).filter { $0 != "antigravity" }, olderRead)
        let openCode = upgraded.items.firstIndex(of: .opencode)!
        XCTAssertEqual(upgraded.items[openCode + 1], .antigravity)

        // The provider order key the popover reads behaves the same way.
        let providers = saved.providerOrder
        XCTAssertEqual(olderBuildReads(providers.rawValue, known: Self.olderBuildProviders),
                       providers.items.map(\.rawValue).filter { $0 != "antigravity" })
    }

    func testTheWebDashboardNeverReceivesTheAntigravityName() throws {
        // Today's web dashboard refuses a whole `providerOrder` with any name
        // outside PROVIDER_ORDER_DEFAULT. Read that list from the page itself.
        let page = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("dashboard/index.html"), encoding: .utf8)
        let line = try XCTUnwrap(page.components(separatedBy: "\n").first { $0.hasPrefix("const PROVIDER_ORDER_DEFAULT = [") })
        let webNames = line.components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
        XCTAssertEqual(webNames, Self.olderBuildProviders)
        XCTAssertEqual(ProviderOrder.webKnownItems.map(\.rawValue), webNames)

        let orders: [ProviderOrder] = [.standard,
                                       ProviderOrder.standard.moving(.antigravity, to: .codex),
                                       ProviderOrder.standard.moving(.codex, by: -1)]
        for order in orders {
            XCTAssertFalse(order.exportKeys.contains("antigravity"))
            XCTAssertTrue(order.exportKeys.allSatisfy(webNames.contains), "every exported name is one the page accepts")
            XCTAssertEqual(Set(order.exportKeys).count, webNames.count, "every name the page knows, once")
            XCTAssertEqual(ProviderOrder.fromExport(order.exportKeys)?.exportKeys, order.exportKeys)
        }
        // The default order still exports as the page's default (no custom order).
        XCTAssertEqual(ProviderOrder.standard.exportKeys, webNames)

        // A state file from a newer build carrying the name: the in-process
        // dashboard projection forwards only the names the page knows.
        let export: [String: Any] = ["schemaVersion": 1, "machineName": "This Mac", "sessions": [],
                                     "providerOrder": ["antigravity", "codex", "claude", "otherPlans", "hermes", "opencode"]]
        let dto = try DashboardStateDTO(legacyExport: try JSONSerialization.data(withJSONObject: export))
        let projected = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(dto)) as? [String: Any]
        XCTAssertEqual(projected?["providerOrder"] as? [String], ["codex", "claude", "otherPlans", "hermes", "opencode"])
    }

    func testAnalyticsMapsTheAntigravitySeriesToItsEntry() {
        XCTAssertEqual(ProviderOrder.item(forUsageSeries: "Antigravity"), .antigravity)
        XCTAssertEqual(ProviderOrder.item(forUsageSeries: "antigravity"), .antigravity)
        let order = ProviderOrder.standard.moving(.antigravity, to: .codex)
        XCTAssertEqual(order.orderedUsageSeries(["Codex CLI", "Antigravity", "Local"], key: { $0 }),
                       ["Antigravity", "Codex CLI", "Local"])
    }
}
