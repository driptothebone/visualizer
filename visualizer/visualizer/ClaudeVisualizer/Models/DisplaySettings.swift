import Foundation
import ClaudeVisualizerCore

/// User preferences for what the UI shows. Persisted privately and atomically at
/// `~/Library/Application Support/visualizer/display-settings.json`.
@Observable
@MainActor
final class DisplayPreferences {
    static let shared = DisplayPreferences()

    private var rateLimitRows: ProviderRateLimitRowSelection { didSet { persist() } }

    var showNousGauges: Bool {
        get { rateLimitRows.nousGauges }
        set { rateLimitRows.nousGauges = newValue }
    }

    var showClaudeFiveHourRow: Bool {
        get { rateLimitRows.claudeFiveHour }
        set { rateLimitRows.claudeFiveHour = newValue }
    }
    var showClaudeWeeklyRow: Bool {
        get { rateLimitRows.claudeWeekly }
        set { rateLimitRows.claudeWeekly = newValue }
    }
    var showClaudeFableRow: Bool {
        get { rateLimitRows.claudeFable }
        set { rateLimitRows.claudeFable = newValue }
    }
    var showCodexFiveHourRow: Bool {
        get { rateLimitRows.codexFiveHour }
        set { rateLimitRows.codexFiveHour = newValue }
    }
    var showCodexWeeklyRow: Bool {
        get { rateLimitRows.codexWeekly }
        set { rateLimitRows.codexWeekly = newValue }
    }

    /// Plan 5 capacity connector: ACTIVITY (may a bounded read-only child run at
    /// all) and DISPLAY (is its row shown) are independent, and both are
    /// additive to this file so an existing settings file keeps working.
    /// Default-safe: inactive and undisclosed, so nothing changes until the owner
    /// turns it on.
    var codexCapacityConnectorEnabled: Bool { didSet { persist() } }
    var codexCapacityConnectorDisplayEnabled: Bool { didSet { persist() } }
    var codexCapacityConnectorDisclosureAccepted: Bool { didSet { persist() } }

    /// Plan 6 — the experimental GLM capacity connector. Additive and
    /// default-safe exactly like the Codex pair: an existing settings file
    /// decodes to an INACTIVE, undisclosed connector, so upgrading the app
    /// performs zero credential reads and zero network requests until the owner
    /// turns it on and accepts the disclosure.
    var glmCapacityConnectorEnabled: Bool { didSet { persist() } }
    var glmCapacityConnectorDisplayEnabled: Bool { didSet { persist() } }
    var glmCapacityConnectorDisclosureAccepted: Bool { didSet { persist() } }

    /// Plan 14 — the opt-in Kimi Code capacity connector. Additive and
    /// default-safe exactly like the Codex and GLM pairs: an existing settings
    /// file decodes to an INACTIVE, undisclosed connector, so upgrading the app
    /// performs zero credential reads and zero network requests until the owner
    /// turns it on and accepts the disclosure.
    var kimiCapacityConnectorEnabled: Bool { didSet { persist() } }
    var kimiCapacityConnectorDisplayEnabled: Bool { didSet { persist() } }
    var kimiCapacityConnectorDisclosureAccepted: Bool { didSet { persist() } }

    /// The pure toggle bundle the coordinator consumes.
    var connectorToggles: SubscriptionConnectorToggles {
        SubscriptionConnectorToggles(
            // The existing Codex weekly account limit already comes from the
            // proven Hermes/Codex account lane. The separate app-server reader
            // is version-pinned, currently unsupported, and must not leak a
            // diagnostic row or launch a maintenance-capable child from normal
            // UI. Keep its stored keys only for backward-compatible decoding.
            connectorEnabled: false,
            displayEnabled: false,
            disclosureAccepted: false
        )
    }

    /// The GLM lane's own bundle. Activity and display stay independent for this
    /// lane too, and it can never be enabled without its own acknowledgement.
    var glmConnectorToggles: SubscriptionConnectorToggles {
        SubscriptionConnectorToggles(
            connectorEnabled: glmCapacityConnectorEnabled,
            displayEnabled: glmCapacityConnectorDisplayEnabled,
            disclosureAccepted: glmCapacityConnectorDisclosureAccepted
        )
    }

