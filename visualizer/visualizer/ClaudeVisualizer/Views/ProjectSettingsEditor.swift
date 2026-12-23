import SwiftUI
import ClaudeVisualizerCore
import TicToolsTheme

/// Settings › Projects (#209): reads the profiles and projects the usage
/// ledger knows, then shows them grouped by project.
struct ProjectsSettingsView: View {
    @State private var profiles: [String] = []
    @State private var repositories: [String] = []
    @State private var aliases: [String: String] = [:]
    @State private var inventoryError: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let inventoryError { SettingsNote(inventoryError, tint: .orange) }
            if loaded || inventoryError != nil {
                ProjectSettingsEditor(profiles: profiles, repositories: repositories, aliases: aliases)
            }
        }
        .task {
            let ledgerPath = UsageReportCoordinator.liveLedgerPath
            let inventory = await Task.detached(priority: .utility) { () -> (profiles: [String], projects: [String], aliases: [String: String])? in
                guard let store = try? UsageLedgerStore.openReadOnly(path: ledgerPath) else { return nil }
                defer { store.close() }
                guard let values = try? store.projectSettingsInventory(includeArchived: true) else { return nil }
                return (values.profiles, values.projects, (try? store.projectAliases()) ?? [:])
            }.value
            if let inventory {
                profiles = inventory.profiles
                repositories = inventory.projects
                aliases = inventory.aliases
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
    var aliases: [String: String] = [:]
    var foundProfiles: Set<String>? = nil
    /// Where assignments, groups and archive marks are written.
    var defaults: UserDefaults = .standard
    @AppStorage(UsageProjectAssignments.defaultsKey) private var assignmentsText = ""
    @AppStorage(UsageProjectPreferences.groupsKey) private var groupsData = Data()
    @AppStorage(UsageProfileArchive.defaultsKey) private var archivedProfilesText = ""
    @State private var selected: Set<String> = []
    @State private var choosingTarget = false
    @State private var search = ""
    @State private var profileSearch = ""
    @State private var newGroup = ""
    @State private var renaming: String?
    @State private var renameDraft = ""
    @State private var error: String?

    private var prefs: UsageProjectPreferences { UsageProjectPreferences(defaults: defaults) }
    private var groups: [String: [String]] {
        (try? JSONDecoder().decode([String: [String]].self, from: groupsData)) ?? [:]
    }
    private var assignments: [String: String] {
        let groupNames = Set(groups.keys.map { $0.lowercased() })
        return (UsageProjectAssignments.parse(assignmentsText) ?? [:]).mapValues { name in
            groupNames.contains(name.lowercased()) ? name : (aliases[name.lowercased()] ?? name)
        }
    }
    private var archived: Set<String> { Set(archivedProfilesText.split(separator: ",").map(String.init)) }
    private var activeProfiles: [String] { UsageProfileArchive.visible(profiles, archived: archived) }
    private var targets: [String] {
        let query = MenuSearchQuery(search)
        return (repositories + Array(groups.keys)).filter(query.matches)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Active profiles by project, projects in name order.
    private func grouped(_ profiles: [String], assignments: [String: String]) -> [(project: String, profiles: [String])] {
        var result: [String: [String]] = [:]
        for profile in profiles {
            if let project = assignments[profile.lowercased()] { result[project, default: []].append(profile) }
        }
        return result.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { ($0, result[$0] ?? []) }
    }

    private func edit(_ operation: () throws -> Void) {
        do { try operation(); error = nil } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        let registry = SourceRegistry.current
        let profiles = activeProfiles
        let assignments = self.assignments
        let byProject = grouped(profiles, assignments: assignments)
        let unassigned = profiles.filter { assignments[$0.lowercased()] == nil }
        let found = foundProfiles ?? Set(profiles.filter { UsageProfileArchive.isFound($0, registry: registry) })
        return VStack(alignment: .leading, spacing: 14) {
            if !selected.isEmpty { selectionBar }
            SettingsGroup(title: String(localized: "Profiles", bundle: VisualizerLocalization.bundle)) {
                if profiles.count > 12 || !profileSearch.isEmpty {
                    TextField(String(localized: "Search profiles and projects", bundle: VisualizerLocalization.bundle), text: $profileSearch)
                        .textFieldStyle(.themed)
                        .padding(.vertical, 6)
                }
                if profiles.isEmpty {
                    SettingsNote(String(localized: "No Hermes profiles recorded yet.", bundle: VisualizerLocalization.bundle))
                        .padding(.vertical, 8)
                } else if profileSearch.isEmpty {
                    ForEach(byProject, id: \.project) { entry in
                        if entry.project != byProject.first?.project { SettingsRowDivider() }
                        projectRow(entry.project, profiles: entry.profiles, found: found,
                                   isGroup: groups[entry.project] != nil)
                    }
                    if !unassigned.isEmpty {
                        if !byProject.isEmpty { SettingsRowDivider() }
                        projectRow(nil, profiles: unassigned, found: found, isGroup: false)
                    }
                } else {
                    let query = MenuSearchQuery(profileSearch)
                    let matches = profiles.filter { query.matches(UsageReportDashboard.profileDisplayName($0) + " " + (assignments[$0.lowercased()] ?? "")) }
                    if matches.isEmpty {
                        SettingsNote(String(localized: "No matches", bundle: VisualizerLocalization.bundle))
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(matches, id: \.self) { name in
                                    profileLine(name, found: found.contains(name), project: assignments[name.lowercased()])
                                }
                            }
                        }
                        .frame(height: min(264, CGFloat(matches.count) * 44))
                    }
                }
            }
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
                if profiles.count > 12 {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(profiles, id: \.self) { profile in
                                profileLine(profile, found: found.contains(profile))
                            }
                        }
                    }
                    .frame(height: 264)
                } else {
                    ForEach(profiles, id: \.self) { profile in
                        profileLine(profile, found: found.contains(profile))
                    }
                }
            }
        }
    }

    private func profileLine(_ profile: String, found: Bool, project: String? = nil) -> some View {
        let isSelected = selected.contains(profile)
        return Button {
            if isSelected { selected.remove(profile) } else { selected.insert(profile) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(UsageReportDashboard.profileDisplayName(profile))
                        .font(.callout)
                    if let project { Text(project).themedText(.caption) }
                }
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
                        edit {
                            try UsageProfileArchive.setArchived(Array(selected), archived: true, defaults: defaults)
                            selected = []
                        }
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
            try prefs.assign(selected.sorted(), to: target, knownRepositories: repositories)
            selected = []
        }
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
        let members = Array(Set((groups[group] ?? []).map { (aliases[$0.lowercased()] ?? $0).lowercased() })).sorted()
        let choices = repositories.filter { !members.contains($0.lowercased()) }
        return SettingsDisclosureRow(
            title: group, icon: "folder.badge.gearshape",
            summary: VisualizerLocalization.format(members.count == 1 ? "%@ repository" : "%@ repositories",
                                                   VisualizerLocalization.argument(members.count))
        ) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(members, id: \.self) { repository in
                    HStack {
                        Text(UsageProjectAssignments.projectLabel(repository)).font(.callout).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button(String(localized: "Remove", bundle: VisualizerLocalization.bundle)) {
                            edit { try prefs.removeRepository(repository, from: group, aliases: aliases) }
                        }
                        .settingsActionButton()
                    }
                }
                if !choices.isEmpty {
                    let label = String(localized: "Add repository", bundle: VisualizerLocalization.bundle)
                    ThemedMenuPicker(label, selection: Binding<String>(get: { "" }, set: { repository in
                        guard !repository.isEmpty else { return }
                        edit { try prefs.addRepository(repository, to: group, knownRepositories: repositories) }
                    }), options: [("", label)] + choices.map { ($0, $0) },
                                     allowsCompression: true, widthLabel: label, alwaysSearchable: true)
                }
                HStack(spacing: 6) {
                    Spacer()
                    Button(String(localized: "Rename…", bundle: VisualizerLocalization.bundle)) { renaming = group; renameDraft = group }
                        .settingsActionButton()
                    Button(String(localized: "Delete", bundle: VisualizerLocalization.bundle), role: .destructive) {
                        edit { try prefs.deleteGroup(group) }
                    }
                    .settingsActionButton()
                }
            }
            .padding(.vertical, 6)
        }
    }
}
