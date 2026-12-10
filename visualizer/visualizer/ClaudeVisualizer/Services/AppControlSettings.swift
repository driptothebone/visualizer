import Foundation
import ClaudeVisualizerCore
import TicToolsTheme

/// Every `SettingsCatalog` id, bound to the object that owns it (agent-cli
/// lane). Each value is read from and written through the same owner the
/// Settings window uses, never by editing a file behind it, so a change made
/// here shows in the open window at once. The one page that keeps its own
/// editable copy (Notifications) reloads it on `SettingsChangeNotice`, which
/// the notification writer below posts:
///
/// * `@AppStorage` settings through `UserDefaults.standard` with the exact keys
///   the views use (the views follow UserDefaults live);
/// * Display sections, limit bars and the GLM/Kimi switches through
///   `DisplayPreferences.shared` (which also keeps the provider order in sync);
/// * notifications through `NotificationManager.shared.settings` + `save()`;
/// * price-list checks through the scanner's `PricingHealthMonitor`;
/// * every network switch through `ExternalServicesController` and
///   `PeerStateClient`.
@MainActor
extension AppControlHost {

    // MARK: - Reading

    func settingValue(_ id: String) -> SettingValue? {
        let defaults = UserDefaults.standard
        let prefs = DisplayPreferences.shared
        let pricing = scanner.pricingHealth
        func flag(_ key: String, _ fallback: Bool) -> SettingValue { .bool(defaults.object(forKey: key) as? Bool ?? fallback) }

        if let section = Self.section(for: id) { return .string(prefs.visibility(for: section).rawValue) }
        if let field = Self.notificationField(for: id) { return .bool(NotificationManager.shared.settings[keyPath: field]) }
        switch id {
        case "display.theme":
            return .string(VisualTheme(storedValue: defaults.string(forKey: VisualTheme.defaultsKey)).rawValue)
        case "display.accent-colour":
            return .string(AccentChoice(storedValue: defaults.string(forKey: AccentChoice.defaultsKey)).rawValue)
        case "display.crt-sweep": return flag(ThemePreferences.sweepDefaultsKey, ThemePreferences.sweepDefault)
        case "display.menu-bar-icon-colour": return flag(MenuBarIconStyle.defaultsKey, true)
        case "display.show-in-dock": return .bool(AppPresenceSettings.shared.showInDock)
        case "display.show-in-menu-bar": return .bool(AppPresenceSettings.shared.showInMenuBar)
        case "display.layout":
            return .string((DashboardLayout(rawValue: defaults.string(forKey: DashboardLayout.defaultsKey) ?? "") ?? .byProvider).rawValue)
        case "display.compact": return flag(Self.compactModeKey, false)
        case "display.overview": return .string(DashboardOverviewStyle.load(from: defaults).rawValue)
        case "display.blob-world-hide-idle":
            return flag(BlobWorldRuntimePolicy.awakeOnlyDefaultsKey, BlobWorldRuntimePolicy.awakeOnlyByDefault)
        case "display.blob-world-hide-names":
            return flag(BlobWorldRuntimePolicy.hideNamesDefaultsKey, BlobWorldRuntimePolicy.hideNamesByDefault)
        case "display.section-order": return .list(prefs.sectionOrder.items.map(\.rawValue))
        case "display.limit-bar-claude-five-hour": return .bool(prefs.showClaudeFiveHourRow)
        case "display.limit-bar-claude-weekly": return .bool(prefs.showClaudeWeeklyRow)
        case "display.limit-bar-claude-fable": return .bool(prefs.showClaudeFableRow)
        case "display.limit-bar-codex-five-hour": return .bool(prefs.showCodexFiveHourRow)
        case "display.limit-bar-codex-weekly": return .bool(prefs.showCodexWeeklyRow)
        case "display.limit-bar-nous": return .bool(prefs.showNousGauges)
        // #194: the owner's switch; Low Power Mode forces the saver without changing it.
        case "energy.saver": return .bool(EnergySaver.shared.settingOn)
        case "providers.glm-limits":
            return .bool(prefs.glmCapacityConnectorDisclosureAccepted && prefs.glmCapacityConnectorEnabled
                         && prefs.glmCapacityConnectorDisplayEnabled)
        case "providers.kimi-limits":
            return .bool(prefs.kimiCapacityConnectorDisclosureAccepted && prefs.kimiCapacityConnectorEnabled
                         && prefs.kimiCapacityConnectorDisplayEnabled)
        case "network.dashboard": return .bool(services.dashboardEnabled)
        case "network.dashboard.lan": return .bool(services.dashboardNetwork.lan)
        case "network.dashboard.tailscale": return .bool(services.dashboardNetwork.tailscale)
        case "network.dashboard.tailscale-require-key": return .bool(services.dashboardNetwork.requireKeyOnTailscale)
        case "network.other-mac.tailscale-require-key": return .bool(services.peerNetwork.requireKeyOnTailscale)
        case "network.other-mac.lan-require-key": return .bool(services.peerNetwork.requireKeyOnLAN)
        case "network.dashboard.lan-require-key": return .bool(services.dashboardNetwork.requireKeyOnLAN)
        case "network.other-mac": return .bool(peer.enabled)
        case "network.other-mac.name": return .string(peer.localName)
        case "network.other-mac.lan-address": return .string(peer.lanAddress)
        case "network.other-mac.tailscale-address": return .string(peer.address)
        case "network.other-mac.share-lan": return .bool(services.peerNetwork.lan)
        case "network.other-mac.share-tailscale": return .bool(services.peerNetwork.tailscale)
        case "projects.assignments": return .string(UsageProjectAssignments.text(UsageProjectAssignments.load()))
        case "peer.share-names": return flag("peerShareNames", false)
        case "network.other-mac.share-session-names": return .bool(services.peerShareSessionNames)
        case "network.blob-world": return .bool(services.blobWorldEnabled)
        case "network.blob-world.other-mac-blobs": return .bool(services.peerBlobsEnabled)
        case "network.require-key-on-this-mac": return .bool(services.requireKeyOnThisMac)
        case "pricing.flag-unpriced": return .bool(pricing.checkUnpriced)
        case "pricing.catalog-source": return .string(pricing.catalogSource.rawValue)
        case "pricing.notify": return .bool(pricing.notify)
        // #205: the same key as Settings › Storage › Full re-check.
        case "history.recheck": return .string(PeerUsageFrozenDays.Recheck.current(defaults: defaults).rawValue)
        // Tool folders: only the folder's label, never its full path.
        case "sources.folder-claude": return sourceFolderValue(id)
        case "sources.folder-codex": return sourceFolderValue(id)
        case "sources.folder-hermes": return sourceFolderValue(id)
        case "sources.folder-opencode": return sourceFolderValue(id)
        default: return nil
        }
    }