    /// The Kimi lane's own bundle. Activity and display stay independent for
    /// this lane too, and it can never be enabled without its own acknowledgement.
    var kimiConnectorToggles: SubscriptionConnectorToggles {
        SubscriptionConnectorToggles(
            connectorEnabled: kimiCapacityConnectorEnabled,
            displayEnabled: kimiCapacityConnectorDisplayEnabled,
            disclosureAccepted: kimiCapacityConnectorDisclosureAccepted
        )
    }

    /// Is the connector row for this provider shown? Each provider owns its own
    /// switch, so hiding one capacity row never hides another.
    func connectorRowVisible(for provider: SubscriptionConnectorProviderID) -> Bool {
        switch provider {
        case .codex: return codexCapacityConnectorDisplayEnabled
        case .glm: return glmCapacityConnectorDisplayEnabled
        case .kimi: return kimiCapacityConnectorDisplayEnabled
        }
    }

    /// Activity-source visibility. `Auto` follows real evidence, `Show` keeps an
    /// honest empty section visible, and `Hide` suppresses it. Legacy booleans
    /// remain as compatibility accessors while the UI moves to the typed modes.
    var claudeProviderVisibility: ActivitySourceVisibilityMode { didSet { persist() } }
    var codexProviderVisibility: ActivitySourceVisibilityMode { didSet { persist() } }
    var hermesProviderVisibility: ActivitySourceVisibilityMode { didSet { persist() } }
    var openCodeProviderVisibility: ActivitySourceVisibilityMode { didSet { persist() } }
    /// #5 (design check 3): the Antigravity section's Show / Auto / Hide. A
    /// new optional key: absent (any older file) reads as Auto.
    var antigravityProviderVisibility: ActivitySourceVisibilityMode { didSet { persist() } }

    var showClaudeProvider: Bool {
        get { claudeProviderVisibility != .hide }
        set { claudeProviderVisibility = newValue ? .show : .hide }
    }
    var showCodexProvider: Bool {
        get { codexProviderVisibility != .hide }
        set { codexProviderVisibility = newValue ? .show : .hide }
    }
    var showHermesProvider: Bool {
        get { hermesProviderVisibility != .hide }
        set { hermesProviderVisibility = newValue ? .show : .hide }
    }

    /// #72: the dashboard's sections — their order and, for the sections that
    /// are not tools, their Show / Auto / Hide. The tools keep their modes
    /// above, so a choice made in the old Tools list carries over unchanged.
    /// Every new mode defaults to Auto, which is what each section did before
    /// it had a setting (see `DashboardSection.detail`).
    var sectionOrder: DashboardSectionOrder {
        didSet {
            persist()
            syncProviderOrder()
        }
    }
    var overviewVisibility: ActivitySourceVisibilityMode { didSet { persist() } }
    var otherPlansVisibility: ActivitySourceVisibilityMode { didSet { persist() } }
    var blobWorldVisibility: ActivitySourceVisibilityMode { didSet { persist() } }
    var analyticsVisibility: ActivitySourceVisibilityMode { didSet { persist() } }
    var usageReportsVisibility: ActivitySourceVisibilityMode { didSet { persist() } }

    func visibility(for section: DashboardSection) -> ActivitySourceVisibilityMode {
        switch section {
        case .overview: return overviewVisibility
        case .claude: return claudeProviderVisibility
        case .codex: return codexProviderVisibility
        case .otherPlans: return otherPlansVisibility
        case .hermes: return hermesProviderVisibility
        case .opencode: return openCodeProviderVisibility
        case .antigravity: return antigravityProviderVisibility
        case .blobWorld: return blobWorldVisibility
        case .analytics: return analyticsVisibility
        case .usageReports: return usageReportsVisibility
        }
    }

