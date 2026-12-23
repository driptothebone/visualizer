"""Focused headless state tests. No app, preferences, listeners or key store.

Compile the production create-sheet stored properties/initializer and context
policy as a SwiftUI state fixture. This is NOT a full app/UI typecheck or render.

Run with the other script tests, each module on its own (#224):
`python3 -B -m unittest scripts.tests.test_connections_clarity`. It needs
`swiftc` on PATH (macOS: Xcode's; Linux: a Swift toolchain). Without SwiftUI
(Linux) the sheet fixture compiles against a stand-in `@State` that keeps its
initial value, which is all the fixture reads.
"""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
VIEWS = ROOT / "visualizer/visualizer/ClaudeVisualizer/Views"
SERVICES = ROOT / "visualizer/visualizer/ClaudeVisualizer/Services"
CORE = ROOT / "Sources/ClaudeVisualizerCore"

# Linux corelibs Foundation has no `String(localized:bundle:)`; the app's own
# lines are copied verbatim, so the fixture gets a stand-in there only.
LOCALIZED_SHIM = """
#if !canImport(Darwin)
extension String {
    init(localized key: String, bundle: Bundle) { self = key }
}
#endif
"""

# SwiftUI's `@State` keeps the value it was initialised with until a view
# body changes it; the fixture only reads that value.
STATE_SHIM = """
#if canImport(SwiftUI)
import SwiftUI
#else
@propertyWrapper struct State<Value> {
    private final class Box { var value: Value; init(_ value: Value) { self.value = value } }
    private let box: Box
    init(wrappedValue: Value) { box = Box(wrappedValue) }
    init(initialValue: Value) { box = Box(initialValue) }
    var wrappedValue: Value { get { box.value } nonmutating set { box.value = newValue } }
}
#endif
"""


def declaration(source, start):
    begin = source.index(start)
    brace = source.index("{", begin)
    depth = 1
    end = brace + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[begin:end]


def compile_and_run(test, program, prefix):
    with tempfile.TemporaryDirectory(prefix=prefix, dir=os.environ.get("TMPDIR")) as folder:
        path = Path(folder)
        (path / "fixture.swift").write_text(program)
        compile_result = subprocess.run(["swiftc", "-module-cache-path", str(path / "modules"), str(path / "fixture.swift"),
                                         "-o", str(path / "fixture")], capture_output=True, text=True)
        test.assertEqual(compile_result.returncode, 0, compile_result.stderr)
        result = subprocess.run([str(path / "fixture")], capture_output=True, text=True)
        test.assertEqual(result.returncode, 0, result.stderr)
        print(result.stdout.strip())


