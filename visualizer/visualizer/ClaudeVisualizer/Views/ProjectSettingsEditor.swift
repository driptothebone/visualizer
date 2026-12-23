import SwiftUI
import ClaudeVisualizerCore
import TicToolsTheme

/// Settings › Projects (#209): reads the profiles and projects the usage
/// ledger knows, then shows them grouped by project.
struct ProjectsSettingsView: View {
    @State private var profiles: [String] = []
    @State private var repositories: [String] = []
    @State private var inventoryError: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let inventoryError { SettingsNote(inventoryError, tint: .orange) }
            if loaded || inventoryError != nil {
                ProjectSettingsEditor(profiles: profiles, repositories: repositories)
            }
        }
        .task {
            let ledgerPath = UsageReportCoordinator.liveLedgerPath
            let inventory = await Task.detached(priority: .utility) { () -> (profiles: [String], projects: [String])? in
                guard let store = try? UsageLedgerStore.openReadOnly(path: ledgerPath) else { return nil }
                defer { store.close() }
                return try? store.projectSettingsInventory(includeArchived: true)
            }.value
            if let inventory {
                profiles = inventory.profiles
                repositories = inventory.projects
                inventoryError = nil
            } else {
                inventoryError = String(localized: "The usage ledger is not available yet.", bundle: VisualizerLocalization.bundle)
            }
            loaded = true
        }
    }
}

/// The owner-editable project preferences only; never reads source databases.
/// Each project is one collapsible row holding its profiles; profiles with no
/// project share one group; archived ones are collapsed. Select profiles in
/// any group and move them together.
struct ProjectSettingsEditor: View {
    let profiles: [String]
    let repositories: [String]
    var foundProfiles: Set<String>? = nil
    /// Where assignments, groups and archive marks are written.
    var defaults: UserDefaults = .standard
    @AppStorage(UsageProjectAssignments.defaultsKey) private var assignmentsText = ""
    @AppStorage(UsageProjectPreferences.groupsKey) private var groupsData = Data()
    @AppStorage(UsageProfileArchive.defaultsKey) private var archivedProfilesText = ""
    @State private var selected: Set<String> = []
    @State private var choosingTarget = false
    @State private var search = ""
    @State private var newGroup = ""
    @State private var renaming: String?
    @State private var renameDraft = ""
    @State private var error: String?