    func setVisibility(_ mode: ActivitySourceVisibilityMode, for section: DashboardSection) {
        switch section {
        case .overview: overviewVisibility = mode
        case .claude: claudeProviderVisibility = mode
        case .codex: codexProviderVisibility = mode
        case .otherPlans: otherPlansVisibility = mode
        case .hermes: hermesProviderVisibility = mode
        case .opencode: openCodeProviderVisibility = mode
        case .antigravity: antigravityProviderVisibility = mode
        case .blobWorld: blobWorldVisibility = mode
        case .analytics: analyticsVisibility = mode
        case .usageReports: usageReportsVisibility = mode
        }
    }

    /// The popover, analytics and the web dashboard read the provider order
    /// from `UserDefaults` (`ProviderOrder.defaultsKey`); it is always the
    /// provider entries of `sectionOrder`, written only from here.
    private func syncProviderOrder(defaults: UserDefaults = .standard) {
        let providers = sectionOrder.providerOrder
        guard ProviderOrder.stored(in: defaults) != providers else { return }
        defaults.set(providers.rawValue, forKey: ProviderOrder.defaultsKey)
    }

    init() {
        let stored = Self.load()
        rateLimitRows = stored.rateLimitRows
        claudeProviderVisibility = stored.claudeProviderVisibility
        codexProviderVisibility = stored.codexProviderVisibility
        hermesProviderVisibility = stored.hermesProviderVisibility
        openCodeProviderVisibility = stored.openCodeProviderVisibility
        antigravityProviderVisibility = stored.antigravityProviderVisibility
        // A file written before #72 has no section order: the old provider
        // order carries over (Overview first, the rest after the providers).
        sectionOrder = DashboardSectionOrder.resolved(
            stored: stored.sectionOrder,
            legacyProviderOrder: ProviderOrder.stored()
        )
        overviewVisibility = stored.overviewVisibility
        otherPlansVisibility = stored.otherPlansVisibility
        blobWorldVisibility = stored.blobWorldVisibility
        analyticsVisibility = stored.analyticsVisibility
        usageReportsVisibility = stored.usageReportsVisibility
        codexCapacityConnectorEnabled = stored.codexCapacityConnectorEnabled
        codexCapacityConnectorDisplayEnabled = stored.codexCapacityConnectorDisplayEnabled
        codexCapacityConnectorDisclosureAccepted = stored.codexCapacityConnectorDisclosureAccepted
        glmCapacityConnectorEnabled = stored.glmCapacityConnectorEnabled
        glmCapacityConnectorDisplayEnabled = stored.glmCapacityConnectorDisplayEnabled
        glmCapacityConnectorDisclosureAccepted = stored.glmCapacityConnectorDisclosureAccepted
        kimiCapacityConnectorEnabled = stored.kimiCapacityConnectorEnabled
        kimiCapacityConnectorDisplayEnabled = stored.kimiCapacityConnectorDisplayEnabled
        kimiCapacityConnectorDisclosureAccepted = stored.kimiCapacityConnectorDisclosureAccepted
    }

    /// The same immutable row choices travel with dashboard/peer snapshots.
    var exportedRateLimitRows: ProviderRateLimitRowSelection { rateLimitRows }

    func rateLimitSelection(for provider: SessionProvider) -> RateLimitRowVisibility.Decision {
        rateLimitRows.selection(for: provider)
    }

