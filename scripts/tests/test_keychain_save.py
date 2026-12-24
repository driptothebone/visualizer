"""Runs the Keychain fixtures: the real backend against replaced Security calls, never a live Keychain.

The two programs in Tests/KeychainStartup compile the unmodified
LoginKeychainSecretItem.swift next to same-module replacements for every
Security function it calls. One covers reads at startup; the other covers
what a save leaves behind (#231): an item the running build created, the old
item kept when its removal fails, and no key reported when the add fails.
"""
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / 'Sources/ClaudeVisualizerCore'
APP = ROOT / 'visualizer/visualizer/ClaudeVisualizer'
BACKEND = APP / 'Services/LoginKeychainSecretItem.swift'
FIXTURES = ROOT / 'Tests/KeychainStartup'
SECURITY_CALLS = ('SecItemCopyMatching', 'SecItemUpdate', 'SecItemAdd', 'SecItemDelete',
                  'SecKeychainGetUserInteractionAllowed', 'SecKeychainSetUserInteractionAllowed')


class KeychainSaveSourceTests(unittest.TestCase):
    def test_a_save_removes_then_adds_and_never_updates_in_place(self):
        backend = BACKEND.read_text(encoding='utf-8')
        write = backend.split('func writeSecret(', 1)[1].split('func deleteSecret(', 1)[0]
        self.assertNotIn('SecItemUpdate', backend)
        self.assertIn('SecItemDelete(', write)
        self.assertIn('SecItemAdd(', write)
        self.assertLess(write.index('SecItemDelete('), write.index('SecItemAdd('))
        self.assertIn('kSecAttrAccessibleWhenUnlockedThisDeviceOnly', write)
        self.assertIn('keychainLock.lock()', write)
        # A save only removes and adds an item: access lists are never edited.
        for forbidden in ('SecAccess', 'SecACL', 'SecKeychainItemSetAccess', 'SecTrustedApplication', 'partition'):
            self.assertNotIn(forbidden, backend.replace('partition lists are never touched', ''))

    def test_every_saved_key_goes_through_the_one_backend(self):
        # Other machines (first and added), DeepSeek and OpenRouter: no second Keychain writer.
        for path in sorted(APP.rglob('*.swift')):
            if path.name == BACKEND.name:
                continue
            text = path.read_text(encoding='utf-8')
            for call in ('SecItemAdd', 'SecItemUpdate', 'SecItemDelete', 'SecItemCopyMatching'):
                self.assertNotIn(call, text, f'{path.name} must save keys through LoginKeychainSecretItem')
        services = (APP / 'Services/ExternalServices.swift').read_text(encoding='utf-8')
        peers = (APP / 'Services/PeerConnections.swift').read_text(encoding='utf-8')
        self.assertIn('LoginKeychainSecretItem(service: "com.driptothebone.visualizer.peer", account: "shared-token"', services)
        self.assertIn('CachedSecretStore(backend: LoginKeychainSecretItem(', peers)
        for name, item in (('DeepSeekBalanceService.swift', 'DeepSeekCredentialStore.item()'),
                           ('OpenRouterAccountService.swift', 'OpenRouterManagementKeyStore.item()')):
            text = (APP / 'Services' / name).read_text(encoding='utf-8')
            self.assertIn('LoginKeychainSecretItem(service: service, account: account', text)
            self.assertIn(f'CachedSecretStore(backend: {item})', text)

    def test_a_failed_save_reports_what_is_really_stored(self):
        # A save removes the old item first, so a failed save can leave no key: each caller looks again.
        services = (APP / 'Services/ExternalServices.swift').read_text(encoding='utf-8')
        first = services.split('func savePeerToken(', 1)[1].split('func removePeerToken(', 1)[0]
        self.assertIn('peerTokenStored = peerCredentials.stored', first.split('} catch {', 1)[1])
        peers = (APP / 'Services/PeerConnections.swift').read_text(encoding='utf-8')
        added = peers.split('func saveToken(', 1)[1].split('func removeToken(', 1)[0]
        self.assertIn('tokenStored = credentials.stored', added.split('} catch {', 1)[1])
        for name, start in (('DeepSeekBalanceService.swift', 'func save(apiKey:'),
                            ('OpenRouterAccountService.swift', 'func save(managementKey:')):
            text = (APP / 'Services' / name).read_text(encoding='utf-8')
            failed = text.split(start, 1)[1].split('func deleteCredential(', 1)[0].split('} catch {', 1)[1]
            self.assertIn('(try? credentials.isStored()) == false', failed)
            self.assertIn('credentialState = .missing', failed)
            self.assertNotIn('secret()', failed, 'a failed save asks for presence only, never the key')

    def test_every_fixture_replaces_every_security_call(self):
        backend = BACKEND.read_text(encoding='utf-8')
        # A module-qualified call would reach the real Keychain past the replacements.
        self.assertNotIn('Security.Sec', backend)
        for name in ('KeychainStartupTests.swift', 'KeychainSaveTests.swift'):
            fixture = (FIXTURES / name).read_text(encoding='utf-8')
            for call in SECURITY_CALLS:
                self.assertIn(f'func {call}(', fixture, f'{name} must replace {call}')


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('swiftc'), 'needs the macOS Security framework and swiftc')
class KeychainFixtureRunTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory(prefix='keychain-fixtures-')
        cls.out = Path(cls.scratch.name)
        cls.swiftc = ['swiftc', '-module-cache-path', str(cls.out / 'module-cache')]
        # The backend needs only the secret-store types from Core; both files import Foundation alone.
        cls.run_checked(cls.swiftc + [
            '-emit-library', '-emit-module', '-module-name', 'ClaudeVisualizerCore',
            '-emit-module-path', str(cls.out / 'ClaudeVisualizerCore.swiftmodule'),
            str(CORE / 'CachedSecretStore.swift'), str(CORE / 'PeerCredentialRecovery.swift'),
            '-o', str(cls.out / 'libClaudeVisualizerCore.dylib')])

    @classmethod
    def tearDownClass(cls):
        cls.scratch.cleanup()

    @staticmethod
    def run_checked(command, timeout=300):
        result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=timeout,
                                env=dict(os.environ))
        if result.returncode != 0:
            raise AssertionError(f'{Path(command[0]).name} failed ({result.returncode}):\n{result.stdout}{result.stderr}')
        return result.stdout

    def run_fixture(self, name):
        binary = self.out / name
        self.run_checked(self.swiftc + [
            '-I', str(self.out), '-L', str(self.out), '-lClaudeVisualizerCore',
            '-Xlinker', '-rpath', '-Xlinker', str(self.out),
            str(BACKEND), str(FIXTURES / f'{name}.swift'), '-o', str(binary)])
        return self.run_checked([str(binary)], timeout=60)

    def test_startup_reads_never_prompt_or_write(self):
        self.assertIn('PASS:', self.run_fixture('KeychainStartupTests'))

    def test_a_save_leaves_an_item_the_running_build_created(self):
        self.assertIn('PASS:', self.run_fixture('KeychainSaveTests'))


if __name__ == '__main__':
    unittest.main()