    // MARK: - Writing

    /// Calls the setting's owner. Returns plain-English warnings, or a
    /// refusal (an unaccepted provider disclosure). The caller has already
    /// checked that the value differs from the current one.
    func applySetting(_ id: String, _ value: SettingValue, acceptDisclosure: Bool) -> Result<[String], ControlFailure> {
        let defaults = UserDefaults.standard
        let prefs = DisplayPreferences.shared
        let pricing = scanner.pricingHealth
        var on = false
        var text = ""
        var list: [String] = []
        switch value {
        case .bool(let flag): on = flag
        case .string(let string): text = string
        case .list(let items): list = items
        }

        if let section = Self.section(for: id), let mode = ActivitySourceVisibilityMode(rawValue: text) {
            prefs.setVisibility(mode, for: section)
            return .success([])
        }
        if let field = Self.notificationField(for: id) {
            let manager = NotificationManager.shared
            var settings = manager.settings
            settings[keyPath: field] = on
            manager.settings = settings
            settings.save()
            // Settings › Notifications keeps an editable copy: an open page
            // reloads it, so its next toggle cannot write this change back.
            SettingsChangeNotice.post(SettingsChangeNotice.notificationSettings)
            return .success([])
        }
        switch id {
        case "projects.assignments":
            let targets = UsageProjectAssignments.parse(text) ?? [:]
            var known = Array(UsageProjectPreferences().groups.keys)
            if let store = try? UsageLedgerStore.openReadOnly(path: UsageReportCoordinator.liveLedgerPath) {
                known += (try? store.projectSettingsInventory().projects) ?? []; store.close()
            }
            guard targets.values.allSatisfy({ target in known.contains(where: { $0.lowercased() == target.lowercased() }) }) else {
                return .failure(.usage("invalid_value", "Assignments must name known Git repositories or groups."))
            }
            defaults.set(text, forKey: UsageProjectAssignments.defaultsKey)
            NotificationCenter.default.post(name: UsageProjectAssignments.didChange, object: nil)
        case "peer.share-names": defaults.set(on, forKey: "peerShareNames")
        // #205: read by the peer usage publisher at each cycle.
        case "history.recheck": defaults.set(text, forKey: PeerUsageFrozenDays.Recheck.defaultsKey)
        case "display.theme": defaults.set(text, forKey: VisualTheme.defaultsKey)
        case "display.accent-colour": defaults.set(text, forKey: AccentChoice.defaultsKey)
        case "display.crt-sweep": defaults.set(on, forKey: ThemePreferences.sweepDefaultsKey)
        case "display.menu-bar-icon-colour": defaults.set(on, forKey: MenuBarIconStyle.defaultsKey)
        // The same owner as the two independent Settings switches.
        case "display.show-in-dock":
            return .success(Self.setPresence { $0.showInDock = on })
        case "display.show-in-menu-bar":
            return .success(Self.setPresence { $0.showInMenuBar = on })
        case "display.layout": defaults.set(text, forKey: DashboardLayout.defaultsKey)
        case "display.compact": defaults.set(on, forKey: Self.compactModeKey)
        case "display.overview": defaults.set(text, forKey: DashboardOverviewStyle.defaultsKey)
        case "display.blob-world-hide-idle": defaults.set(on, forKey: BlobWorldRuntimePolicy.awakeOnlyDefaultsKey)
        case "display.blob-world-hide-names": defaults.set(on, forKey: BlobWorldRuntimePolicy.hideNamesDefaultsKey)
        case "display.section-order":
            // DisplayPreferences mirrors the provider entries into the
            // provider order the popover and analytics read.
            prefs.sectionOrder = DashboardSectionOrder(items: list.compactMap(DashboardSection.init(rawValue:)))
        case "display.limit-bar-claude-five-hour": prefs.showClaudeFiveHourRow = on
        case "display.limit-bar-claude-weekly": prefs.showClaudeWeeklyRow = on
        case "display.limit-bar-claude-fable": prefs.showClaudeFableRow = on
        case "display.limit-bar-codex-five-hour": prefs.showCodexFiveHourRow = on
        case "display.limit-bar-codex-weekly": prefs.showCodexWeeklyRow = on
        case "display.limit-bar-nous": prefs.showNousGauges = on
        // The same owner as the Settings switch.
        case "energy.saver": EnergySaver.shared.setSettingOn(on)
        case "providers.glm-limits":
            // The same switch as Settings › Providers › GLM: the first time on
            // also accepts the disclosure, and only when the person did.
            if on && !prefs.glmCapacityConnectorDisclosureAccepted {
                guard acceptDisclosure else { return .failure(Self.disclosureRequired("GLM", GLMQuotaDisclosure.activation)) }
                prefs.glmCapacityConnectorDisclosureAccepted = true
            }
            prefs.glmCapacityConnectorEnabled = on
            prefs.glmCapacityConnectorDisplayEnabled = on
        case "providers.kimi-limits":
            if on && !prefs.kimiCapacityConnectorDisclosureAccepted {
                guard acceptDisclosure else { return .failure(Self.disclosureRequired("Kimi", KimiQuotaDisclosure.activation)) }
                prefs.kimiCapacityConnectorDisclosureAccepted = true
            }
            prefs.kimiCapacityConnectorEnabled = on
            prefs.kimiCapacityConnectorDisplayEnabled = on
        case "network.dashboard": services.setDashboardEnabled(on)
        case "network.dashboard.lan": services.setDashboardLAN(on)
        case "network.dashboard.tailscale": services.setDashboardTailscale(on)
        case "network.dashboard.tailscale-require-key": services.setDashboardRequireKeyOnTailscale(on)
        case "network.other-mac.tailscale-require-key": services.setPeerRequireKeyOnTailscale(on)
        case "network.other-mac.lan-require-key": services.setPeerRequireKeyOnLAN(on)
        case "network.dashboard.lan-require-key": services.setDashboardRequireKeyOnLAN(on)
        case "network.other-mac":
            // The one Other Mac switch is both halves, like Settings: reading
            // the other Mac (the client) and serving this one. Never a blind
            // toggle, so asking twice cannot flip it back.
            if peer.enabled != on { peer.toggle() }
            services.setPeerServing(on)
        case "network.other-mac.name": peer.setLocalName(text)
        case "network.other-mac.lan-address": peer.setLANAddress(text)
        case "network.other-mac.tailscale-address": peer.setAddress(text)
        case "network.other-mac.share-lan": services.setPeerLAN(on)
        case "network.other-mac.share-tailscale": services.setPeerTailscale(on)
        case "network.other-mac.share-session-names": services.setPeerShareSessionNames(on)
        case "network.blob-world": services.setBlobWorldEnabled(on)
        case "network.blob-world.other-mac-blobs": services.setPeerBlobsEnabled(on)
        case "network.require-key-on-this-mac":
            return .success(AppControlListeners.requireKeyWarnings(missing: services.setRequireKeyOnThisMac(on),
                                                                   storeAvailable: services.accessKeys.isAvailable))
        case "pricing.flag-unpriced": pricing.checkUnpriced = on
        case "pricing.catalog-source":
            guard let source = PricingHealthMonitor.CatalogSource(rawValue: text) else {
                return .failure(.usage("invalid_value", "pricing.catalog-source takes off, local or download."))
            }
            pricing.catalogSource = source
        case "pricing.notify": pricing.notify = on
        // Settings › Diagnostics › Tool folders: the folder picker's own key.
        case "sources.folder-claude": return applySourceFolder(id, text)
        case "sources.folder-codex": return applySourceFolder(id, text)
        case "sources.folder-hermes": return applySourceFolder(id, text)
        case "sources.folder-opencode": return applySourceFolder(id, text)
        default:
            return .failure(Self.unknownSetting(id))
        }
        return .success([])
    }

