import Foundation

// #192 parity: the Settings actions that were persisted values with no CLI
// counterpart. Each rule lives here, in Core, so the app's router, the tests
// (with a temporary home folder and isolated defaults) and the docs share it.

// MARK: - Tool folders

/// Settings › Diagnostics › Tool folders: where visualizer reads a coding
/// tool's data from. The window stores `sources.<tool>.root` in the standard
/// defaults and `SourceRegistryCache` reads exactly that key; this is the one
/// place that writes it besides the folder picker.
public enum SourceFolderSettings {
    /// The setting id (`sources.folder-claude`).
    public static let settingPrefix = "sources.folder-"
    /// Longest path accepted, in UTF-8 bytes (PATH_MAX).
    public static let maximumBytes = 1024

    public static func settingID(_ kind: SourceRegistry.Kind) -> String { settingPrefix + kind.rawValue }

    public static func kind(forSettingID id: String) -> SourceRegistry.Kind? {
        guard id.hasPrefix(settingPrefix) else { return nil }
        return SourceRegistry.Kind(rawValue: String(id.dropFirst(settingPrefix.count)))
    }

    /// The defaults key the folder picker and `SourceRegistryCache` use.
    public static func defaultsKey(_ kind: SourceRegistry.Kind) -> String { "sources.\(kind.rawValue).root" }

    /// The stored override, or nil when detection is in charge.
    public static func override(_ kind: SourceRegistry.Kind, defaults: UserDefaults) -> String? {
        guard let path = defaults.string(forKey: defaultsKey(kind)), path.hasPrefix("/") else { return nil }
        return path
    }

    /// A path that can be a folder: absolute or `~`/`~/…`, no control
    /// characters, within the length bound. Says nothing about the disk.
    public static func isPlausible(_ text: String) -> Bool {
        guard text.utf8.count <= maximumBytes, text == "~" || text.hasPrefix("~/") || text.hasPrefix("/"),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        return true
    }

    /// Sets (or, for an empty path, clears) one tool's folder. The folder must
    /// exist now, as the picker only offers folders that do. Nothing is
    /// created, read or opened here. Returns whether the stored value changed.
    public static func set(_ kind: SourceRegistry.Kind, path raw: String, home: URL,
                           defaults: UserDefaults) -> Result<Bool, ControlFailure> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = override(kind, defaults: defaults)
        if text.isEmpty {
            guard before != nil else { return .success(false) }
            defaults.removeObject(forKey: defaultsKey(kind))
            return .success(true)
        }
        guard isPlausible(text) else {
            return .failure(.usage("invalid_value", "\(settingID(kind)) takes a folder as an absolute path or ~/path (or an empty string)."))
        }
        let expanded = text == "~" ? home.path : text.hasPrefix("~/") ? home.path + text.dropFirst() : text
        let folder = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            return .failure(.usage("folder_not_found", "\(label(folder.path, home: home)) is not a folder on this Mac."))
        }
        guard folder.path != before else { return .success(false) }
        defaults.set(folder.path, forKey: defaultsKey(kind))
        return .success(true)
    }

    /// Said after a folder really changed: the readers pick it up at launch.
    public static let restartWarning = "Takes effect after visualizer restarts."

    /// What `settings set sources.folder-…` answers (#200), for a setting id
    /// that is a tool folder (nil for any other id): the owner's own change
    /// result from `set`, never a comparison of the label `settings list`
    /// shows (`~/…` or a last component) with the path that was typed, which
    /// would call every repeat of a full path a change.
    public static func change(settingID id: String, value: String, home: URL,
                              defaults: UserDefaults) -> Result<(changed: Bool, warnings: [String]), ControlFailure>? {
        guard let kind = kind(forSettingID: id) else { return nil }
        switch set(kind, path: value, home: home, defaults: defaults) {
        case .failure(let failure): return .failure(failure)
        case .success(let changed): return .success((changed, changed ? [restartWarning] : []))
        }
    }

    /// How a path appears in an answer: `~/…` inside the home folder, else
    /// only its last component (a path outside it can carry private parents).
    public static func label(_ path: String, home: URL) -> String {
        VisualizerCLIPathLabel.display(URL(fileURLWithPath: path), home: home)
    }

    /// The value `settings list` shows: the label, or empty while detection
    /// is in charge.
    public static func value(_ kind: SourceRegistry.Kind, home: URL, defaults: UserDefaults) -> SettingValue {
        .string(override(kind, defaults: defaults).map { label($0, home: home) } ?? "")
    }
}

// MARK: - Self-hosted model names and prices

/// Settings › Connections › Self-hosted: a model's name and its four prices,
/// through the same `SelfHostedModels` owner the window saves with.
public enum SelfHostedModelSettings {
    public static let priceNames = ["input", "output", "cache-read", "cache-write"]

