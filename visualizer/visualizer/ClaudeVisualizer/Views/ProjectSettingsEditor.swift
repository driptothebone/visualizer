import SwiftUI
import ClaudeVisualizerCore
import TicToolsTheme

/// The owner-editable project preferences only; never reads source databases.
struct ProjectSettingsEditor: View {
    let profiles: [String]
    let repositories: [String]
    var foundProfiles: Set<String>? = nil
    @AppStorage(UsageProjectAssignments.defaultsKey) private var assignmentsText = ""
    @AppStorage(UsageProjectPreferences.groupsKey) private var groupsData = Data()
    @AppStorage(UsageProfileArchive.defaultsKey) private var archivedProfilesText = ""
    @State private var search = ""
    @State private var choosing: String?
    @State private var newGroup = ""
    @State private var renaming: String?
    @State private var renameDraft = ""
    @State private var error: String?
    private var prefs: UsageProjectPreferences { UsageProjectPreferences() }
    private var groups: [String: [String]] {
        (try? JSONDecoder().decode([String: [String]].self, from: groupsData)) ?? [:]
    }
    private var assignments: [String: String] { UsageProjectAssignments.parse(assignmentsText) ?? [:] }
    private var archived: Set<String> { Set(archivedProfilesText.split(separator: ",").map(String.init)) }
    private var activeProfiles: [String] { UsageProfileArchive.visible(profiles, archived: archived) }
    private var choices: [String] {
        (repositories + Array(groups.keys)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
    }
    private func edit(_ operation: () throws -> Void) {
        do { try operation(); error = nil } catch { self.error = error.localizedDescription }
    }
    var body: some View {
        let registry = SourceRegistry.current
        let found = foundProfiles ?? Set(activeProfiles.filter { UsageProfileArchive.isFound($0, registry: registry) })
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(activeProfiles.filter { found.contains($0) }, id: \.self) { profile in profileRow(profile) }
            if activeProfiles.contains(where: { !found.contains($0) }) {
                Text("Not found on this Mac — archive?").font(.caption).foregroundStyle(.secondary)
                ForEach(activeProfiles.filter { !found.contains($0) }, id: \.self) { profile in profileRow(profile) }
            }
            if !archived.isEmpty {
                SettingsDisclosureRow(title: "Archived profiles") {
                    ForEach(archived.sorted(), id: \.self) { profile in
                        HStack {
                            Text(UsageReportDashboard.profileDisplayName(profile)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Unarchive") { edit { try UsageProfileArchive.setArchived(profile, archived: false) } }
                        }
                    }
                }
            }
            Divider()
            Text("Project groups").font(.headline)
            HStack {
                TextField("New group name", text: $newGroup).textFieldStyle(.themed)
                Button("Create") {
                    edit {
                        guard !repositories.contains(where: { $0.lowercased() == newGroup.lowercased() }) else {
                            throw UsageLedgerError.invalidArgument("'\(newGroup)' is already a repository name. Pick another group name.")
                        }
                        try prefs.createGroup(newGroup); newGroup = ""
                    }
                }.disabled(newGroup.isEmpty)
            }
            ForEach(groups.keys.sorted(), id: \.self) { group in groupRow(group) }
            if let error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
        .alert("Rename group", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Group name", text: $renameDraft)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let group = renaming { edit { try prefs.renameGroup(group, to: renameDraft) } }
                renaming = nil
            }
        }
    }
    private func profileRow(_ profile: String) -> some View {
        HStack {
            Text(UsageReportDashboard.profileDisplayName(profile)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Button("Archive") { edit { try UsageProfileArchive.setArchived(profile, archived: true) } }.font(.caption)
            Button(assignments[profile.lowercased()] ?? "No project") { search = ""; choosing = profile }
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 180, alignment: .trailing)
                .popover(isPresented: Binding(get: { choosing == profile }, set: { if !$0 { choosing = nil } })) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Search repositories and groups", text: $search).textFieldStyle(.themed)
                        Button("No project") { edit { try prefs.assign(profile, to: nil, knownRepositories: repositories) }; choosing = nil }
                        ScrollView {
                            LazyVStack(alignment: .leading) {
                                ForEach(choices, id: \.self) { target in
                                    Button(target + (groups[target] == nil ? "" : " (group)")) {
                                        edit { try prefs.assign(profile, to: target, knownRepositories: repositories) }; choosing = nil
                                    }.buttonStyle(.plain).padding(.vertical, 3)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 240)
                    }.padding(12).frame(width: 290)
                }
        }
    }
    private func groupRow(_ group: String) -> some View {
        SettingsDisclosureRow(title: group) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Rename") { renaming = group; renameDraft = group }
                    Button("Delete group", role: .destructive) { edit { try prefs.deleteGroup(group) } }
                }
                ForEach(groups[group] ?? [], id: \.self) { repository in
                    HStack {
                        Text(repository).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Remove") { edit { try prefs.removeRepository(repository, from: group) } }
                    }
                }
                Menu("Add repository") {
                    ForEach(repositories.filter { !(groups[group] ?? []).contains($0.lowercased()) }, id: \.self) { repository in
                        Button(repository) { edit { try prefs.addRepository(repository, to: group, knownRepositories: repositories) } }
                    }
                }
            }.padding(.vertical, 6)
        }
    }
}