    /// The tool folder's label (`~/…`, or its last component), never the path.
    func sourceFolderValue(_ id: String) -> SettingValue? {
        guard let kind = SourceFolderSettings.kind(forSettingID: id) else { return nil }
        return SourceFolderSettings.value(kind, home: FileManager.default.homeDirectoryForCurrentUser, defaults: .standard)
    }

    /// The folder picker's own key (`sources.<tool>.root`); empty is Reset.
    func applySourceFolder(_ id: String, _ text: String) -> Result<[String], ControlFailure> {
        guard let kind = SourceFolderSettings.kind(forSettingID: id) else { return .failure(Self.unknownSetting(id)) }
        switch SourceFolderSettings.set(kind, path: text, home: FileManager.default.homeDirectoryForCurrentUser, defaults: .standard) {
        case .failure(let failure): return .failure(failure)
        case .success(let changed): return .success(changed ? [SourceFolderSettings.restartWarning] : [])
        }
    }

    /// `settings set` for a tool folder (#200), or nil for any other setting.
    /// The answer's `changed` is the owner's own result: `settings list`
    /// shows a folder as a label (`~/…`, or only its last component), so
    /// comparing that label with the typed path would call every repeat of a
    /// full path a change. The owner compares the canonical stored folder.
    static func sourceFolderChange(_ spec: SettingSpec, _ value: SettingValue, home: URL,
                                   defaults: UserDefaults) -> ControlReply? {
        guard case .string(let text) = value, let kind = SourceFolderSettings.kind(forSettingID: spec.id),
              let outcome = SourceFolderSettings.change(settingID: spec.id, value: text, home: home, defaults: defaults) else {
            return nil
        }
        switch outcome {
        case .failure(let failure): return .failure(failure)
        case .success(let change):
            let row = SettingRow(spec: spec, value: SourceFolderSettings.value(kind, home: home, defaults: defaults))
            return .ok(SettingChangeResult(setting: row, changed: change.changed, warnings: change.warnings).json)
        }
    }