    var isDefault: Bool {
        rateLimitRows == Stored.defaults.rateLimitRows
            && claudeProviderVisibility == Stored.defaults.claudeProviderVisibility
            && codexProviderVisibility == Stored.defaults.codexProviderVisibility
            && hermesProviderVisibility == Stored.defaults.hermesProviderVisibility
            && openCodeProviderVisibility == Stored.defaults.openCodeProviderVisibility
            && antigravityProviderVisibility == Stored.defaults.antigravityProviderVisibility
            && sectionOrder.isDefault
            && overviewVisibility == Stored.defaults.overviewVisibility
            && otherPlansVisibility == Stored.defaults.otherPlansVisibility
            && blobWorldVisibility == Stored.defaults.blobWorldVisibility
            && analyticsVisibility == Stored.defaults.analyticsVisibility
            && usageReportsVisibility == Stored.defaults.usageReportsVisibility
            && codexCapacityConnectorEnabled == Stored.defaults.codexCapacityConnectorEnabled
            && codexCapacityConnectorDisplayEnabled == Stored.defaults.codexCapacityConnectorDisplayEnabled
            && codexCapacityConnectorDisclosureAccepted == Stored.defaults.codexCapacityConnectorDisclosureAccepted
            && glmCapacityConnectorEnabled == Stored.defaults.glmCapacityConnectorEnabled
            && glmCapacityConnectorDisplayEnabled == Stored.defaults.glmCapacityConnectorDisplayEnabled
            && glmCapacityConnectorDisclosureAccepted == Stored.defaults.glmCapacityConnectorDisclosureAccepted
            && kimiCapacityConnectorEnabled == Stored.defaults.kimiCapacityConnectorEnabled
            && kimiCapacityConnectorDisplayEnabled == Stored.defaults.kimiCapacityConnectorDisplayEnabled
            && kimiCapacityConnectorDisclosureAccepted == Stored.defaults.kimiCapacityConnectorDisclosureAccepted
    }

    func resetToDefaults() {
        let defaults = Stored.defaults
        rateLimitRows = defaults.rateLimitRows
        claudeProviderVisibility = defaults.claudeProviderVisibility
        codexProviderVisibility = defaults.codexProviderVisibility
        hermesProviderVisibility = defaults.hermesProviderVisibility
        openCodeProviderVisibility = defaults.openCodeProviderVisibility
        antigravityProviderVisibility = defaults.antigravityProviderVisibility
        sectionOrder = .standard
        overviewVisibility = defaults.overviewVisibility
        otherPlansVisibility = defaults.otherPlansVisibility
        blobWorldVisibility = defaults.blobWorldVisibility
        analyticsVisibility = defaults.analyticsVisibility
        usageReportsVisibility = defaults.usageReportsVisibility
        codexCapacityConnectorEnabled = defaults.codexCapacityConnectorEnabled
        codexCapacityConnectorDisplayEnabled = defaults.codexCapacityConnectorDisplayEnabled
        codexCapacityConnectorDisclosureAccepted = defaults.codexCapacityConnectorDisclosureAccepted
        glmCapacityConnectorEnabled = defaults.glmCapacityConnectorEnabled
        glmCapacityConnectorDisplayEnabled = defaults.glmCapacityConnectorDisplayEnabled
        glmCapacityConnectorDisclosureAccepted = defaults.glmCapacityConnectorDisclosureAccepted
        kimiCapacityConnectorEnabled = defaults.kimiCapacityConnectorEnabled
        kimiCapacityConnectorDisplayEnabled = defaults.kimiCapacityConnectorDisplayEnabled
        kimiCapacityConnectorDisclosureAccepted = defaults.kimiCapacityConnectorDisclosureAccepted
    }

    private struct Stored: Codable {
        var rateLimitRows: ProviderRateLimitRowSelection
        var claudeProviderVisibility: ActivitySourceVisibilityMode
        var codexProviderVisibility: ActivitySourceVisibilityMode
        var hermesProviderVisibility: ActivitySourceVisibilityMode
        var openCodeProviderVisibility: ActivitySourceVisibilityMode
        var antigravityProviderVisibility: ActivitySourceVisibilityMode
        /// nil only in a file written before #72 (migrated on load).
        var sectionOrder: String?
        var overviewVisibility: ActivitySourceVisibilityMode
        var otherPlansVisibility: ActivitySourceVisibilityMode
        var blobWorldVisibility: ActivitySourceVisibilityMode
        var analyticsVisibility: ActivitySourceVisibilityMode
        var usageReportsVisibility: ActivitySourceVisibilityMode
        var codexCapacityConnectorEnabled: Bool
        var codexCapacityConnectorDisplayEnabled: Bool
        var codexCapacityConnectorDisclosureAccepted: Bool
        var glmCapacityConnectorEnabled: Bool
        var glmCapacityConnectorDisplayEnabled: Bool
        var glmCapacityConnectorDisclosureAccepted: Bool
        var kimiCapacityConnectorEnabled: Bool
        var kimiCapacityConnectorDisplayEnabled: Bool
        var kimiCapacityConnectorDisclosureAccepted: Bool