    /// Every model seen plus every model with a saved name or prices, sorted.
    public static func rows(detected: [SelfHostedModels.DetectedModel], defaults: UserDefaults) -> [SelfHostedModelRow] {
        let configurations = SelfHostedModels.configurations(defaults: defaults)
        var seen: [String: SelfHostedModels.DetectedModel] = [:]
        for model in detected { seen[model.id] = model }
        var rows: [SelfHostedModelRow] = []
        for model in seen.values {
            rows.append(row(host: model.host, model: model.model, configuration: configurations[model.host]?[model.model],
                            tokens: model.tokens))
        }
        for (host, models) in configurations {
            for (model, configuration) in models where seen[host + "\n" + model] == nil {
                rows.append(row(host: host, model: model, configuration: configuration, tokens: nil))
            }
        }
        return rows.sorted { ($0.host, $0.model) < ($1.host, $1.model) }
    }

    static func row(host: String, model: String, configuration: SelfHostedModels.Configuration?, tokens: Int64?) -> SelfHostedModelRow {
        return SelfHostedModelRow(host: host, model: model, name: configuration?.name,
                                  prices: configuration?.prices ?? ["", "", "", ""],
                                  priceSource: priceSource(model: model, configuration: configuration), tokens: tokens)
    }

    /// The owner's own order (`SelfHostedModels.resolve`): the effective
    /// name (the saved name, else the model the server reported) in the
    /// published catalogue first, then the person's own prices. A model
    /// nobody named still has its published price when the catalogue lists
    /// it (#200); a model it does not list stays unpriced.
    static func priceSource(model: String, configuration: SelfHostedModels.Configuration?) -> String {
        let name = SelfHostedModels.effectiveName(detectedModel: model, configuration: configuration)
        if SelfHostedModels.catalogueRow(name) != nil { return "catalogue" }
        return configuration?.hasUserPrice == true ? "user" : "none"
    }

    /// Saves a name and prices for one model of one host. A name that is a
    /// published model's keeps its published price: typed prices are dropped,
    /// exactly as the window does. Returns the saved row and whether anything
    /// changed.
    public static func set(host rawHost: String, model: String, name: String, prices: [String],
                           defaults: UserDefaults) -> Result<(row: SelfHostedModelRow, changed: Bool), ControlFailure> {
        guard let host = SelfHostedNameRules.host(rawHost), !AccessKeyStore.nameLooksLikeSecret(host),
              !AccessKeyStore.nameLooksLikeSecret(rawHost) else {
            return .failure(.usage("invalid_value", "names models set takes your own server's address on a private network, for example http://server.local:8000."))
        }
        guard SelfHostedModels.safeModel(model) else {
            return .failure(.usage("invalid_value", "The model must be 1 to 200 characters, never a key or token."))
        }
        let configuration: SelfHostedModels.Configuration
        do {
            let catalogued = SelfHostedModels.catalogueRow(name.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
            configuration = try SelfHostedModels.Configuration(name: name, prices: catalogued ? ["", "", "", ""] : prices)
        } catch SelfHostedModels.ValidationError.invalidPrice {
            return .failure(.usage("invalid_value", "A price is USD per million tokens: a number from 0 to 1,000,000 with up to 6 decimal places, or empty for no price."))
        } catch {
            return .failure(.usage("invalid_value", "The model name must be 1 to 200 characters, never a key or token."))
        }
        let before = SelfHostedModels.configuration(host: host, model: model, defaults: defaults)
        do {
            try SelfHostedModels.save(configuration, host: host, detectedModel: model, defaults: defaults)
        } catch {
            return .failure(.failed("model_not_saved", "The model name and prices could not be saved."))
        }
        return .success((row(host: host, model: model, configuration: configuration, tokens: nil), before != configuration))
    }

    /// Forgets the name and prices of one model. Nothing else changes: its
    /// tokens still count under the model's own name.
    public static func remove(host rawHost: String, model: String,
                              defaults: UserDefaults) -> Result<(host: String, changed: Bool), ControlFailure> {
        guard let host = SelfHostedNameRules.host(rawHost), !AccessKeyStore.nameLooksLikeSecret(host),
              !AccessKeyStore.nameLooksLikeSecret(rawHost) else {
            return .failure(.usage("invalid_value", "Use your server's address on a private network, never a key or token."))
        }
        guard SelfHostedModels.safeModel(model) else {
            return .failure(.usage("invalid_value", "The model must be 1 to 200 characters, never a key or token."))
        }
        guard SelfHostedModels.configuration(host: host, model: model, defaults: defaults) != nil else { return .success((host, false)) }
        do {
            try SelfHostedModels.save(nil, host: host, detectedModel: model, defaults: defaults)
        } catch {
            return .failure(.failed("model_not_saved", "The model name and prices could not be removed."))
        }
        return .success((host, true))
    }
}
