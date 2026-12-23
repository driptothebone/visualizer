import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Local display preferences; no server setup, ledger edits or peer credentials.
struct SelfHostedNamesSettingsView: View {
    @State private var names: [String: String]
    @State private var detected: [SelfHostedModels.DetectedModel]
    private let defaults: UserDefaults
    private let loadsLedger: Bool

    init(detectedModels: [SelfHostedModels.DetectedModel] = [], defaults: UserDefaults = .standard, loadsLedger: Bool = true) {
        self.defaults = defaults
        self.loadsLedger = loadsLedger
        _names = State(initialValue: Self.storedNames(defaults))
        _detected = State(initialValue: detectedModels)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
        SettingsGroup(title: "Self-hosted") {
            if detected.isEmpty && names.isEmpty {
                SettingsNote("No self-hosted machines detected yet.")
                    .padding(.vertical, 8)
            }
            ForEach(Array(Set(detected.map(\.host)).union(names.keys)).sorted(), id: \.self) { host in
                SelfHostedMachineEditor(host: host, name: names[host] ?? "Self-hosted", save: { value in
                    update { $0[host] = value }
                })
                ForEach(detected.filter { $0.host == host }) { model in
                    SelfHostedModelEditor(detected: model, defaults: defaults)
                }
                SettingsRowDivider()
            }
        }
        SettingsGuide(topics: [
            (VisualizerLocalization.text("About self-hosted models"),
             VisualizerLocalization.text("Models reported by your coding tools, grouped by private host. These settings do not connect to or configure a server. For per-model tracking, configure your inference server to report each model's real name. One generic name (for example, default) is one usage bucket. Names and prices are local to this Mac. API equivalent / not a bill.")),
        ])
        }
        .onReceive(NotificationCenter.default.publisher(for: SettingsChangeNotice.selfHostedNames)) { _ in
            names = Self.storedNames(defaults)
        }
        // #194: the 5-second refresh stops while the energy saver pauses
        // display work and restarts (reading at once) on the next look.
        .task(id: EnergySaver.shared.pausesDisplay) {
            guard loadsLedger, !EnergySaver.shared.pausesDisplay else { return }
            while !Task.isCancelled {
                let path = UsageReportCoordinator.liveLedgerPath
                detected = await Task.detached(priority: .utility) {
                    var rows = SelfHostedModels.liveModels()
                    if let store = try? UsageLedgerStore.openReadOnly(path: path) {
                        defer { store.close() }
                        let ledger = (try? store.detectedSelfHostedModels()) ?? []
                        for row in ledger {
                            if let index = rows.firstIndex(where: { $0.id == row.id }) { rows[index].tokens = max(rows[index].tokens, row.tokens) }
                            else { rows.append(row) }
                        }
                    }
                    return rows.sorted { $0.id < $1.id }
                }.value
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private static func storedNames(_ defaults: UserDefaults = .standard) -> [String: String] {
        defaults.dictionary(forKey: SelfHostedNameRules.defaultsKey) as? [String: String] ?? [:]
    }

    private func update(_ change: (inout [String: String]) -> Void) {
        var current = Self.storedNames(defaults)
        change(&current)
        defaults.set(current, forKey: SelfHostedNameRules.defaultsKey)
        names = current
        SettingsChangeNotice.post(SettingsChangeNotice.selfHostedNames)
    }
}

private struct SelfHostedMachineEditor: View {
    let host: String
    let name: String
    let save: (String?) -> Void
    @State private var draft: String = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(host).font(.headline).textSelection(.enabled)
            TextField(VisualizerLocalization.text("Machine display name"), text: $draft).textFieldStyle(.themed)
                .accessibilityLabel("Machine display name for \(host)")
            // The buttons go under the name when it does not fit beside them.
            ViewThatFits(in: .horizontal) {
                HStack {
                    savedName.fixedSize()
                    Spacer()
                    buttons
                }
                VStack(alignment: .leading, spacing: 6) {
                    savedName.fixedSize(horizontal: false, vertical: true)
                    HStack { buttons }
                }
            }
        }
        .padding(.vertical, 8)
        .onAppear { draft = name }
        .onChange(of: name) { _, value in draft = value }
    }

    private var savedName: some View {
        Text(name).font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var buttons: some View {
        Button(VisualizerLocalization.text("Save name")) { save(SelfHostedNameRules.name(draft)) }
            .settingsActionButton().disabled(SelfHostedNameRules.name(draft) == nil)
        Button(VisualizerLocalization.text("Remove name")) { save(nil); draft = "Self-hosted" }.settingsActionButton()
    }
}

struct SelfHostedModelEditor: View {
    let detected: SelfHostedModels.DetectedModel
    let defaults: UserDefaults
    @State private var name: String
    @State private var prices: [String]
    @State private var searching = false
    @State private var message: String?

    init(detected: SelfHostedModels.DetectedModel, defaults: UserDefaults) {
        self.detected = detected
        self.defaults = defaults
        let config = SelfHostedModels.configuration(host: detected.host, model: detected.model, defaults: defaults)
        _name = State(initialValue: config?.name ?? detected.model)
        _prices = State(initialValue: config?.prices ?? ["", "", "", ""])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(detected.model) · \(detected.tokens.formatted()) tokens").font(.subheadline)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            TextField(VisualizerLocalization.text("Search tracked models or type a name"), text: $name, onEditingChanged: { if $0 { searching = true } })
                .textFieldStyle(.themed).accessibilityLabel("Model name for \(detected.model)")
            if searching && !SelfHostedModels.suggestions(name).isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(SelfHostedModels.suggestions(name), id: \.self) { suggestion in
                            Button(suggestion) { name = suggestion; prices = ["", "", "", ""]; searching = false }
                                .buttonStyle(.plain).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4)
                        }
                    }
                }.frame(maxHeight: 140)
            }
            if SelfHostedModels.catalogueRow(name) != nil {
                Text(VisualizerLocalization.text("Published catalogue price · API equivalent / not a bill")).font(.caption).foregroundStyle(.secondary)
            } else {
                Text(VisualizerLocalization.text("Optional USD per million tokens. Empty = no price; tokens still count.")).font(.caption).foregroundStyle(.secondary)
                let labels = ["Input", "Output", "Cache read", "Cache write"]
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                    ForEach(0..<4, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(VisualizerLocalization.text(labels[index])).font(.caption)
                            TextField(VisualizerLocalization.text("No price"), text: $prices[index]).textFieldStyle(.themed)
                                .accessibilityLabel("\(labels[index]) USD per million tokens for \(detected.model)")
                        }
                    }
                }
            }
            HStack {
                if let message { Text(VisualizerLocalization.text(message)).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                Spacer()
                Button(VisualizerLocalization.text("Save model")) {
                    do {
                        let config = try SelfHostedModels.Configuration(name: name, prices: SelfHostedModels.catalogueRow(name) == nil ? prices : ["", "", "", ""])
                        try SelfHostedModels.save(config, host: detected.host, detectedModel: detected.model, defaults: defaults)
                        searching = false
                        message = "Saved. Reports update now; Analytics refreshes without re-ingestion."
                    } catch {
                        message = "Enter a model name and finite prices from 0 to 1,000,000 (up to 6 decimal places)."
                    }
                }.settingsActionButton()
            }
        }
        .padding(.vertical, 10)
    }
}