        static let defaults = Stored(
            rateLimitRows: ProviderRateLimitRowSelection(),
            claudeProviderVisibility: .auto,
            codexProviderVisibility: .auto,
            hermesProviderVisibility: .auto,
            openCodeProviderVisibility: .auto,
            antigravityProviderVisibility: .auto,
            // nil, not the standard order: a Mac with no settings file yet may
            // still have a provider order saved, and that must carry over.
            sectionOrder: nil,
            codexCapacityConnectorEnabled: false,
            codexCapacityConnectorDisplayEnabled: true,
            codexCapacityConnectorDisclosureAccepted: false,
            glmCapacityConnectorEnabled: false,
            glmCapacityConnectorDisplayEnabled: true,
            glmCapacityConnectorDisclosureAccepted: false,
            kimiCapacityConnectorEnabled: false,
            kimiCapacityConnectorDisplayEnabled: true,
            kimiCapacityConnectorDisclosureAccepted: false
        )

        init(
            rateLimitRows: ProviderRateLimitRowSelection = ProviderRateLimitRowSelection(),
            claudeProviderVisibility: ActivitySourceVisibilityMode = .auto,
            codexProviderVisibility: ActivitySourceVisibilityMode = .auto,
            hermesProviderVisibility: ActivitySourceVisibilityMode = .auto,
            openCodeProviderVisibility: ActivitySourceVisibilityMode = .auto,
            antigravityProviderVisibility: ActivitySourceVisibilityMode = .auto,
            sectionOrder: String? = nil,
            overviewVisibility: ActivitySourceVisibilityMode = .auto,
            otherPlansVisibility: ActivitySourceVisibilityMode = .auto,
            blobWorldVisibility: ActivitySourceVisibilityMode = .auto,
            analyticsVisibility: ActivitySourceVisibilityMode = .auto,
            usageReportsVisibility: ActivitySourceVisibilityMode = .auto,
            codexCapacityConnectorEnabled: Bool = false,
            codexCapacityConnectorDisplayEnabled: Bool = true,
            codexCapacityConnectorDisclosureAccepted: Bool = false,
            glmCapacityConnectorEnabled: Bool = false,
            glmCapacityConnectorDisplayEnabled: Bool = true,
            glmCapacityConnectorDisclosureAccepted: Bool = false,
            kimiCapacityConnectorEnabled: Bool = false,
            kimiCapacityConnectorDisplayEnabled: Bool = true,
            kimiCapacityConnectorDisclosureAccepted: Bool = false
        ) {
            self.rateLimitRows = rateLimitRows
            self.claudeProviderVisibility = claudeProviderVisibility
            self.codexProviderVisibility = codexProviderVisibility
            self.hermesProviderVisibility = hermesProviderVisibility
            self.openCodeProviderVisibility = openCodeProviderVisibility
            self.antigravityProviderVisibility = antigravityProviderVisibility
            self.sectionOrder = sectionOrder
            self.overviewVisibility = overviewVisibility
            self.otherPlansVisibility = otherPlansVisibility
            self.blobWorldVisibility = blobWorldVisibility
            self.analyticsVisibility = analyticsVisibility
            self.usageReportsVisibility = usageReportsVisibility
            self.codexCapacityConnectorEnabled = codexCapacityConnectorEnabled
            self.codexCapacityConnectorDisplayEnabled = codexCapacityConnectorDisplayEnabled
            self.codexCapacityConnectorDisclosureAccepted = codexCapacityConnectorDisclosureAccepted
            self.glmCapacityConnectorEnabled = glmCapacityConnectorEnabled
            self.glmCapacityConnectorDisplayEnabled = glmCapacityConnectorDisplayEnabled
            self.glmCapacityConnectorDisclosureAccepted = glmCapacityConnectorDisclosureAccepted
            self.kimiCapacityConnectorEnabled = kimiCapacityConnectorEnabled
            self.kimiCapacityConnectorDisplayEnabled = kimiCapacityConnectorDisplayEnabled
            self.kimiCapacityConnectorDisclosureAccepted = kimiCapacityConnectorDisclosureAccepted
        }

