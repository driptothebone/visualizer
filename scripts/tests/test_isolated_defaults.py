"""#93: tests open UserDefaults suites only through the one isolated helper.

A raw `UserDefaults(suiteName: "name")` keeps its values in the real
`~/Library/Preferences/name.plist`, and `removePersistentDomain(forName:)`
empties that file but leaves it on disk, so the Mac test suite left a plist
per suite per run. `Tests/TestSupport/IsolatedDefaults.swift` keeps each
suite in its own temporary folder and deletes it afterwards. This check
fails when test code opens or removes a suite anywhere else.
"""
from pathlib import Path
import re
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
HELPER = 'Tests/TestSupport/IsolatedDefaults.swift'
# Test code: every Swift file under Tests/, plus the two test-only hosts
# (Package.swift: never part of the app bundle).
TEST_ROOTS = ['Tests', 'Sources/VisualizerControlHost']
RAW_SUITE = re.compile(
    r'\bUserDefaults\s*(?:\.\s*init\s*)?\(\s*suiteName\s*:'   # UserDefaults(suiteName:) / UserDefaults.init(suiteName:)
    r'|(?<![\w)\]])\.init\s*\(\s*suiteName\s*:'               # `let d: UserDefaults? = .init(suiteName:)`
    r'|\bremovePersistentDomain\s*\(\s*forName\s*:'           # removing a domain by hand
    r'|\bCFPreferences\w*\s*\('                                # going around UserDefaults
)


STRING_OPEN = re.compile(r'(#*)("""|")')


def code_only(text):
    """Return `text` with comments and string bodies blanked, newlines kept.

    Comments (`//`, nested `/* */`) become one space and string literal bodies
    become spaces, so RAW_SUITE can match across lines and after an inline
    block comment while line numbers still point at the source. Code inside a
    string interpolation stays visible.
    """
    out = []
    i, n = 0, len(text)
    stack = [['code', 0]]  # ['code', open parens] or ['str', hashes, multiline]
    while i < n:
        top = stack[-1]
        if top[0] == 'code':
            if text.startswith('//', i):
                end = text.find('\n', i)
                i = n if end < 0 else end
                out.append(' ')
                continue
            if text.startswith('/*', i):
                depth, i = 1, i + 2
                out.append(' ')
                while i < n and depth:
                    if text.startswith('/*', i):
                        depth, i = depth + 1, i + 2
                    elif text.startswith('*/', i):
                        depth, i = depth - 1, i + 2
                    else:
                        if text[i] == '\n':
                            out.append('\n')
                        i += 1
                continue
            opened = STRING_OPEN.match(text, i)
            if opened:
                stack.append(['str', len(opened.group(1)), opened.group(2) == '"""'])
                out.append(opened.group(0))
                i = opened.end()
                continue
            char = text[i]
            if char == '(':
                top[1] += 1
            elif char == ')':
                if top[1] == 0 and len(stack) > 1:  # end of a string interpolation
                    stack.pop()
                    out.append(' ')
                    i += 1
                    continue
                top[1] = max(top[1] - 1, 0)
            out.append(char)
            i += 1
            continue
        _, hashes, multiline = top
        escape = '\\' + '#' * hashes
        close = ('"""' if multiline else '"') + '#' * hashes
        if text.startswith(escape, i):
            after = i + len(escape)
            if text.startswith('(', after):
                stack.append(['code', 0])
                out.append('   ')
                i = after + 1
            else:
                out.append(' \n' if text[after:after + 1] == '\n' else '  ')
                i = after + 1
        elif text.startswith(close, i):
            stack.pop()
            out.append(close)
            i += len(close)
        else:
            if text[i] == '\n':
                out.append('\n')
                if not multiline:  # unterminated single-line string: recover
                    stack.pop()
            else:
                out.append(' ')
            i += 1
    return ''.join(out)


def raw_suites(text):
    """Source line numbers where a raw suite constructor or removal starts."""
    code = code_only(text)
    return sorted({code.count('\n', 0, match.start()) + 1 for match in RAW_SUITE.finditer(code)})


def swift_test_sources(base=ROOT):
    # Symlinks under Tests/ point at app sources compiled into a fixture, not test code.
    for root in TEST_ROOTS:
        yield from (path for path in sorted((base / root).rglob('*.swift')) if not path.is_symlink())