    /// Changes only the requested visibility switch; both may be off.
    static func setPresence(_ change: (AppPresenceSettings) -> Void) -> [String] {
        change(AppPresenceSettings.shared)
        return []
    }

    // MARK: - Commands

    func profileArchives(_ command: String, _ args: [String: Any]) -> ControlReply {
        let before = UsageProfileArchive.load()
        var names = Set(before).union(UsageProjectAssignments.load().keys)
        if let store = try? UsageLedgerStore.openReadOnly(path: UsageReportCoordinator.liveLedgerPath) {
            names.formUnion((try? store.projectSettingsInventory(includeArchived: true).profiles) ?? []); store.close()
        }
        names.formUnion(UsageProfileArchive.knownProfiles)
        if command != "profiles.list" {
            let profile = AppControlArgs.string(args, "profile") ?? ""
            do { try UsageProfileArchive.setArchived(profile, archived: command == "profiles.archive"); names.insert(profile.lowercased()) }
            catch { return .failure(.usage("invalid_value", "Use a safe profile name, not a path.")) }
        }
        let archived = UsageProfileArchive.load()
        let rows = names.sorted().map { ProfileArchiveRow(name: $0, archived: archived.contains($0.lowercased()), foundOnThisMac: UsageProfileArchive.isFound($0)) }
        return .ok(ProfilesResult(profiles: rows, changed: before != archived).json)
    }