class ConnectionsClarityTests(unittest.TestCase):
    def test_self_hosted_labels_are_not_connection_setup(self):
        # Since the self-hosted page (d001b91) the Connections row is
        # "Self-hosted": local names and prices, never a server connection.
        source = (VIEWS / "ConnectionsSettingsView.swift").read_text()
        self.assertIn('case .selfHostedNames: String(localized: "Self-hosted"', source)
        self.assertIn("SelfHostedNamesSettingsView(loadsLedger:", source)
        names = (VIEWS / "SelfHostedNamesSettingsView.swift").read_text()
        self.assertIn("These settings do not connect to or configure a server.", names)
        self.assertIn("Names and prices are local to this Mac.", names)
        self.assertNotIn("URLSession", names, "the self-hosted page never dials a server")

    def test_directional_ui_wiring_and_collapsed_routine_details(self):
        source = (VIEWS / "ConnectionsSettingsView.swift").read_text()
        # #138 wording, #209 layout: each machine one row with its own page,
        # "Share this Mac" one page, routine details in the collapsed guide.
        listing = declaration(source, "private var connectionList:")
        for title in ["Other machines", "Add machine", "Guided setup", "Connection details", "Older-version compatibility"]:
            self.assertIn('"' + title + '"', listing)
        machine = declaration(source, "private var firstMachineSection:")
        for title in ["Receiving", "LAN IP", "Tailscale IP", "Not entered", "Edit addresses…"]:
            self.assertIn('"' + title + '"', machine)
        self.assertIn("PeerReadWarning(client: peer)", machine)
        sharing = declaration(source, "private var sharingSection:")
        for title in ["Allow LAN", "Allow Tailscale", "Key for a machine that views this Mac"]:
            self.assertIn('"' + title + '"', sharing)
        self.assertIn("keyCreationContext = .otherMac", sharing)
        dashboard = declaration(source, "private var webDashboardSection:")
        self.assertIn("keyCreationContext = .webDashboard", dashboard)
        self.assertIn("ConnectionKeyNotes.sharingStatus", source)
        additional = (VIEWS / "AdditionalMachinesSettings.swift").read_text()
        self.assertIn("PeerReadWarning(client: client)", additional)
        # #205: both kinds of machine page show the same usage-sync group, and
        # only a problem adds a note (the group already says when it synced).
        for page, client in [(machine, "peer"), (additional, "client")]:
            self.assertIn(f"PeerUsageSyncGroup(client: {client})", page)
            self.assertIn(f"{client}.usageSync?.problemText", page)
            self.assertIn(f"PeerPathRules.noResponseText(paths: {client}.paths)", page)
            self.assertNotIn("usage.statusText", page)
        for text in [source, additional]:
            self.assertNotRegex(text, r"lastError \?\? \w+\.", "an error's help never falls back to a raw address")
        self.assertIn("services.peerNetworkStatus(network).addresses", source)
        self.assertIn("creationContext: accessKeysReturn == .shareThisMac ? .otherMac", source)
        self.assertIn("Key capabilities (advanced)", (VIEWS / "AccessKeysSettingsView.swift").read_text())

    def test_address_saves_refuse_a_machine_already_listed(self):
        # #222: every way to save a machine's addresses (both Settings
        # prompts, `peer address`, `settings set`) goes through the one
        # check, and both Settings rows show its note.
        views = {name: (VIEWS / name).read_text()
                 for name in ["ConnectionsSettingsView.swift", "AdditionalMachinesSettings.swift"]}
        for name, text in views.items():
            with self.subTest(view=name):
                self.assertIn("peers.saveAddresses(connectionID:", text)
                self.assertIn("AddressCheckNote(check: peers.addressChecks[", text)
                self.assertIsNone(re.search(r"\.set(LAN)?Address\(", text), "a view never saves an address directly")
        control = "".join(path.read_text() for path in sorted(SERVICES.glob("AppControl*.swift")))
        # Only `applySetting`, which `settings set` reaches for these two ids
        # after `firstMachineAddress` routed them through the check; what is
        # left is `settings reset`, which can only clear an address.
        direct = [line.strip() for line in re.findall(r".*\.set(?:LAN)?Address\(.*", control)]
        self.assertEqual(direct, ['case "network.other-mac.lan-address": peer.setLANAddress(text)',
                                  'case "network.other-mac.tailscale-address": peer.setAddress(text)'])
        settings = (SERVICES / "AppControlSettings.swift").read_text()
        set_setting = declaration(settings, "func setSetting(")
        self.assertLess(set_setting.index("Self.firstMachineAddress(id, value)"), set_setting.index("applySetting("))
        self.assertEqual(control.count("await peers.saveAddresses("), 3, "peer address (both targets) and settings set")
        connections = (SERVICES / "PeerConnections.swift").read_text()
        save = declaration(connections, "func saveAddresses(")
        self.assertNotIn("PeerAddressSave.check(", save)
        gather, verdict = save.index("PeerAddressSave.gather("), save.index("PeerAddressSave.verdict(")
        # PR #226 round 1: the verdict reads the list again after every
        # network answer, in the step that decides `machine_changed` and
        # applies the save.
        self.assertLess(gather, save.index("return .superseded"))
        self.assertLess(save.index("return .superseded"), verdict)
        self.assertIn("listedMachines())", save[verdict:verdict + 120])
        self.assertLess(verdict, save.index("client.setLANAddress("), "nothing is saved before the check answers")
        self.assertNotIn("await", save[save.index("return .superseded"):], "no await between the verdict and the save")

    def test_sharing_ready_means_open_listener_not_remote_display(self):
        source = (VIEWS / "ConnectionKeyRows.swift").read_text()
        self.assertIn("static func sharingStatus(", source)
        method = declaration(source, "static func sharingStatus(")
        listener = (CORE / "ListenerAccess.swift").read_text()
        reason = declaration(listener, "public enum ListenerClosedReason:")
        status = declaration(listener, "public struct ListenerNetworkStatus:")
        # Input-only fixture network classification; no socket or bind is used.
        program = "import Foundation\n" + LOCALIZED_SHIM + """
enum VisualizerLocalization {
    static let bundle = Bundle.main
    static func text(_ value: String) -> String { value }
}
public enum DashboardNetworkScope: Equatable, Sendable {
    case lan, tailscale, loopback
    static func classify(_ value: String) -> Self? { nil }
}
struct SettingsStatus {
    enum Tone { case good, warning, off }
    let text: String
    let tone: Tone
    var help: String? = nil
}
""" + reason + "\n" + status + "\nenum ConnectionKeyNotes {\n" + method + "\n}\n" + """
let off = ListenerNetworkStatus(network: .lan, wanted: false, addresses: [], closedReason: .switchOff)
let ready = ListenerNetworkStatus(network: .tailscale, wanted: true, addresses: ["100.64.0.17"], closedReason: nil)
let noKey = ListenerNetworkStatus(network: .lan, wanted: true, addresses: [], closedReason: .noKey)
let blocked = ListenerNetworkStatus(network: .lan, wanted: true, addresses: [], closedReason: .bindFailed)
func result(_ statuses: [ListenerNetworkStatus], active: Bool = true, failure: String? = nil) -> SettingsStatus {
    ConnectionKeyNotes.sharingStatus(statuses, servingActive: active, failure: failure)
}
precondition(result([off]).text == "Off")
precondition(result([ready]).text == "Ready")
precondition(result([ready]).text != "Connected")
precondition(result([noKey]).tone == .warning)
precondition(result([blocked]).tone == .warning)
precondition(result([ready, noKey]).tone == .warning, "Partial sharing needs attention")
precondition(result([ready], active: false).tone == .warning)
precondition(result([ready], failure: "fixture failure").tone == .warning)
print("PASS: sharing readiness; 8 listener cases; no remote-display promise")
"""
        compile_and_run(self, program, "connections-status-")

    def test_context_initializes_real_sheet_state_without_creating_keys(self):
        source = (VIEWS / "AccessKeysSettingsView.swift").read_text()
        # Keep the production properties and initializer byte-for-byte. The
        # rendering body is deliberately excluded from this narrow fixture.
        sheet = source[source.index("struct AccessKeysCreateSheet: View {"):]
        sheet = sheet[:sheet.index("    var body: some View {")]
        sheet = sheet.replace(": View {", "{") + """
    // Fixture-only read of real SwiftUI state; no rendering/interaction.
    var fixtureScopes: Set<AccessKeyScope> { scopes }
}\n"""
        core = (CORE / "AccessKeys.swift").read_text()
        scope = declaration(core, "public enum AccessKeyScope:")
        # The scope's title reads the section name (#138): the fixture takes
        # the real value, not a copy of it.
        naming = (CORE / "PeerMachineNaming.swift").read_text()
        section = re.search(r'public static let sectionTitle = ("[^"]*")', naming)
        if section is None:
            self.fail("PeerMachineNaming.sectionTitle moved")
        context = declaration(source, "enum AccessKeyCreationContext:") if "enum AccessKeyCreationContext:" in source else ""
        program = "import Foundation\n" + STATE_SHIM + scope + "\n" + context + "\n" + """
enum PeerMachineNaming {
    static let sectionTitle = """ + section.group(1) + """
}
struct AccessKeysCreatedSecret {}
""" + sheet + "\n" + """
func scopes(_ sheet: AccessKeysCreateSheet) -> Set<AccessKeyScope> {
    sheet.fixtureScopes
}
var createCalls = 0
let noOp: (String, [AccessKeyScope], Date?) throws -> AccessKeysCreatedSecret = { _, _, _ in
    createCalls += 1
    return AccessKeysCreatedSecret()
}
let generic = AccessKeysCreateSheet(existingNames: [], create: noOp, close: {})
let peer = AccessKeysCreateSheet(existingNames: [], context: .otherMac, create: noOp, close: {})
let dashboard = AccessKeysCreateSheet(existingNames: [], context: .webDashboard, create: noOp, close: {})
precondition(scopes(generic) == [.dashboard], "Generic keys default to dashboard")
precondition(scopes(peer) == [.peer], "Other machines must default ONLY to peer")
precondition(scopes(dashboard) == [.dashboard], "Dashboard must default ONLY to dashboard")
precondition(AccessKeyScope.peer.title == "Other machines", "the peer scope is named for the section")
precondition(createCalls == 0, "Opening a sheet must not create a key")
print("PASS: real sheet state; 3 contexts; zero key creation")
"""
        compile_and_run(self, program, "connections-clarity-")


if __name__ == "__main__":
    unittest.main()
