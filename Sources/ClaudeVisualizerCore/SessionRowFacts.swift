import Foundation

/// #206: what a live row's popover says: only facts the row itself does not
/// show, one per line. A caller passes nil for a fact that is on its row or
/// that nobody read; with nothing left there is no popover (an empty text).
public enum SessionRowFacts {
    /// A name at most this long fits every row at the narrowest window, so
    /// repeating it would add nothing; a longer one may be cut.
    static let alwaysVisibleNameLength = 24

    public enum Cost: Equatable, Sendable {
        case amount(String)
        /// Part of the usage has no price: never an amount that looks whole.
        case notFullyPriced
    }

    public static func text(
        shownName: String,
        fullTitle: String? = nil,
        project: String? = nil,
        machine: String? = nil,
        branch: String? = nil,
        started: String? = nil,
        tokens: String? = nil,
        context: String? = nil,
        cost: Cost? = nil,
        backend: String? = nil,
        notes: [String] = []
    ) -> String {
        var lines: [String] = []
        let title = fullTitle ?? shownName
        if title != shownName || title.count > alwaysVisibleNameLength { lines.append(title) }
        func add(_ label: String, _ value: String?) {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
            lines.append(VisualizerLocalization.text(label) + ": " + value)
        }
        add("Project", project == shownName ? nil : project)
        add("Machine", machine)
        add("Branch", branch)
        add("Started", started)
        add("Tokens", tokens)
        add("Context", context)
        switch cost {
        case .amount(let amount): add("Cost", amount)
        case .notFullyPriced: add("Cost", VisualizerLocalization.text("Not fully priced"))
        case nil: break
        }
        add("Provider", backend)
        lines += notes.filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }
}