class IsolatedDefaultsGuardTests(unittest.TestCase):
    def test_no_raw_suite_outside_the_helper(self):
        offenders = []
        scanned = 0
        for path in swift_test_sources():
            relative = path.relative_to(ROOT).as_posix()
            if relative == HELPER:
                continue
            scanned += 1
            for number in raw_suites(path.read_text(encoding='utf-8')):
                offenders.append(f'{relative}:{number}')
        self.assertGreater(scanned, 50, 'the scan must actually see the test sources')
        self.assertEqual(offenders, [], 'open UserDefaults suites in tests with IsolatedDefaults '
                         '(Tests/TestSupport/IsolatedDefaults.swift), never UserDefaults(suiteName:) '
                         'or removePersistentDomain directly')

    def test_pattern_catches_every_raw_spelling(self):
        for raw in ['let d = UserDefaults(suiteName: suite)!',
                    'let d = try XCTUnwrap(UserDefaults(suiteName: "x-\\(UUID())"))',
                    'guard let d = UserDefaults (suiteName: name) else { return }',
                    'let d = UserDefaults.init(suiteName: name)',
                    'let d: UserDefaults? = .init(suiteName: name)',
                    'defer { defaults.removePersistentDomain(forName: suite) }',
                    'UserDefaults.standard.removePersistentDomain( forName: suite)',
                    'CFPreferencesSetAppValue(key, value, name as CFString)']:
            self.assertEqual(raw_suites(raw), [1], raw)
        for fine in ['// `removePersistentDomain(forName:)` empties the plist',
                     '/// A plain `UserDefaults(suiteName: "name")` writes Preferences.',
                     '/* UserDefaults(suiteName: x) */',
                     'let defaults = isolatedDefaults("archive")',
                     'let scratch = IsolatedDefaults("presence")',
                     'IsolatedDefaults.with("presence", body)',
                     'scratch.reset()',
                     'let other = NSString.init(string: name)',
                     'UsageProjectPreferences(defaults: defaults)']:
            self.assertEqual(raw_suites(fine), [], fine)
        block = '/*\nUserDefaults(suiteName: x)\n*/\nlet d = UserDefaults(suiteName: y)'
        self.assertEqual(raw_suites(block), [4])

    def test_constructors_spanning_lines_or_after_block_comments_are_caught(self):
        fixtures = {
            'multiline UserDefaults': 'let a = 1\nlet d = UserDefaults(\n    suiteName: name\n)\n',
            'label on its own line': 'let d = UserDefaults(\n\n  suiteName\n  : name)',
            'multiline explicit .init': 'let d = UserDefaults\n    .init(\n        suiteName: name)',
            'multiline inferred .init': 'let d: UserDefaults? =\n    .init(\n        suiteName: name)',
            'inferred .init on its own line': 'let d: UserDefaults? = nil ?? \n  .init(suiteName: name)',
            'after inline block comment': 'let d = /* isolated */ UserDefaults(suiteName: name)',
            'block comment inside the call': 'let d = UserDefaults(/* x */ suiteName: name)',
            'block comment before .init': 'let d: UserDefaults? = /* x */ .init(suiteName: name)',
            'block comment between type and call': 'let d = UserDefaults/* x */(suiteName: name)',
            'after a closed multiline block comment': 'let a = 1\n/* one\ntwo */ let d = UserDefaults(suiteName: name)',
            'after a nested block comment': '/* a /* b */ still comment */ let d = UserDefaults(suiteName: n)',
            'after a line comment on the previous line': '// note\nlet d = UserDefaults(suiteName: n)',
            'multiline removal': 'defaults.removePersistentDomain(\n    forName: suite)',
            'after a string containing //': 'let u = "http://x"; let d = UserDefaults(suiteName: n)',
            'in a string interpolation': 'let s = "\\(UserDefaults(suiteName: n) != nil)"',
        }
        for label, source in fixtures.items():
            lines = raw_suites(source)
            self.assertEqual(len(lines), 1, f'{label}: {lines}')
        # Diagnostics point at the source line where the call starts.
        self.assertEqual(raw_suites(fixtures['multiline UserDefaults']), [2])
        self.assertEqual(raw_suites(fixtures['multiline inferred .init']), [2])
        self.assertEqual(raw_suites(fixtures['after a closed multiline block comment']), [3])
        self.assertEqual(raw_suites(fixtures['after a line comment on the previous line']), [2])
        # Single-line control.
        self.assertEqual(raw_suites('let d = UserDefaults(suiteName: name)'), [1])

    def test_comments_and_strings_alone_are_not_raw_suites(self):
        for fine in ['/* UserDefaults(\n   suiteName: x) */',
                     '/* a /* UserDefaults(suiteName: x) */ b */',
                     '// UserDefaults(\n// suiteName: x)',
                     'let s = "UserDefaults(suiteName: x)"',
                     'let s = "he said \\"UserDefaults(suiteName: x)\\""',
                     'let s = #"UserDefaults(suiteName: x)"#',
                     'let s = """\nUserDefaults(\n  suiteName: x)\n"""',
                     'let u = "http://example.com"  // UserDefaults(suiteName: x)']:
            self.assertEqual(raw_suites(fine), [], fine)

    def test_guard_rejects_a_fixture_tree_with_each_hidden_form(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            (base / 'Tests').mkdir()
            forms = {
                'single.swift': 'let d = UserDefaults(suiteName: n)\n',
                'multiline.swift': 'let d = UserDefaults(\n  suiteName: n)\n',
                'explicit.swift': 'let d = UserDefaults\n  .init(suiteName: n)\n',
                'inferred.swift': 'let d: UserDefaults? =\n  .init(suiteName: n)\n',
                'inline_comment.swift': 'let d = /* c */ UserDefaults(suiteName: n)\n',
                'clean.swift': 'let d = isolatedDefaults("x")\n',
            }
            for name, source in forms.items():
                (base / 'Tests' / name).write_text(source, encoding='utf-8')
            flagged = {path.name for path in swift_test_sources(base)
                       if raw_suites(path.read_text(encoding='utf-8'))}
            self.assertEqual(flagged, set(forms) - {'clean.swift'})

    def test_helper_keeps_suites_out_of_preferences(self):
        helper = (ROOT / HELPER).read_text(encoding='utf-8')
        # One open, plus the domain removal in reset() and remove().
        self.assertEqual(len(raw_suites(helper)), 3, 'the helper is the one place a suite opens and is removed')
        self.assertIn('FileManager.default.temporaryDirectory', helper)
        self.assertIn('suiteName = folder.appendingPathComponent("defaults", isDirectory: false).path', helper)
        self.assertIn('guard suiteName.hasPrefix("/")', helper)
        self.assertIn('try? FileManager.default.removeItem(at: folder)', helper)
        self.assertIn('public static let folderPrefix = "visualizer-defaults-"', helper)
        xctest = (ROOT / 'Tests/PeerSessionViewTests/IsolatedDefaultsXCTest.swift').read_text(encoding='utf-8')
        self.assertIn('addTeardownBlock { scratch.remove() }', xctest)

    def test_every_user_of_the_helper_can_see_it(self):
        package = (ROOT / 'Package.swift').read_text(encoding='utf-8')
        self.assertIn('name: "VisualizerTestSupport",\n            path: "Tests/TestSupport"', package)
        targets = {}
        for match in re.finditer(r'\.(?:executableTarget|testTarget|target)\(\s*name:\s*"([^"]+)"(.*?)\n        \)', package, re.S):
            targets[match.group(1)] = match.group(2)
        for name in ['RegressionTests', 'PeerSessionViewTests']:
            self.assertIn('"VisualizerTestSupport"', targets[name], name)
        for name in ['ClaudeVisualizer', 'ClaudeVisualizerCore', 'VisualizerSearch', 'TicToolsTheme', 'VisualizerUsageCLI']:
            self.assertNotIn('VisualizerTestSupport', targets[name], f'the app side never links test support: {name}')
        for root in ['Sources', 'visualizer']:
            for path in (ROOT / root).rglob('*.swift'):
                self.assertNotIn('VisualizerTestSupport', path.read_text(encoding='utf-8'), path)
        # SwiftPM targets import the module; the swiftc fixture compiles the file in.
        for path in sorted((ROOT / 'Tests/RegressionTests').glob('*.swift')):
            text = path.read_text(encoding='utf-8')
            if re.search(r'\bIsolatedDefaults\b', text):
                self.assertIn('import VisualizerTestSupport', text, path.name)
        runner = (ROOT / 'scripts/test_peer_auth_recovery.py').read_text(encoding='utf-8')
        self.assertIn("isolated_defaults = root / 'Tests/TestSupport/IsolatedDefaults.swift'", runner)
        for name in ['PeerAuthRecoveryTests.swift', 'NetworkPolicyTests.swift']:
            command = next(chunk for chunk in runner.split('subprocess.run(') if f"'{name}'" in chunk)
            self.assertIn('str(isolated_defaults)', command, name)

    def test_regression_runner_checks_the_helper_on_the_mac(self):
        main = (ROOT / 'Tests/RegressionTests/main.swift').read_text(encoding='utf-8')
        self.assertIn('runIsolatedDefaultsTests()', main.split('RegressionTempSweep.begin()', 1)[1])
        check = (ROOT / 'Tests/RegressionTests/IsolatedDefaultsTests.swift').read_text(encoding='utf-8')
        for claim in ['exists(scratch.plistURL)', '!exists(scratch.folder)', 'RegressionTempSweep.isSuiteEntry']:
            self.assertIn(claim, check)


if __name__ == '__main__':
    unittest.main()