        private enum CodingKeys: String, CodingKey {
            case rateLimitRows
            case claudeProviderVisibility
            case codexProviderVisibility
            case hermesProviderVisibility
            case openCodeProviderVisibility
            case antigravityProviderVisibility
            case sectionOrder
            case overviewVisibility
            case otherPlansVisibility
            case blobWorldVisibility
            case analyticsVisibility
            case usageReportsVisibility
            // Legacy booleans, decode-only migration keys.
            case showClaudeProvider
            case showCodexProvider
            case showHermesProvider
            case codexCapacityConnectorEnabled
            case codexCapacityConnectorDisplayEnabled
            case codexCapacityConnectorDisclosureAccepted
            case glmCapacityConnectorEnabled
            case glmCapacityConnectorDisplayEnabled
            case glmCapacityConnectorDisclosureAccepted
            case kimiCapacityConnectorEnabled
            case kimiCapacityConnectorDisplayEnabled
            case kimiCapacityConnectorDisclosureAccepted
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // New files keep provider choices together. Older files stored the
            // global showFiveHourRow/showWeeklyRow keys at the root; the Core
            // decoder migrates those choices to both providers.
            rateLimitRows = try container.decodeIfPresent(
                ProviderRateLimitRowSelection.self,
                forKey: .rateLimitRows
            ) ?? ProviderRateLimitRowSelection(from: decoder)
            // Legacy false maps to Hide; legacy true maps to Auto. A missing
            // OpenCode key is a new Auto source. Connector consent/activity/display
            // fields remain independent and are decoded below without reset.
            claudeProviderVisibility = try container.decodeIfPresent(
                ActivitySourceVisibilityMode.self,
                forKey: .claudeProviderVisibility
            ) ?? ActivitySourceVisibilityMode.migrated(
                fromLegacyVisible: try container.decodeIfPresent(Bool.self, forKey: .showClaudeProvider)
            )
            codexProviderVisibility = try container.decodeIfPresent(
                ActivitySourceVisibilityMode.self,
                forKey: .codexProviderVisibility
            ) ?? ActivitySourceVisibilityMode.migrated(
                fromLegacyVisible: try container.decodeIfPresent(Bool.self, forKey: .showCodexProvider)
            )
            hermesProviderVisibility = try container.decodeIfPresent(
                ActivitySourceVisibilityMode.self,
                forKey: .hermesProviderVisibility
            ) ?? ActivitySourceVisibilityMode.migrated(
                fromLegacyVisible: try container.decodeIfPresent(Bool.self, forKey: .showHermesProvider)
            )
            openCodeProviderVisibility = try container.decodeIfPresent(
                ActivitySourceVisibilityMode.self,
                forKey: .openCodeProviderVisibility
            ) ?? .auto
            // #5: a file from before the Antigravity section (or one an older
            // build re-saved) has no key: Auto, like OpenCode's first build. An
            // unreadable value reads as Auto too, and never costs the rest of
            // the file (`try?`: this key alone falls back).
            antigravityProviderVisibility = (try? container.decodeIfPresent(
                ActivitySourceVisibilityMode.self, forKey: .antigravityProviderVisibility)) ?? .auto
            // #72 additions: absent keys mean "as before" — the order comes
            // from the old provider order, every new mode is Auto.
            sectionOrder = try container.decodeIfPresent(String.self, forKey: .sectionOrder)
            overviewVisibility = try container.decodeIfPresent(
                ActivitySourceVisibilityMode.self, forKey: .overviewVisibility) ?? .auto
            otherPlansVisibility = try container.decodeIfPresent(
                ActivitySourceVisibilityMode.self, forKey: .otherPlansVisibility) ?? .auto
            blobWorldVisibility = try container.decodeIfPresent(
                ActivitySourceVisibilityMode.self, forKey: .blobWorldVisibility) ?? .auto
            analyticsVisibility = try container.decodeIfPresent(
                ActivitySourceVisibilityMode.self, forKey: .analyticsVisibility) ?? .auto
            usageReportsVisibility = try container.decodeIfPresent(
                ActivitySourceVisibilityMode.self, forKey: .usageReportsVisibility) ?? .auto
            // Plan 5 additions are additive with backward-compatible defaults: an
            // existing settings file decodes to an inactive, undisclosed
            // connector with display visible whenever data exists.
            codexCapacityConnectorEnabled = try container.decodeIfPresent(
                Bool.self,
                forKey: .codexCapacityConnectorEnabled
            ) ?? false
            codexCapacityConnectorDisplayEnabled = try container.decodeIfPresent(
                Bool.self,
                forKey: .codexCapacityConnectorDisplayEnabled
            ) ?? true
            codexCapacityConnectorDisclosureAccepted = try container.decodeIfPresent(
                Bool.self,
                forKey: .codexCapacityConnectorDisclosureAccepted
            ) ?? false
            // Plan 6 additions follow the same additive rule: absent keys mean
            // OFF, undisclosed, and display-ready.
            glmCapacityConnectorEnabled = try container.decodeIfPresent(
                Bool.self,
                forKey: .glmCapacityConnectorEnabled
            ) ?? false
            glmCapacityConnectorDisplayEnabled = try container.decodeIfPresent(
                Bool.self,
                forKey: .glmCapacityConnectorDisplayEnabled
            ) ?? true
            glmCapacityConnectorDisclosureAccepted = try container.decodeIfPresent(
                Bool.self,
                forKey: .glmCapacityConnectorDisclosureAccepted
            ) ?? false
            // Plan 14 additions follow the same additive rule: absent keys mean
            // OFF, undisclosed, and display-ready.
            kimiCapacityConnectorEnabled = try container.decodeIfPresent(
                Bool.self,
                forKey: .kimiCapacityConnectorEnabled
            ) ?? false
            kimiCapacityConnectorDisplayEnabled = try container.decodeIfPresent(
                Bool.self,
                forKey: .kimiCapacityConnectorDisplayEnabled
            ) ?? true
            kimiCapacityConnectorDisclosureAccepted = try container.decodeIfPresent(
                Bool.self,
                forKey: .kimiCapacityConnectorDisclosureAccepted
            ) ?? false
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(rateLimitRows, forKey: .rateLimitRows)
            try container.encode(claudeProviderVisibility, forKey: .claudeProviderVisibility)
            try container.encode(codexProviderVisibility, forKey: .codexProviderVisibility)
            try container.encode(hermesProviderVisibility, forKey: .hermesProviderVisibility)
            try container.encode(openCodeProviderVisibility, forKey: .openCodeProviderVisibility)
            try container.encode(antigravityProviderVisibility, forKey: .antigravityProviderVisibility)
            try container.encodeIfPresent(sectionOrder, forKey: .sectionOrder)
            try container.encode(overviewVisibility, forKey: .overviewVisibility)
            try container.encode(otherPlansVisibility, forKey: .otherPlansVisibility)
            try container.encode(blobWorldVisibility, forKey: .blobWorldVisibility)
            try container.encode(analyticsVisibility, forKey: .analyticsVisibility)
            try container.encode(usageReportsVisibility, forKey: .usageReportsVisibility)
            try container.encode(codexCapacityConnectorEnabled, forKey: .codexCapacityConnectorEnabled)
            try container.encode(codexCapacityConnectorDisplayEnabled, forKey: .codexCapacityConnectorDisplayEnabled)
            try container.encode(codexCapacityConnectorDisclosureAccepted, forKey: .codexCapacityConnectorDisclosureAccepted)
            try container.encode(glmCapacityConnectorEnabled, forKey: .glmCapacityConnectorEnabled)
            try container.encode(glmCapacityConnectorDisplayEnabled, forKey: .glmCapacityConnectorDisplayEnabled)
            try container.encode(glmCapacityConnectorDisclosureAccepted, forKey: .glmCapacityConnectorDisclosureAccepted)
            try container.encode(kimiCapacityConnectorEnabled, forKey: .kimiCapacityConnectorEnabled)
            try container.encode(kimiCapacityConnectorDisplayEnabled, forKey: .kimiCapacityConnectorDisplayEnabled)
            try container.encode(kimiCapacityConnectorDisclosureAccepted, forKey: .kimiCapacityConnectorDisclosureAccepted)
        }
    }

