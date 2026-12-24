"""Wiring checks complement the executable production-source peer fixture."""
import ast
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / 'visualizer/visualizer/ClaudeVisualizer'
CORE = ROOT / 'Sources/ClaudeVisualizerCore'
RUNNER = ROOT / 'scripts/test_peer_auth_recovery.py'
STUBS = ROOT / 'Tests/PeerAuthRecovery/FixtureDependencies.swift'


def source(path):
    return path.read_text()


# Static model of the runner's swiftc calls (#97): the fixture module is a hand-picked
# list of Core files plus FixtureDependencies.swift stubs, so a Core file that starts
# using another Core type breaks the Mac-only run. Only type names are tracked;
# members added by extensions in other files are not.
_TYPE_DECL = re.compile(r'^(?P<indent>[ \t]*)(?P<mods>(?:(?:@\w+(?:\([^)]*\))?|public|internal|package|private|'
                        r'fileprivate|final|open|indirect|nonisolated)\s+)*)(?:struct|enum|class|actor|protocol|'
                        r'typealias)\s+(?P<name>[A-Za-z_]\w*)', re.M)
_STRING = re.compile(r'#*"""[\s\S]*?"""#*|#*"(?:\\.|[^"\\\n])*"#*')
_COMMENT = re.compile(r'/\*[\s\S]*?\*/|//[^\n]*')
_TYPE_REF = re.compile(r'(?<![.\w])[A-Z]\w*')


def swift_code(path):
    """Swift source without comments and string literals."""
    return _STRING.sub('""', _COMMENT.sub(' ', source(path)))


def declared_types(path, exported_only):
    """Type names a file declares; exported_only keeps top-level, non-private ones."""
    names = set()
    for match in _TYPE_DECL.finditer(swift_code(path)):
        if exported_only and (match['indent'] or re.search(r'\b(?:private|fileprivate)\b', match['mods'])):
            continue
        names.add(match['name'])
    return names


def runner_sources(runner_text):
    """(Core file names compiled into the fixture module, other Swift files the runner compiles)."""
    bases = {'root': ROOT, 'app': APP / 'Services', 'fixture': ROOT / 'Tests/PeerAuthRecovery'}
    module, others = None, set()
    for node in ast.walk(ast.parse(runner_text)):
        if (isinstance(node, (ast.ListComp, ast.GeneratorExp)) and isinstance(node.elt, ast.BinOp)
                and isinstance(node.elt.left, ast.Name) and node.elt.left.id == 'core'
                and isinstance(node.generators[0].iter, ast.List)):
            module = ast.literal_eval(node.generators[0].iter)
        elif (isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div) and isinstance(node.left, ast.Name)
              and node.left.id in bases and isinstance(node.right, ast.Constant)
              and str(node.right.value).endswith('.swift')):
            others.add(bases[node.left.id] / str(node.right.value))
    if module is None:
        raise AssertionError('runner has no `[core / name for name in [...]]` compile list')
    return module, others - {STUBS}


def missing_core_files(module, others):
    """{Core file: uses} for Core types a compiled file needs but the fixture module lacks."""
    owners = {}
    for path in sorted(CORE.glob('*.swift')):
        for name in declared_types(path, exported_only=True):
            owners.setdefault(name, set()).add(path.name)
    module_paths = [CORE / name for name in module] + [STUBS]
    in_module = set().union(*(declared_types(path, exported_only=False) for path in module_paths))
    in_consumers = set().union(set(), *(declared_types(path, exported_only=False) for path in others))
    missing = {}
    for path in module_paths + sorted(others):
        local = in_module if path in module_paths else in_module | in_consumers
        for name in set(_TYPE_REF.findall(swift_code(path))) - local:
            for owner in owners.get(name, ()):
                missing.setdefault(owner, set()).add(f'{name} (used by {path.name})')
    return missing