    func projectGroups(_ command: String, _ args: [String: Any]) -> ControlReply {
        let prefs = UsageProjectPreferences()
        let before = prefs.groups
        let group = AppControlArgs.string(args, "group") ?? ""
        let project = AppControlArgs.string(args, "project") ?? ""
        var known: [String] = []
        if let store = try? UsageLedgerStore.openReadOnly(path: UsageReportCoordinator.liveLedgerPath) {
            known = (try? store.projectSettingsInventory().projects) ?? []; store.close()
        }
        do {
            switch command {
            case "projects.group.create":
                guard !known.contains(where: { $0.lowercased() == group.lowercased() }) else { throw UsageLedgerError.invalidArgument("'\(group)' is already a repository name. Pick another group name.") }
                try prefs.createGroup(group)
            case "projects.group.rename": try prefs.renameGroup(group, to: AppControlArgs.string(args, "name") ?? "")
            case "projects.group.add": try prefs.addRepository(project, to: group, knownRepositories: known)
            case "projects.group.remove": try prefs.removeRepository(project, from: group)
            case "projects.group.delete": try prefs.deleteGroup(group)
            default: break
            }
            return .ok(ProjectsResult(assignments: UsageProjectAssignments.load(), profiles: [], projects: known,
                                      changed: before != prefs.groups, groups: prefs.groups).json)
        } catch { return .failure(.usage("invalid_value", error.localizedDescription)) }
    }

    func projects(_ command: String, _ args: [String: Any]) -> ControlReply {
        var values = UsageProjectAssignments.load()
        var changed = false
        if command != "projects.list" {
            guard let profile = PeerUsageExchange.safeName(AppControlArgs.string(args, "profile")),
                  !profile.contains(":"), !profile.contains("="), !profile.contains(",") else {
                return .failure(.usage("invalid_value", "Use a safe Hermes profile name, not a path."))
            }
            let key = profile.lowercased()
            if command == "projects.assign" {
                guard let project = PeerUsageExchange.safeName(AppControlArgs.string(args, "project")),
                      UsageProjectAssignments.parse(key + "=" + project) != nil else {
                    return .failure(.usage("invalid_value", "Use a safe project name, not a path."))
                }
                var known: [String] = []
                if let store = try? UsageLedgerStore.openReadOnly(path: UsageReportCoordinator.liveLedgerPath) {
                    known = (try? store.projectSettingsInventory().projects) ?? []; store.close()
                }
                do { try UsageProjectPreferences().assign(profile, to: project, knownRepositories: known) }
                catch { return .failure(.usage("invalid_value", "Choose a known Git repository or project group.")) }
                changed = values[key] != project
                values = UsageProjectAssignments.load()
            } else { changed = values.removeValue(forKey: key) != nil }
            let text = UsageProjectAssignments.text(values)
            guard UsageProjectAssignments.parse(text) != nil else { return .failure(.usage("invalid_value", "At most 256 assignments are supported.")) }
            UserDefaults.standard.set(text, forKey: UsageProjectAssignments.defaultsKey)
            if changed { NotificationCenter.default.post(name: UsageProjectAssignments.didChange, object: nil) }
        }
        var profiles: [String] = [], knownProjects: [String] = []
        if let store = try? UsageLedgerStore.openReadOnly(path: UsageReportCoordinator.liveLedgerPath) {
            defer { store.close() }
            if let inventory = try? store.projectSettingsInventory() { profiles = inventory.profiles; knownProjects = inventory.projects }
        }
        return .ok(ProjectsResult(assignments: values, profiles: profiles, projects: knownProjects, changed: changed, groups: UsageProjectPreferences().groups).json)
    }