    private static var filePath: String {
        VisualizerPaths.file("display-settings.json").path
    }

    private static func load() -> Stored {
        let fm = FileManager.default
        guard let data = fm.contents(atPath: filePath),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else {
            return Stored.defaults
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
        return stored
    }

    private func persist() {
        let stored = Stored(
            rateLimitRows: rateLimitRows,
            claudeProviderVisibility: claudeProviderVisibility,
            codexProviderVisibility: codexProviderVisibility,
            hermesProviderVisibility: hermesProviderVisibility,
            openCodeProviderVisibility: openCodeProviderVisibility,
            antigravityProviderVisibility: antigravityProviderVisibility,
            sectionOrder: sectionOrder.rawValue,
            overviewVisibility: overviewVisibility,
            otherPlansVisibility: otherPlansVisibility,
            blobWorldVisibility: blobWorldVisibility,
            analyticsVisibility: analyticsVisibility,
            usageReportsVisibility: usageReportsVisibility,
            codexCapacityConnectorEnabled: codexCapacityConnectorEnabled,
            codexCapacityConnectorDisplayEnabled: codexCapacityConnectorDisplayEnabled,
            codexCapacityConnectorDisclosureAccepted: codexCapacityConnectorDisclosureAccepted,
            glmCapacityConnectorEnabled: glmCapacityConnectorEnabled,
            glmCapacityConnectorDisplayEnabled: glmCapacityConnectorDisplayEnabled,
            glmCapacityConnectorDisclosureAccepted: glmCapacityConnectorDisclosureAccepted,
            kimiCapacityConnectorEnabled: kimiCapacityConnectorEnabled,
            kimiCapacityConnectorDisplayEnabled: kimiCapacityConnectorDisplayEnabled,
            kimiCapacityConnectorDisclosureAccepted: kimiCapacityConnectorDisclosureAccepted
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? SecureAtomicFileWriter.write(
            data,
            to: URL(fileURLWithPath: Self.filePath),
            createPrivateParent: true
        )
    }
}

/// How the desktop dashboard arranges providers below the overview. Persisted
/// in `UserDefaults` beside `dashboardCompactMode`: it is a view arrangement,
/// independent of density, so the two combine freely.
enum DashboardLayout: String, CaseIterable, Identifiable {
    /// One section per provider, each holding its own limits and sessions.
    case byProvider
    /// Every provider's limits in one block, then the sessions grouped by
    /// provider in the same order.
    case limitsFirst

    static let defaultsKey = "dashboardLayout"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .byProvider: return String(localized: "By provider", bundle: VisualizerLocalization.bundle)
        case .limitsFirst: return String(localized: "Limits on top", bundle: VisualizerLocalization.bundle)
        }
    }

    var detail: String {
        switch self {
        case .byProvider: return String(localized: "Each provider shows its own limits and sessions.", bundle: VisualizerLocalization.bundle)
        case .limitsFirst: return String(localized: "All limits in one block, sessions grouped below.", bundle: VisualizerLocalization.bundle)
        }
    }
}

/// Settings › Appearance › Overview (#180). The choice and its key live in
/// Core (`DashboardOverviewStyle`); these are its Settings labels.
extension DashboardOverviewStyle {
    var title: String {
        switch self {
        case .followDensity: return String(localized: "Follow dashboard mode", bundle: VisualizerLocalization.bundle)
        case .alwaysLarge: return String(localized: "Always large", bundle: VisualizerLocalization.bundle)
        }
    }

    var detail: String {
        switch self {
        case .followDensity: return String(localized: "Compact mode shows the one-line overview; detailed mode shows the full panel.", bundle: VisualizerLocalization.bundle)
        case .alwaysLarge: return String(localized: "The full overview panel in compact and detailed mode. Session rows still follow the mode.", bundle: VisualizerLocalization.bundle)
        }
    }
}