    private var prefs: UsageProjectPreferences { UsageProjectPreferences(defaults: defaults) }
    private var groups: [String: [String]] {
        (try? JSONDecoder().decode([String: [String]].self, from: groupsData)) ?? [:]
    }
    private var assignments: [String: String] { UsageProjectAssignments.parse(assignmentsText) ?? [:] }
    private var archived: Set<String> { Set(archivedProfilesText.split(separator: ",").map(String.init)) }
    private var activeProfiles: [String] { UsageProfileArchive.visible(profiles, archived: archived) }
    private var targets: [String] {
        (repositories + Array(groups.keys)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
    }

    /// Active profiles by project, projects in name order.
    private var byProject: [(project: String, profiles: [String])] {
        var result: [String: [String]] = [:]
        for profile in activeProfiles {
            if let project = assignments[profile.lowercased()] { result[project, default: []].append(profile) }
        }
        return result.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { ($0, result[$0] ?? []) }
    }

    private var unassigned: [String] {
        activeProfiles.filter { assignments[$0.lowercased()] == nil }
    }

    private func edit(_ operation: () throws -> Void) {
        do { try operation(); error = nil } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        let registry = SourceRegistry.current
        let found = foundProfiles ?? Set(activeProfiles.filter { UsageProfileArchive.isFound($0, registry: registry) })
        return VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: String(localized: "Profiles", bundle: VisualizerLocalization.bundle)) {
                if activeProfiles.isEmpty {
                    SettingsNote(String(localized: "No Hermes profiles recorded yet.", bundle: VisualizerLocalization.bundle))
                        .padding(.vertical, 8)
                }
                ForEach(Array(byProject.enumerated()), id: \.offset) { index, entry in
                    if index > 0 { SettingsRowDivider() }
                    projectRow(entry.project, profiles: entry.profiles, found: found,
                               isGroup: groups[entry.project] != nil)
                }
                if !unassigned.isEmpty {
                    if !byProject.isEmpty { SettingsRowDivider() }
                    projectRow(nil, profiles: unassigned, found: found, isGroup: false)
                }
            }
            if !selected.isEmpty { selectionBar }
            if let error {
                SettingsNote(error, tint: .red)
            }
            if !archived.isEmpty { archivedGroup }
            groupsSection
            SettingsGuide(topics: [
                (String(localized: "How a session gets its project", bundle: VisualizerLocalization.bundle),
                 String(localized: "A real Git working folder wins over the project chosen here. A profile's project applies to all its history, including named profiles from other machines. No session or token data is changed.", bundle: VisualizerLocalization.bundle)),
            ])
        }
        .alert(String(localized: "Rename group", bundle: VisualizerLocalization.bundle),
               isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(String(localized: "Group name", bundle: VisualizerLocalization.bundle), text: $renameDraft)
            Button(String(localized: "Cancel", bundle: VisualizerLocalization.bundle), role: .cancel) { renaming = nil }
            Button(String(localized: "Rename", bundle: VisualizerLocalization.bundle)) {
                if let group = renaming { edit { try prefs.renameGroup(group, to: renameDraft) } }
                renaming = nil
            }
        }
    }

    // MARK: Projects

    /// One project (or "No project") and its profiles, collapsed until opened.
    private func projectRow(_ project: String?, profiles: [String], found: Set<String>, isGroup: Bool) -> some View {
        let picked = profiles.filter(selected.contains).count
        let count = VisualizerLocalization.format(profiles.count == 1 ? "%@ profile" : "%@ profiles",
                                                  VisualizerLocalization.argument(profiles.count))
        return SettingsDisclosureRow(
            title: project ?? String(localized: "No project", bundle: VisualizerLocalization.bundle),
            icon: project == nil ? "tray" : (isGroup ? "folder.badge.gearshape" : "folder"),
            summary: picked > 0 ? VisualizerLocalization.format("%@ selected", VisualizerLocalization.argument(picked)) : count
        ) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Spacer()
                    let all = profiles.allSatisfy(selected.contains)
                    Button(all ? String(localized: "Select none", bundle: VisualizerLocalization.bundle)
                               : String(localized: "Select all", bundle: VisualizerLocalization.bundle)) {
                        if all { selected.subtract(profiles) } else { selected.formUnion(profiles) }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                ForEach(profiles, id: \.self) { profile in
                    profileLine(profile, found: found.contains(profile))
                }
            }
        }
    }

    private func profileLine(_ profile: String, found: Bool) -> some View {
        let isSelected = selected.contains(profile)
        return Button {
            if isSelected { selected.remove(profile) } else { selected.insert(profile) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                Text(UsageReportDashboard.profileDisplayName(profile))
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if !found {
                    Text(String(localized: "Not on this Mac", bundle: VisualizerLocalization.bundle))
                        .themedText(.caption)
                        .fixedSize()
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Acts on every selected profile at once.
    private var selectionBar: some View {
        SettingsGroup {
            SettingsControlRow(title: VisualizerLocalization.format(selected.count == 1 ? "%@ profile selected" : "%@ profiles selected",
                                                                    VisualizerLocalization.argument(selected.count))) {
                HStack(spacing: 6) {
                    Button(String(localized: "Move to…", bundle: VisualizerLocalization.bundle)) {
                        search = ""
                        choosingTarget = true
                    }
                    .settingsActionButton()
                    .popover(isPresented: $choosingTarget) { targetPicker }
                    Button(String(localized: "Archive", bundle: VisualizerLocalization.bundle)) {
                        edit { for profile in selected { try UsageProfileArchive.setArchived(profile, archived: true, defaults: defaults) } }
                        selected = []
                    }
                    .settingsActionButton()
                }
            }
        }
    }

    /// Searchable, scrolls inside its own frame.
    private var targetPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(String(localized: "Search projects and groups", bundle: VisualizerLocalization.bundle), text: $search)
                .textFieldStyle(.themed)
            Button(String(localized: "No project", bundle: VisualizerLocalization.bundle)) { move(to: nil) }
                .buttonStyle(.plain)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(targets, id: \.self) { target in
                        Button {
                            move(to: target)
                        } label: {
                            HStack {
                                Text(target).lineLimit(1).truncationMode(.middle)
                                if groups[target] != nil {
                                    Text(String(localized: "group", bundle: VisualizerLocalization.bundle)).themedText(.caption)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
        }
        .padding(12)
        .frame(width: 290)
    }

    private func move(to target: String?) {
        edit {
            for profile in selected.sorted() {
                try prefs.assign(profile, to: target, knownRepositories: repositories)
            }
        }
        selected = []
        choosingTarget = false
    }

    // MARK: Archived

    private var archivedGroup: some View {
        SettingsGroup {
            SettingsDisclosureRow(title: String(localized: "Archived profiles", bundle: VisualizerLocalization.bundle),
                                  icon: "archivebox", summary: archived.count.formatted()) {
                ForEach(archived.sorted(), id: \.self) { profile in
                    HStack {
                        Text(UsageReportDashboard.profileDisplayName(profile))
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button(String(localized: "Unarchive", bundle: VisualizerLocalization.bundle)) {
                            edit { try UsageProfileArchive.setArchived(profile, archived: false, defaults: defaults) }
                        }
                        .settingsActionButton()
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    // MARK: Project groups

    private var groupsSection: some View {
        SettingsGroup(title: String(localized: "Project groups", bundle: VisualizerLocalization.bundle)) {
            ForEach(groups.keys.sorted(), id: \.self) { group in
                groupRow(group)
                SettingsRowDivider()
            }
            HStack(spacing: 8) {
                TextField(String(localized: "New group name", bundle: VisualizerLocalization.bundle), text: $newGroup)
                    .textFieldStyle(.themed)
                Button(String(localized: "Create", bundle: VisualizerLocalization.bundle)) {
                    edit {
                        guard !repositories.contains(where: { $0.lowercased() == newGroup.lowercased() }) else {
                            throw UsageLedgerError.invalidArgument("'\(newGroup)' is already a repository name. Pick another group name.")
                        }
                        try prefs.createGroup(newGroup)
                        newGroup = ""
                    }
                }
                .settingsActionButton()
                .disabled(newGroup.isEmpty)
            }
            .padding(.vertical, 8)
        }
    }

    private func groupRow(_ group: String) -> some View {
        let members = groups[group] ?? []
        return SettingsDisclosureRow(
            title: group, icon: "folder.badge.gearshape",
            summary: VisualizerLocalization.format(members.count == 1 ? "%@ repository" : "%@ repositories",
                                                   VisualizerLocalization.argument(members.count))
        ) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(members, id: \.self) { repository in
                    HStack {
                        Text(repository).font(.callout).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button(String(localized: "Remove", bundle: VisualizerLocalization.bundle)) {
                            edit { try prefs.removeRepository(repository, from: group) }
                        }
                        .settingsActionButton()
                    }
                }
                // One line when it fits, otherwise the menu above the two buttons.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        addRepositoryMenu(group, members: members)
                        Spacer(minLength: 8)
                        groupButtons(group)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        addRepositoryMenu(group, members: members)
                        HStack(spacing: 6) { groupButtons(group) }
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func addRepositoryMenu(_ group: String, members: [String]) -> some View {
        Menu(String(localized: "Add repository", bundle: VisualizerLocalization.bundle)) {
            ForEach(repositories.filter { !members.contains($0.lowercased()) }, id: \.self) { repository in
                Button(repository) { edit { try prefs.addRepository(repository, to: group, knownRepositories: repositories) } }
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func groupButtons(_ group: String) -> some View {
        Button(String(localized: "Rename…", bundle: VisualizerLocalization.bundle)) { renaming = group; renameDraft = group }
            .settingsActionButton()
            .fixedSize()
        Button(String(localized: "Delete", bundle: VisualizerLocalization.bundle), role: .destructive) {
            edit { try prefs.deleteGroup(group) }
        }
        .settingsActionButton()
        .fixedSize()
    }
}