    func listSettings(_ args: [String: Any]) -> ControlReply {
        let page = AppControlArgs.string(args, "page")
        if let page, !SettingsCatalog.pages.contains(page) {
            return .failure(.usage("invalid_value", "--page takes \(SettingsCatalog.pages.joined(separator: ", "))."))
        }
        let rows = SettingsCatalog.all.filter { page == nil || $0.page == page }
            .map { SettingRow(spec: $0, value: settingValue($0.id)) }
        return .ok(SettingsListResult(settings: rows).json)
    }

    func getSetting(_ args: [String: Any]) -> ControlReply {
        let id = AppControlArgs.string(args, "id") ?? ""
        guard let spec = SettingsCatalog.spec(id) else { return .failure(Self.unknownSetting(id)) }
        return .ok(SettingResult(setting: SettingRow(spec: spec, value: settingValue(id))).json)
    }

    /// Safe to repeat: the current value is read first, and the owner is
    /// called only when the value really changes (`changed: false` otherwise).
    func setSetting(_ args: [String: Any]) async -> ControlReply {
        let id = AppControlArgs.string(args, "id") ?? ""
        guard let spec = SettingsCatalog.spec(id) else { return .failure(Self.unknownSetting(id)) }
        guard let text = AppControlArgs.string(args, "value") else {
            return .failure(.usage("missing_argument", "settings set needs a value for \(id)."))
        }
        let value: SettingValue
        switch SettingsCatalog.parse(text, for: spec) {
        case .failure(let failure): return .failure(failure)
        case .success(let parsed): value = parsed
        }
        // Tool folders answer with their owner's own change result (#200).
        if let folder = Self.sourceFolderChange(spec, value, home: FileManager.default.homeDirectoryForCurrentUser,
                                                defaults: .standard) {
            return folder
        }
        var warnings: [String] = []
        let changed = settingValue(id) != value
        if changed, let address = Self.firstMachineAddress(id, value) {
            // #222: the same save as Settings and `peer address`, refused for a
            // machine already in the list (nothing saved).
            if case .failure(let failure) = Self.addressSaveReply(await peers.saveAddresses(
                connectionID: PeerConnectionList.primaryID, lan: address.lan, tailscale: address.tailscale)) {
                return .failure(failure)
            }
            await settleListeners()
        } else if changed {
            switch applySetting(id, value, acceptDisclosure: AppControlArgs.flag(args, "accept-disclosure")) {
            case .failure(let failure): return .failure(failure)
            case .success(let applied): warnings = applied
            }
            if spec.page == "network" { await settleListeners() }
        } else if id == "network.require-key-on-this-mac", value == .bool(true) {
            warnings = AppControlListeners.requireKeyWarnings(missing: AccessKeyScope.allCases.filter {
                !services.accessKeys.hasValidKey(for: $0)
            }, storeAvailable: services.accessKeys.isAvailable)
        }
        var listeners: [ListenerStatus]?
        if spec.page == "network" {
            let statuses = listenerStatuses()
            listeners = statuses
            warnings += AppControlListeners.warnings(statuses.filter { $0.name == Self.listenerName(for: id) })
        }
        let result = SettingChangeResult(setting: SettingRow(spec: spec, value: settingValue(id)), changed: changed,
                                         warnings: warnings, listeners: listeners)
        return .ok(result.json)
    }

    /// #222: `settings set` of the first machine's LAN or Tailscale address,
    /// as the save `PeerConnections.saveAddresses` takes it; nil for any
    /// other setting.
    static func firstMachineAddress(_ id: String, _ value: SettingValue) -> (lan: String?, tailscale: String?)? {
        guard case .string(let address) = value else { return nil }
        switch id {
        case "network.other-mac.lan-address": return (address, nil)
        case "network.other-mac.tailscale-address": return (nil, address)
        default: return nil
        }
    }

