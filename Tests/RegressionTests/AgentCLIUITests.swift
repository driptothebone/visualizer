import ClaudeVisualizerCore
import Foundation

// agent-cli lane — the Access keys settings (Settings › Connections › Access
// keys), the key rows on the Web dashboard and Other Mac pages, and the access
// log row.
//
// The runner links Core only, so the app's views are checked by their source:
// the page is reachable, every action goes to the one owner of the key list
// (`ExternalServicesController`), a new key's secret lives only in the create
// sheet's state and is dropped when it closes, the require-a-key switch is
// wired and honest, no view reads the Keychain, and the old single-token UI is
// gone. The words the rows rely on are checked against Core where Core owns
// them.

func runAgentCLIUITests() {
    testAccessKeysPageIsReachableFromConnections()
    testAccessKeysPageActionsGoToTheKeyListOwner()
    testNewKeySecretLivesOnlyInTheCreateSheet()
    testRequireKeySwitchIsWiredAndHonest()
    testNoViewReadsTheKeychainOrOpensItsOwnKeyList()
    testOldAccessTokenUIIsGone()
    testKeyRowsSayEverythingInPlainWords()
    testClosedNetworksSayWhyFromTheListener()
    testAccessLogRowsNameTheKeyAndColourRefusals()
    testAccessKeysVisualHarnessRendersBeforeAndAfter()
    testAccessKeysUIFilesCarryNoPrivateFragments()
    testShownOnceKeyCannotBeDismissedByReturn()
    testRemovingTheKeyFromTheOtherMacAsksFirst()
    testVoiceOverReadsTheNewKey()
    testDashboardReachTellsOffFromFailedFromStarting()
    testKeyWordsUseTheSwitchesNames()
    testKeyCountsRefreshWhenAKeyExpires()
    print("Agent CLI UI checks passed")
}

// MARK: - Helpers

private func uiExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: [agent-cli ui] \(message)\n", stderr)
        exit(1)
    }
}

private let uiRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private let uiViews = "visualizer/visualizer/ClaudeVisualizer/Views/"

