"""Source wiring contract; runtime privacy/socket tests are separate gates."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PeerNameSharingWiringTests(unittest.TestCase):
    def test_peer_names_require_explicit_off_by_default_policy(self):
        server = (ROOT / 'Sources/ClaudeVisualizerCore/PeerStateHTTPServer.swift').read_text()
        self.assertIn('shareSessionNames: @escaping @Sendable () -> Bool = { false }', server)
        self.assertRegex(
            server,
            r'NetworkStateProjection\.encode\(data,\s*keepDisplayNames:\s*shareSessionNames\(\),'
            r'\s*maximumAge:\s*maximumStateAge\)',
        )

    def test_preference_is_read_through_thread_safe_gate(self):
        services = (ROOT / 'visualizer/visualizer/ClaudeVisualizer/Services/ExternalServices.swift').read_text()
        self.assertIn('private(set) var peerShareSessionNames: Bool', services)
        self.assertIn('shareSessionNames: peerSessionNames.reader', services)
        self.assertIn('func setPeerShareSessionNames(_ on: Bool)', services)
        self.assertIn('self.peerSessionNames = LocalKeyRequirement(shareNames)', services)

    def test_cli_catalog_and_router_expose_same_opt_in_setting(self):
        catalog = (ROOT / 'Sources/ClaudeVisualizerCore/SettingsCatalog.swift').read_text()
        router = (ROOT / 'visualizer/visualizer/ClaudeVisualizer/Services/AppControlSettings.swift').read_text()
        self.assertIn('network("other-mac.share-session-names"', catalog)
        self.assertIn('case "network.other-mac.share-session-names": return .bool(services.peerShareSessionNames)', router)
        self.assertIn('case "network.other-mac.share-session-names": services.setPeerShareSessionNames(on)', router)


if __name__ == '__main__':
    unittest.main()