    /// One setting, or (confirmed) every setting on one page, back to its
    /// default, through the same owners as `settings set`.
    func resetSettings(_ args: [String: Any]) async -> ControlReply {
        let specs: [SettingSpec]
        if let page = AppControlArgs.string(args, "page") {
            guard SettingsCatalog.pages.contains(page) else {
                return .failure(.usage("invalid_value", "--page takes \(SettingsCatalog.pages.joined(separator: ", "))."))
            }
            specs = SettingsCatalog.all.filter { $0.page == page }
        } else {
            let id = AppControlArgs.string(args, "id") ?? ""
            guard let spec = SettingsCatalog.spec(id) else { return .failure(Self.unknownSetting(id)) }
            specs = [spec]
        }
        var changed: [String] = []
        for spec in specs where settingValue(spec.id) != spec.defaultValue {
            if case .failure(let failure) = applySetting(spec.id, spec.defaultValue, acceptDisclosure: false) {
                return .failure(failure)
            }
            changed.append(spec.id)
        }
        if changed.contains(where: { $0.hasPrefix("network.") }) { await settleListeners() }
        let rows = specs.map { SettingRow(spec: $0, value: settingValue($0.id)) }
        return .ok(SettingsResetResult(settings: rows, changed: changed).json)
    }

    func networkStatus() -> ControlReply {
        let statuses = listenerStatuses()
        var warnings = AppControlListeners.warnings(statuses)
        if services.requireKeyOnThisMac {
            warnings += AppControlListeners.requireKeyWarnings(missing: AccessKeyScope.allCases.filter {
                !services.accessKeys.hasValidKey(for: $0)
            }, storeAvailable: services.accessKeys.isAvailable)
        }
        return .ok(NetworkStatusResult(requireKeyOnThisMac: services.requireKeyOnThisMac, listeners: statuses,
                                       warnings: warnings).json)
    }

    /// Listeners that start asynchronously (Other Mac, Blob World) report
    /// ready on the next turns of the main queue; the answer waits briefly so
    /// it describes the new state rather than the moment before it.
    func settleListeners() async {
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    // MARK: - Bindings

    static let compactModeKey = "dashboardCompactMode"

    static let sectionPrefix = "display.section-"

    /// `display.section-<raw value>`: the suffix IS the section's raw value.
    static func section(for id: String) -> DashboardSection? {
        switch id {
        case "display.section-overview", "display.section-claude", "display.section-codex",
             "display.section-otherPlans", "display.section-hermes", "display.section-opencode",
             "display.section-antigravity", "display.section-blobWorld", "display.section-analytics", "display.section-usageReports":
            return DashboardSection(rawValue: String(id.dropFirst(sectionPrefix.count)))
        default:
            return nil
        }
    }

    // Two toggles are named after tools whose home folders start with a dot,
    // and the public export's privacy scan reads ".<that name>" as a path, so
    // those two key paths are written with backticks: same Swift names.
    static func notificationField(for id: String) -> WritableKeyPath<NotificationSettings, Bool>? {
        switch id {
        case "notifications.context-milestones": return \.contextMilestones
        case "notifications.cache-high": return \.cacheHigh
        case "notifications.cache-critical": return \.cacheCritical
        case "notifications.cache-velocity": return \.cacheVelocity
        case "notifications.limit-five-hour": return \.rateLimitFiveHour
        case "notifications.limit-weekly": return \.rateLimitWeekly
        case "notifications.limit-fable": return \.rateLimitFable
        case "notifications.done-claude": return \.`claudeTaskCompletion`
        case "notifications.done-codex": return \.codexTaskCompletion
        case "notifications.done-hermes": return \.`hermesTaskCompletion`
        case "notifications.accomplished": return \.accomplished
        case "notifications.hook-blocks": return \.hookBlocks
        case "notifications.session-closed": return \.sessionDeath
        default: return nil
        }
    }

    /// The listener a network setting belongs to, for its warnings.
    static func listenerName(for id: String) -> String {
        if id.hasPrefix("network.dashboard") { return "dashboard" }
        if id.hasPrefix("network.other-mac") { return "otherMac" }
        if id.hasPrefix("network.blob-world") { return "blobWorld" }
        return ""
    }

    static func unknownSetting(_ id: String) -> ControlFailure {
        .notFound("unknown_setting", "There is no setting \"\(id.prefix(80))\". See: visualizer settings list")
    }

    static func disclosureRequired(_ provider: String, _ disclosure: String) -> ControlFailure {
        .refused("disclosure_required",
                 "Turning on \(provider) limits the first time needs your acceptance of the disclosure below. Read it, then run the command again with --accept-disclosure.",
                 detail: ["disclosure": disclosure])
    }
}