private func uiSource(_ relative: String) -> String {
    (try? sourceText(contentsOf: uiRepositoryRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

/// The text between `start` and `end` (or the end of the file).
private func uiSection(_ text: String, from start: String, to end: String? = nil) -> String {
    guard let after = text.components(separatedBy: start).dropFirst().first else { return "" }
    guard let end else { return after }
    return after.components(separatedBy: end).first ?? after
}

private var uiDirectory: String { uiSource(uiViews + "ConnectionsSettingsView.swift") }
private var uiPage: String { uiSource(uiViews + "AccessKeysSettingsView.swift") }
private var uiRows: String { uiSource(uiViews + "ConnectionKeyRows.swift") }

// MARK: - Checks

private func testAccessKeysPageIsReachableFromConnections() {
    let directory = uiDirectory
    uiExpect(!directory.isEmpty && !uiPage.isEmpty && !uiRows.isEmpty, "the settings sources are readable")
    uiExpect(uiPage.contains("struct AccessKeysSettingsView: View"), "the Access keys page exists")
    uiExpect(directory.contains("case accessKeys") && directory.contains("case .accessKeys: \"Access keys\""),
             "Access keys is a connection page with its own title")

    let switchboard = uiSection(directory, from: "private var content", to: "private var connectionList")
    uiExpect(switchboard.contains("case .accessKeys?:") && switchboard.contains("accessKeysPage"),
             "Connections renders the Access keys page")
    let list = uiSection(directory, from: "private var connectionList", to: "private func open(")
    uiExpect(list.contains("SettingsNavigationRow(title: ConnectionPage.accessKeys.title") && list.contains("openAccessKeys(from: nil)"),
             "the Connections list has an Access keys row that opens the page")
    uiExpect(list.contains("AccessKeysWording.listStatus(accessKeyListing, now: Date())"),
             "the row's status counts the keys (\"2 keys\")")
    uiExpect(uiSection(directory, from: "private var accessKeysPage", to: "private var dashboardReach")
                .contains("AccessKeysSettingsView("),
             "the page is the shared AccessKeysSettingsView")

    let web = uiSection(directory, from: "private var webDashboardSection", to: "private static let accessLogPageSize")
    uiExpect(web.contains("DashboardKeysRow(") && web.contains("openAccessKeys(from: .webDashboard)"),
             "the Web dashboard page's Keys row opens Access keys")
    let sharing = uiSection(directory, from: "private var sharingSection", to: "private func sharingAddress(")
    uiExpect(sharing.contains("OtherMacAcceptedKeysRow(") && sharing.contains("openAccessKeys(from: .shareThisMac)"),
             "the Share this Mac page's Keys this Mac accepts row opens Access keys")
    uiExpect(directory.contains("SettingsBackRow(title: back?.title ?? \"Connections\")")
                && directory.contains("selectedPage = back"),
             "the page's back row returns to the page it was opened from")
    // Whole-row hit targets: both key rows are the shared navigation row.
    uiExpect(uiSection(uiRows, from: "struct DashboardKeysRow", to: "struct OtherMacAcceptedKeysRow")
                .contains("SettingsNavigationRow(")
             && uiSection(uiRows, from: "struct OtherMacAcceptedKeysRow", to: "struct OtherMacOutboundKeyRow")
                .contains("SettingsNavigationRow("),
             "the Keys rows are whole-row navigation rows")
}

private func testAccessKeysPageActionsGoToTheKeyListOwner() {
    let wiring = uiSection(uiDirectory, from: "private var accessKeysPage", to: "private var dashboardReach")
    for call in ["services.createAccessKey(name: name, scopes: scopes, expiresAt: expiresAt)",
                 "services.revokeAccessKey(name: name)",
                 "services.renameAccessKey(from: old, to: new)",
                 "services.setRequireKeyOnThisMac(on)",
                 "requireKeyOnThisMac: services.requireKeyOnThisMac",
                 "recoveryNote: services.accessKeyRecoveryNote"] {
        uiExpect(wiring.contains(call), "Access keys is wired to \(call)")
    }
    let listing = uiSection(uiDirectory, from: "private var accessKeyListing", to: "private var accessKeysPage")
    uiExpect(listing.contains("_ = services.accessKeysRevision") && listing.contains("services.accessKeySummaries")
                && uiDirectory.contains("var accessKeySummaries: [AccessKeySummary] { accessKeyList() }")
                && uiDirectory.contains("var accessKeyRecoveryNote: String? { accessKeys.recoveryNote }"),
             "the list re-reads on every key change (UI or CLI) and never includes revoked keys")

    let page = uiPage
    uiExpect(page.contains("try actions.revoke(name)") && page.contains("try actions.rename(old, new)")
                && page.contains("created = try create(trimmedName, scopes.sorted(), expiresAt)"),
             "the page's revoke, rename and create call the actions")
    uiExpect(page.contains(".alert(VisualizerLocalization.format(\"Revoke \\\"%@\\\"?\", VisualizerLocalization.argument(revoking ?? \"\"))")
                && page.contains("Button(\"Revoke\", role: .destructive)"),
             "revoking asks first, naming the key")
    uiExpect(page.contains(".alert(VisualizerLocalization.format(\"Rename \\\"%@\\\"\", VisualizerLocalization.argument(renaming ?? \"\"))")
                && page.contains("TextField(\"New name\", text: $renameDraft)"),
             "renaming prompts for the new name")
    uiExpect(page.contains("AccessKeyStore.isValidName(trimmedName)")
                && page.contains("AccessKeyError.invalidName(trimmedName).message")
                && page.contains("AccessKeyError.nameTaken(trimmedName).message"),
             "the name is checked as it is typed, with the key list's own rule and words")
    uiExpect(page.contains("AccessKeyExpiry.parse(expiryToken, now: Date())"),
             "the expiry menu goes through the CLI's expiry parser")
    uiExpect(page.contains("(error as? AccessKeyError)?.message"), "failures show the key list's plain message")
}

private func testNewKeySecretLivesOnlyInTheCreateSheet() {
    let page = uiPage
    let sheet = uiSection(page, from: "struct AccessKeysCreateSheet")
    uiExpect(sheet.contains("@State private var created: AccessKeysCreatedSecret?"),
             "the secret is held in the create sheet's view state")
    let onDisappear = uiSection(sheet, from: ".onDisappear {", to: "}")
    uiExpect(onDisappear.contains("created = nil"), "closing the sheet in any way drops the secret")
    let done = uiSection(sheet, from: "Button(\"Done\")", to: "private func copy(")
    uiExpect(done.contains("created = nil") && done.contains("close()"), "Done drops the secret and closes")
    uiExpect(sheet.contains("Text(key.secret)") && sheet.contains(".textSelection(.enabled)")
                && sheet.contains("design: .monospaced"),
             "the secret is shown once, selectable and monospaced")
    uiExpect(sheet.contains("it will not be shown again"), "with a plain warning")
    uiExpect(sheet.contains("Button(\"Generate\", action: createKey)"), "the create sheet offers Generate")
    uiExpect(sheet.contains("org.nspasteboard.ConcealedType"), "Copy marks the clipboard entry concealed")
    uiExpect(sheet.contains("if let reach = key.reach") && sheet.contains("reach.urls")
                && sheet.contains("reach.reasons"),
             "a dashboard key shows where to open it on the phone, or why it can't be reached yet")

    // No other place keeps or prints it.
    let pageOutsideSheet = uiSection(page, from: "struct AccessKeysSettingsView", to: "struct AccessKeysCreateSheet")
    uiExpect(!pageOutsideSheet.contains(".secret") && !pageOutsideSheet.contains("@State private var created"),
             "the page itself never touches a secret")
    let directory = uiDirectory
    uiExpect(!directory.contains(".secret") && !directory.contains("AccessKeySecret"),
             "Settings passes the created key straight to the sheet and keeps no secret")
    for (name, text) in [("AccessKeysSettingsView", page), ("ConnectionKeyRows", uiRows)] {
        for leak in ["UserDefaults", "@AppStorage", "print(", "NSLog(", "Logger(", "os_log", "write(to:", "FileManager"] {
            uiExpect(!text.contains(leak), "\(name) never stores or logs anything (\(leak))")
        }
    }
}

private func testRequireKeySwitchIsWiredAndHonest() {
    let page = uiPage
    uiExpect(page.contains("title: \"Require a key from this Mac too\"")
                && page.contains("actions.setRequireKeyOnThisMac($0)")
                && page.contains("Binding(get: { requireKeyOnThisMac }"),
             "the switch reads the owner's state and sets it through the owner")
    uiExpect(page.contains("or a wall against software running as you") && page.contains("not Other machines pairing"),
             "the page says honestly what the switch does not do")
    uiExpect(page.contains("AccessKeysWording.uncoveredScopes(keys, now: now)"),
             "with the switch on, the page names any listener no active key covers")
    uiExpect(uiDirectory.contains("setRequireKeyOnThisMac: { on in _ = services.setRequireKeyOnThisMac(on) }"),
             "Settings wires the switch to setRequireKeyOnThisMac")
    uiExpect(ListenerAccess.requireKeyOnThisMacDefaultsKey == "accessKeyRequiredOnThisMac",
             "the switch is the documented setting")
}

private func testNoViewReadsTheKeychainOrOpensItsOwnKeyList() {
    let folder = uiRepositoryRoot.appendingPathComponent(uiViews)
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".swift") }
    uiExpect(files.contains("AccessKeysSettingsView.swift") && files.contains("ConnectionKeyRows.swift"),
             "the views folder holds the new files")
    for file in files {
        let text = uiSource(uiViews + file)
        for api in ["SecItem", "kSecClass", "kSecReturnData", "kSecAttrAccount", "LoginKeychainSecretItem",
                    "CachedSecretStore", "AccessKeyStore(directory"] {
            uiExpect(!text.contains(api), "\(file) never reaches the Keychain or a key list itself (\(api))")
        }
    }
    for (name, text) in [("AccessKeysSettingsView", uiPage), ("ConnectionKeyRows", uiRows)] {
        uiExpect(!text.contains("DisclosureGroup("), "\(name) uses the whole-row disclosure, not DisclosureGroup")
    }
}

private func testOldAccessTokenUIIsGone() {
    let directory = uiDirectory
    for gone in ["title: \"Access token\"", "\"Shared access token\"", "dashboardTokenDraft", "saveDashboardToken",
                 "removeDashboardToken", "dashboardTokenStored", "dashboardTokenError", "peerTokenDraft",
                 "Button(\"Save token\")", "None (this Mac only)"] {
        uiExpect(!directory.contains(gone), "the single-token UI is gone (\(gone))")
    }
    let outbound = uiSection(uiRows, from: "struct OtherMacOutboundKeyRow", to: "struct AccessLogEventRow")
    uiExpect(outbound.contains("title: \"Key created on that machine\"") && outbound.contains("SecureField(")
                && outbound.contains("draft = \"\"") && !outbound.contains("Text(draft"),
             "the key from the other Mac is typed into a secure field, cleared after Save and never shown")
    uiExpect(outbound.contains("Create an Other machines key on the machine you want to view")
                && outbound.contains("not a key created on this Mac"), "the outbound key's creation direction is stated")
    let machine = uiSection(uiDirectory, from: "private var firstMachineSection", to: "// MARK: Share this Mac")
    uiExpect(machine.contains("OtherMacOutboundKeyRow(") && machine.contains("services.savePeerToken($0)")
                && machine.contains("services.removePeerToken()") && uiDirectory.contains("ConnectionKeyNotes.pairing"),
             "the machine's page saves and removes the outbound key; the guide explains pairing")
}

private func testKeyRowsSayEverythingInPlainWords() {
    let row = uiSection(uiPage, from: "struct AccessKeysSettingsRow", to: "struct AccessKeysBadge")
    for piece in ["Text(key.name)", "AccessKeysWording.scopes(key.scopes)", "AccessKeysWording.created(key)",
                  "AccessKeysWording.expiry(key, now: now)", "AccessKeysWording.lastUse(key, now: now)",
                  "key.origin == .legacy", "text: \"Legacy\"", "text: \"Expired\"",
                  "Button(\"Rename…\", action: rename)", "Button(\"Revoke…\", action: revoke)"] {
        uiExpect(row.contains(piece), "a key row shows \(piece)")
    }
    uiExpect(uiPage.contains("ServerAccessLogPresentation.networkName(kind)")
                && uiPage.contains("ServerAccessLogPresentation.relativeTime(used, now: now)"),
             "last use reads like the access log (\"2 min ago · Tailscale\")")
    uiExpect(AccessKeyScope.dashboard.title == "Web dashboard" && AccessKeyScope.peer.title == "Other machines"
                && AccessKeyScope.allCases == [.dashboard, .peer],
             "scopes read in plain words")
    uiExpect(ServerAccessLogPresentation.networkName("loopback") == "This Mac"
                && ServerAccessLogPresentation.networkName("lan") == "Local network"
                && ServerAccessLogPresentation.networkName("tailscale") == "Tailscale",
             "networks read in plain words")

    // The expiry menu offers exactly Never / 30 days / 90 days / 1 year, as
    // the CLI's own spellings, and each parses to what it says.
    uiExpect(uiPage.contains("(\"Never\", \"never\"), (\"30 days\", \"30d\"), (\"90 days\", \"90d\"), (\"1 year\", \"365d\")"),
             "the expiry choices are Never, 30 days, 90 days and 1 year")
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    if case .success(let never) = AccessKeyExpiry.parse("never", now: now) {
        uiExpect(never == nil, "Never means no expiry")
    } else {
        uiExpect(false, "never parses")
    }
    for (token, days) in [("30d", 30.0), ("90d", 90.0), ("365d", 365.0)] {
        if case .success(let date?) = AccessKeyExpiry.parse(token, now: now) {
            uiExpect(date.timeIntervalSince(now) == days * 86_400, "\(token) expires \(Int(days)) days later")
        } else {
            uiExpect(false, "\(token) parses")
        }
    }
}

private func testClosedNetworksSayWhyFromTheListener() {
    let web = uiSection(uiDirectory, from: "private var webDashboardSection", to: "private static let accessLogPageSize")
    uiExpect(web.contains("services.dashboardNetworkStatus(.lan), services.dashboardNetworkStatus(.tailscale)")
                && web.contains("ConnectionKeyNotes.closedNetworks(")
                && web.contains("noKeyHint: ConnectionKeyNotes.dashboardNoKeyHint"),
             "the Web dashboard page explains each closed network with the listener's own reason")
    uiExpect(web.contains("closedNotes.isEmpty"), "a specific reason replaces the generic no-address line")
    let sharing = uiSection(uiDirectory, from: "private var sharingSection", to: "private func sharingAddress(")
    uiExpect(sharing.contains("services.peerNetworkStatus(.lan), services.peerNetworkStatus(.tailscale)")
                && sharing.contains("noKeyHint: ConnectionKeyNotes.otherMacNoKeyHint"),
             "so does the Share this Mac page")
    let notes = uiSection(uiRows, from: "enum ConnectionKeyNotes", to: "struct DashboardKeysRow")
    uiExpect(notes.contains("reason.message") && notes.contains("reason != .switchOff"),
             "a switched-off network adds no note; the others use the listener's words")
    uiExpect(ListenerClosedReason.noKey.message == "Create a key first.",
             "the no-key reason reads \"Create a key first.\"")
    uiExpect(uiSection(uiRows, from: "struct DashboardKeysRow", to: "struct OtherMacAcceptedKeysRow")
                .contains("ConnectionKeyNotes.manageStatus(count: count, noun: \"dashboard key\", waiting: networkWanted)")
             && notes.contains("\"%@ dashboard keys · Manage…\"") && notes.contains("VisualizerLocalization.format(format,"),
             "the Keys row reads \"N dashboard keys · Manage…\"")
    uiExpect(uiPage.contains("guard dashboardRunning else") && uiPage.contains("reason.message"),
             "the create sheet says why the dashboard is not reachable yet")
}

private func testAccessLogRowsNameTheKeyAndColourRefusals() {
    let row = uiSection(uiRows, from: "struct AccessLogEventRow")
    uiExpect(row.contains("ServerAccessLogPresentation.headline(event)")
                && row.contains("Self.isRefusal(event) ? Color.orange : Color.primary"),
             "an access log row names the key or the refusal reason, refusals in orange")
    uiExpect(row.contains("!outcome.isGranted") && row.contains("event.status >= 400"),
             "a refused key is orange even when the answer was a redirect to /login")
    let access = uiSection(uiDirectory, from: "private var accessLogSection", to: "private var blobWorldSection")
    uiExpect(access.contains("AccessLogEventRow(event: event, now: now)"), "the access log uses that row")

    // The words come from Core: a sign-in redirect for want of a key is a refusal.
    let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("visualizer-agentcli-uilog-\(UUID().uuidString)", isDirectory: true)
    let log = ServerAccessLog(url: folder.appendingPathComponent("events.json"))
    // `clear()` cancels the log's delayed write, so nothing recreates the
    // folder after it is removed.
    defer {
        log.clear()
        try? FileManager.default.removeItem(at: folder)
    }
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    log.record(listener: "dashboard", client: "100.64.0.99", route: "page", status: 303, auth: .missing, now: now)
    log.record(listener: "peer", client: "192.168.1.20", route: "state_or_report", status: 403,
               key: "old-laptop", auth: .revoked, now: now)
    log.record(listener: "dashboard", client: "100.64.0.42", route: "state_or_report", status: 200,
               key: "phone", auth: .session, now: now)
    let events = log.recent()
    uiExpect(events.count == 3, "three events were logged")
    let verdicts = events.map(ServerAccessLogPresentation.verdict)
    uiExpect(verdicts.contains("Refused · no key") && verdicts.contains("Refused · revoked key (old-laptop)")
                && verdicts.contains("Allowed · phone"),
             "rows read \"Refused · no key\", \"Refused · revoked key (old-laptop)\", \"Allowed · phone\" (\(verdicts))")
    uiExpect(events.filter { $0.outcome.map { !$0.isGranted } ?? false }.count == 2,
             "the redirect and the revoked key are refusals; the phone is not")
}

private func testAccessKeysVisualHarnessRendersBeforeAndAfter() {
    let script = uiSource("scripts/test_access_keys_visual.sh")
    let harness = uiSource("Tests/AccessKeysVisualHarness/main.swift")
    let before = uiSource("Tests/AccessKeysVisualHarness/BeforeAccessTokenViews.swift")
    uiExpect(!script.isEmpty && !harness.isEmpty && !before.isEmpty, "the visual harness exists")
    let attributes = try? FileManager.default.attributesOfItem(
        atPath: uiRepositoryRoot.appendingPathComponent("scripts/test_access_keys_visual.sh").path)
    let mode = (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0
    uiExpect(mode & 0o100 != 0, "the visual script is executable")
    for file in ["VisualizerTheme.swift", "SettingsStyle.swift", "AccessKeysSettingsView.swift", "ConnectionKeyRows.swift",
                 "Tests/AccessKeysVisualHarness/main.swift", "Tests/AccessKeysVisualHarness/BeforeAccessTokenViews.swift"] {
        uiExpect(script.contains(file), "the script compiles \(file)")
    }
    uiExpect(script.contains("-lClaudeVisualizerCore"), "against the built Core library")
    uiExpect(harness.contains("[VisualTheme.standard, .retro]") && harness.contains("\"before-\\(theme.rawValue)-")
                && harness.contains("\"after-\\(theme.rawValue)-"),
             "both themes, before and after")
    uiExpect(harness.contains("pixelsWide: Int(size.width * 2)"), "rendered at 2x")
    uiExpect(harness.contains("visualizer-agentcli-visual-") && harness.contains("removeItem(at: scratch)"),
             "the fixture key list lives in a swept temp folder that is removed")
    uiExpect(harness.contains("AccessKeysSettingsView(") && harness.contains("AccessKeysCreateSheet(")
                && harness.contains("DashboardKeysRow(") && harness.contains("OtherMacOutboundKeyRow(")
                && harness.contains("AccessLogEventRow("),
             "the after shots render the production views")
    uiExpect(before.contains("title: \"Access token\"") && before.contains("title: \"Shared access token\""),
             "the before shots are frozen copies of the old token rows")
}

private func testAccessKeysUIFilesCarryNoPrivateFragments() {
    // Split so this file does not itself spell the release scan's fragment.
    let fragments = ReadOnlyPrivacyRules.forbiddenValueFragments + ["tic" + "-tools"]
    for file in [uiViews + "AccessKeysSettingsView.swift", uiViews + "ConnectionKeyRows.swift",
                 "Tests/AccessKeysVisualHarness/main.swift", "Tests/AccessKeysVisualHarness/BeforeAccessTokenViews.swift",
                 "scripts/test_access_keys_visual.sh"] {
        let text = uiSource(file).lowercased()
        uiExpect(!text.isEmpty, "\(file) is readable")
        for fragment in fragments {
            uiExpect(!text.contains(fragment.lowercased()), "\(file) carries no private fragment")
        }
    }
}

// MARK: - Wave 3 fixes

/// U2: the shown-once key cannot be closed by Return pressed twice (or held)
/// right after Create. Return copies instead; Done takes a click.
private func testShownOnceKeyCannotBeDismissedByReturn() {
    let created = uiSection(uiPage, from: "private func createdStep(", to: "private func copy(")
    let done = uiSection(created, from: "Button(\"Done\")")
    uiExpect(!done.isEmpty && !done.contains(".keyboardShortcut"), "Done has no keyboard shortcut")
    let copy = uiSection(created, from: "Button(copied ? \"Copied\" : \"Copy\")", to: ".padding(.vertical, 10)")
    uiExpect(copy.contains(".keyboardShortcut(.defaultAction)"), "Return copies the key")
    uiExpect(uiSection(uiPage, from: "private var formStep", to: "private func scopeRow(")
                .contains("Button(\"Generate\", action: createKey)\n                    .keyboardShortcut(.defaultAction)"),
             "Create stays the form's default action")
}

/// U3: removing the key from the other Mac asks first, like Revoke.
private func testRemovingTheKeyFromTheOtherMacAsksFirst() {
    let row = uiSection(uiRows, from: "struct OtherMacOutboundKeyRow", to: "struct AccessLogEventRow")
    uiExpect(row.contains("Button(\"Remove key…\") { confirmRemove = true }") && !row.contains("Button(\"Remove key\", action: remove)"),
             "the button only asks; it removes nothing itself")
    uiExpect(row.contains(".alert(\"Remove the key from the other machine?\", isPresented: $confirmRemove)")
                && row.contains("Button(\"Remove key\", role: .destructive) { remove() }")
                && row.contains("Button(\"Cancel\", role: .cancel) {}"),
             "the question removes the key only on its destructive button")
    uiExpect(row.contains("static let removeWarning = \"This Mac stops reading that machine until you paste a new key.\"")
                && row.contains("Text(Self.removeWarning)"),
             "and says what removing it does")
    uiExpect(row.components(separatedBy: "remove()").count - 1 == 1, "remove is called from the confirmation only")
}

/// U4: VoiceOver reads the new key, not only its label.
private func testVoiceOverReadsTheNewKey() {
    let created = uiSection(uiPage, from: "private func createdStep(", to: "private func copy(")
    let label = created.range(of: ".accessibilityLabel(\"New key\")")
    let value = created.range(of: ".accessibilityValue(key.secret)")
    uiExpect(label != nil && value != nil && label!.upperBound < value!.lowerBound
                && created[label!.upperBound..<value!.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
             "the key keeps its label and VoiceOver reads its value")
}

/// U5: off, couldn't start and still starting are three different answers.
private func testDashboardReachTellsOffFromFailedFromStarting() {
    let make = uiSection(uiPage, from: "static func make(", to: "var reasons: [String] = []")
    uiExpect(make.contains("dashboardEnabled: Bool, dashboardRunning: Bool, dashboardFailure: String?"),
             "the reach takes the switch, the running state and the failure separately")
    let off = make.range(of: "guard dashboardEnabled else")
    let running = make.range(of: "guard dashboardRunning else")
    uiExpect(off != nil && running != nil && off!.lowerBound < running!.lowerBound, "off is decided first")
    uiExpect(make.contains("\"The web dashboard is off. Turn it on")
                && make.contains("format(\"The web dashboard is on but couldn't start (%@). See Connections › Web dashboard.\", VisualizerLocalization.argument(detail))")
                && make.contains("\"The web dashboard is still starting."),
             "each state has its own words")
    let wiring = uiSection(uiDirectory, from: "private var dashboardReach", to: "private var agentAccessStatus")
    uiExpect(wiring.contains("dashboardEnabled: services.dashboardEnabled")
                && wiring.contains("dashboardRunning: services.dashboardReachable")
                && wiring.contains("dashboardFailure: services.dashboardFailure")
                && !wiring.contains("services.dashboardEnabled && services.dashboardReachable"),
             "Settings passes the switch and the failure, not one combined flag")
}

/// U6: the create sheet and the Legacy badge use the switches' own names.
private func testKeyWordsUseTheSwitchesNames() {
    let message = "Choose at least one of \(AccessKeyScope.dashboard.title) or \(AccessKeyScope.peer.title)."
    uiExpect(uiPage.contains("static let noScopesMessage = \"\(message)\""),
             "no scope chosen is said with the switches' names (\(message)), not the CLI's")
    uiExpect(uiPage.contains("if scopes.isEmpty { SettingsNote(AccessKeysWording.noScopesMessage, tint: .orange) }")
                && !uiPage.contains("AccessKeyError.noScopes.message"),
             "the create sheet shows that message")
    uiExpect(uiPage.contains("if let error = error as? AccessKeyError, error == .noScopes { return noScopesMessage }"),
             "the key list's own no-scope error is reworded the same way")
    uiExpect(uiPage.contains(".help(AccessKeysWording.legacyHelp(key))")
                && uiPage.contains("\"Imported once from the old dashboard token an older Visualizer used.\"")
                && uiPage.contains("\"Imported once from the old shared token an older Visualizer used.\"")
                && uiPage.contains("key.scopes.contains(.dashboard)"),
             "the Legacy badge says which old token each key came from")
}

/// U7: key counts refresh when a key expires, not only when one is created
/// or revoked.
private func testKeyCountsRefreshWhenAKeyExpires() {
    let services = uiSource("visualizer/visualizer/ClaudeVisualizer/Services/ExternalServices.swift")
    uiExpect(uiSection(services, from: "DashboardLocalHTTPServer(onAddressesChanged:", to: "keyStore: accessKeys")
                .contains("self?.accessKeysRevision &+= 1")
             && uiSection(services, from: "usageFactsPath: UsageHistoryPublisher.peerUsageFileURL,", to: "peerServingFailure = nil")
                .contains("self?.accessKeysRevision &+= 1"),
             "a rebind of either listener (how a last key's expiry shows) refreshes the counts")
    let expiry = uiSection(services, from: "private func scheduleKeyExpiryRefresh(", to: "/// Why the dashboard's")
    uiExpect(expiry.contains("accessKeys.list().compactMap(\\.expiresAt).filter({ $0 > now }).min()")
                && expiry.contains("self.accessKeysRevision &+= 1") && expiry.contains("self.scheduleKeyExpiryRefresh()")
                && expiry.contains("keyExpiryTimer?.cancel()") && expiry.contains("timer.resume()"),
             "a one-shot timer refreshes the counts just after the next expiry, then re-arms")
    // R11: the timer counts wall-clock time, so a Mac asleep past the expiry
    // refreshes as it wakes; a run-loop Timer stops counting during sleep.
    uiExpect(services.contains("@ObservationIgnored private var keyExpiryTimer: DispatchSourceTimer?")
                && expiry.contains("DispatchSource.makeTimerSource(queue: .main)")
                && expiry.contains("timer.schedule(wallDeadline: .now() + max(0, next.addingTimeInterval(1).timeIntervalSince(now)))")
                && !expiry.contains("Timer(fire:") && !expiry.contains("RunLoop.main.add(") && !expiry.contains("deadline: .now()"),
             "the key-expiry timer is a wall-clock dispatch timer, so it survives sleep")
    uiExpect(uiSection(services, from: "private func accessKeysChanged()", to: "@ObservationIgnored private var keyExpiryTimer")
                .contains("scheduleKeyExpiryRefresh()")
             && uiSection(services, from: "accessKeysObserver = accessKeys.addObserver", to: "reconcileDashboard()")
                .contains("scheduleKeyExpiryRefresh()"),
             "it is armed at launch and after every key change")
}