class PeerAuthRecoveryWiringTests(unittest.TestCase):
    def test_focused_fixture_sources_are_public_and_wired(self):
        from scripts.source_links import read_allowlist, selected
        allowlist = read_allowlist(source(ROOT / 'scripts/release-allowlist.txt'))
        runner = source(ROOT / 'scripts/test_peer_auth_recovery.py')
        for name in ['NetworkReadAuthTests.swift', 'NetworkPolicyTests.swift']:
            path = f'Tests/PeerAuthRecovery/{name}'
            self.assertTrue((ROOT / path).is_file(), path)
            self.assertTrue(selected(path, allowlist), path)
            self.assertIn(name, runner)
        for path in ['scripts/test_peer_auth_recovery.py', 'scripts/tests/test_peer_auth_recovery.py']:
            self.assertTrue(selected(path, allowlist), path)

    def test_fixture_module_compiles_every_core_type_it_uses(self):
        module, others = runner_sources(source(RUNNER))
        for path in [CORE / name for name in module] + sorted(others):
            self.assertTrue(path.is_file(), path)
        self.assertEqual(len(module), len(set(module)), 'duplicate Core file in the fixture list')
        missing = missing_core_files(module, others)
        if missing:
            self.fail('fixture list is stale; add these Core files to scripts/test_peer_auth_recovery.py or stub '
                      'the types in Tests/PeerAuthRecovery/FixtureDependencies.swift:\n' + '\n'.join(
                          f'  {owner}: {", ".join(sorted(uses))}' for owner, uses in sorted(missing.items())))

    def test_fixture_stubs_never_redeclare_a_compiled_core_type(self):
        module, _ = runner_sources(source(RUNNER))
        stubs = declared_types(STUBS, exported_only=True)
        clashes = {name: sorted(stubs & declared_types(CORE / name, exported_only=True)) for name in module}
        self.assertEqual({}, {name: types for name, types in clashes.items() if types},
                         'remove these stubs from Tests/PeerAuthRecovery/FixtureDependencies.swift')

    def test_fixture_session_provider_cases_match_core(self):
        # PeerRules switches over the stub. Check the roster even when the Mac fixture isn't built.
        def provider_cases(path):
            enum = re.search(r'\benum\s+SessionProvider\b[^{]*\{([^{}]*)\}', swift_code(path))
            self.assertIsNotNone(enum, f'Cannot find SessionProvider in {path.name}')
            # Both separate case declarations and comma-separated names are valid.
            cases = set(re.findall(r'(?:\bcase\s+|,\s*)(\w+)', enum[1]))
            self.assertTrue(cases, f'No SessionProvider cases found in {path.name}')
            return cases

        self.assertEqual(provider_cases(CORE / 'SessionPrimitives.swift'), provider_cases(STUBS))

    def test_fixture_import_result_matches_core(self):
        def import_cases(path):
            body = re.search(r'\benum\s+ImportResult\b[^{]*\{([^{}]*)\}', swift_code(path))
            self.assertIsNotNone(body, f'Cannot find ImportResult in {path.name}')
            return re.sub(r'\s+', '', body[1])

        self.assertEqual(import_cases(CORE / 'PeerUsageExchange.swift'), import_cases(STUBS))

    def test_fixture_name_arrival_matches_core(self):
        # #205: PeerUsageSync keeps the receipt's name states.
        def cases(path):
            found = re.search(r'\benum\s+NameArrival\b[^{]*\{\s*case\s+([\w, ]+)', swift_code(path))
            self.assertIsNotNone(found, f'Cannot find NameArrival in {path.name}')
            return [name.strip() for name in found[1].split(',')]

        core, stub = cases(CORE / 'PeerUsageExchange.swift'), cases(STUBS)
        self.assertEqual(core, stub)

    def test_stale_fixture_list_is_reported(self):
        module, others = runner_sources(source(RUNNER))
        for dropped, type_name in [('NousUsageWindow.swift', 'NousUsageWindowObservation'),
                                   ('RateLimitRowVisibility.swift', 'ProviderRateLimitRowSelection'),
                                   ('PeerToolSummary.swift', 'PeerToolSummary')]:
            missing = missing_core_files([name for name in module if name != dropped], others)
            self.assertIn(dropped, missing)
            self.assertTrue(any(use.startswith(type_name + ' ') for use in missing[dropped]), missing[dropped])

    def test_owner_rechecks_on_explicit_credential_changes(self):
        services = source(APP / 'Services/ExternalServices.swift')
        for start, end in [('func retrySavedPeerToken()', '/// Saves the key'),
                           ('func savePeerToken(', '/// Removes the key'),
                           ('func removePeerToken()', 'func setPeerLAN(')]:
            section = services.split(start, 1)[1].split(end, 1)[0]
            self.assertIn('refreshPeerToken()', section)
            self.assertIn('onPeerCredentialChange?()', section)
        app = source(APP / 'App.swift')
        self.assertIn('peer.credentialProblemProvider =', app)
        self.assertIn('peer?.credentialsDidChange()', app)
        self.assertIn('wirePeerRateLimits()', app.split('init() {', 1)[1])

    def test_polling_never_retries_keychain(self):
        client = source(APP / 'Services/PeerStateClient.swift')
        for forbidden in ['retrySavedPeerToken', 'refreshPeerToken', '.secret()', 'LoginKeychainSecretItem', 'CachedSecretStore']:
            self.assertNotIn(forbidden, client)
        # #139: read once per round (every path gets the same key), sent only when non-empty.
        self.assertIn('let token = tokenProvider()', client)
        self.assertIn('if let token, !token.isEmpty', client)

    def test_ui_refusal_and_approval_do_not_claim_unreachable(self):
        ui = source(APP / 'Views/ConnectionsSettingsView.swift')
        self.assertIn('services.retrySavedPeerToken()', ui)
        self.assertIn('!peer.authenticationRefused', ui)
        self.assertIn('peer.credentialProblem == nil', ui)
        status = ui.split('private var peerStatus:', 1)[1]
        self.assertLess(status.index('peer.credentialProblem'), status.index('switch peer.freshness'))
        self.assertLess(status.index('peer.authenticationRefused'), status.index('switch peer.freshness'))

    def test_cli_status_is_memory_only_and_additive(self):
        listing = source(APP / 'Services/AppControlParity.swift').split('private func machineRow(', 1)[1].split('func machineRows(', 1)[0]
        self.assertIn('client.enabled ? client.dashboardSnapshot.status : nil', listing)
        self.assertNotIn('client.freshness.rawValue', listing)
        router = source(APP / 'Services/AppControlRouter.swift').split('private func peerStatus()', 1)[1].split('private func accessLog(', 1)[0]
        self.assertIn('peer.dashboardSnapshot.status', router)
        self.assertIn('outboundKeyReadStatus: services.peerTokenReadStatus.rawValue', router)
        self.assertIn('outboundKeyProblem: services.peerTokenError', router)
        self.assertNotIn('refreshPeerToken', router)
        result = source(ROOT / 'Sources/ClaudeVisualizerCore/VisualizerCLIResults.swift')
        for field in ['outboundKeyReadStatus', 'outboundKeyProblem']:
            self.assertIn(f'{field} = f.optionalString("{field}")', result)
            self.assertIn(f'"{field}": orNull({field})', result)

    def test_dashboard_does_not_rename_authentication_as_unreachable(self):
        transport = source(ROOT / 'Sources/ClaudeVisualizerCore/DashboardLocalHTTP.swift')
        allowed = transport.split('let peerStatus = [', 1)[1].split('].contains(peer.status)', 1)[0]
        for status in ['auth_refused', 'missing_key', 'key_approval_needed', 'key_unavailable']:
            self.assertIn(f'"{status}"', allowed)

    def test_keychain_keeps_noninteractive_backend(self):
        backend = source(APP / 'Services/LoginKeychainSecretItem.swift')
        self.assertIn('typealias StoreError = SecretStoreError', backend)
        self.assertIn('SecKeychainSetUserInteractionAllowed(false)', backend)
        self.assertIn('kSecUseAuthenticationUIFail', backend)
        self.assertNotIn('kSecUseAuthenticationUIAllow', backend)

    def test_usage_import_rechecks_authorization_context(self):
        usage = source(APP / 'Services/PeerUsageSync.swift')
        guard = usage.split('let outcome = await Self.fetch', 1)[1].split('await self.finish', 1)[0]
        for required in ['peer.enabled', 'peer.freshness == .live', 'peer.activeAddress == address', 'peer.authorizationGeneration == generation']:
            self.assertIn(required, guard)

    def test_network_migration_frozen_before_new_exposure(self):
        services = source(APP / 'Services/ExternalServices.swift')
        self.assertIn('self.dashboardNetwork.save(defaults: defaults)', services)
        self.assertIn('self.peerNetwork.save(defaults: defaults)', services)
        self.assertLess(services.index('self.dashboardNetwork.save(defaults: defaults)'), services.index('reconcileDashboard()'))


if __name__ == '__main__':
    unittest.main()
