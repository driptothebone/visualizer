"""Focused source-linked check, not an app build or full regression substitute.

Reuse the matching sealed Core library for unrelated dependencies. Compile the
entire current HermesSessionRules source with only an import preamble, plus the
current conversation rule (when present) and canonical tests. The module-local
production declarations shadow the older library's declarations; no test copy
of their behavior is maintained. The preamble and source hashes are recorded.
Expected incremental disk use <256 MiB (31 MiB existing library, no package or
SDK download). Invoke only through the storage guard with a 1 GiB reserve
(the guard accepts integer GiB, rounded up from the <256 MiB estimate).
"""
from pathlib import Path
import argparse
import hashlib
import json
import os
import subprocess

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--scratch-dir', type=Path, required=True, help='explicit managed task scratch directory')
parser.add_argument('--core-products', type=Path, required=True, help='matching prebuilt Core products directory')
args = parser.parse_args()
TASK = args.scratch_dir.resolve()
CACHE = args.core_products.resolve()
TASK.mkdir(parents=True, exist_ok=True)
module = CACHE / 'ClaudeVisualizerCore.swiftmodule'
library = CACHE / 'libClaudeVisualizerCore.a'
if not module.exists() or not library.is_file():
    raise SystemExit('Matching prebuilt dependencies absent; do not download/rebuild them in this fixture')
# These sources are regenerated verbatim each invocation, not frozen copies.
sources = []
provenance = {}
for name in ['HermesSessionRules.swift', 'HermesConversationRules.swift',
             # The lineage memo the two rule files answer from, and its counters (#150).
             'HermesLineageMemo.swift', 'SettledWork.swift',
             'HermesConversationMetadata.swift', 'PeerState.swift', 'SessionFolderName.swift', 'PeerRules.swift', 'NetworkStateProjection.swift',
             'DashboardStateDTO.swift', 'DashboardReportDTO.swift']:
    source = ROOT / 'Sources/ClaudeVisualizerCore' / name
    if not source.exists():
        continue
    raw = source.read_bytes()
    output = TASK / name
    output.write_bytes(b'import ClaudeVisualizerCore\n' + raw)
    sources.append(output)
    provenance[str(source.relative_to(ROOT))] = hashlib.sha256(raw).hexdigest()
tests = [ROOT / 'Tests/RegressionTests' / name for name in [
    'HermesConcurrentConversationTests.swift', 'S128HermesDelegationTests.swift', 'S129HermesRowContextTests.swift',
    'NativeLocalizationTests.swift']]
for test in tests:
    provenance[str(test.relative_to(ROOT))] = hashlib.sha256(test.read_bytes()).hexdigest()
main = TASK / 'main.swift'
main.write_text('import Foundation\n'
                'runHermesConcurrentConversationTests()\n'
                'runS128HermesDelegationTests()\n'
                'runS129HermesRowContextTests()\n'
                'print("S128 delegation and S129 row-context checks passed")\n')
binary = TASK / 'conversation-source-tests'
command = ['xcrun', 'swiftc', '-module-name', 'HermesConversationSourceFixture', '-I', str(CACHE),
           *map(str,sources), *map(str,tests), str(main), str(library), '-lsqlite3', '-o', str(binary)]
provenance['dependencyLibrarySHA256'] = hashlib.sha256(library.read_bytes()).hexdigest()
provenance['scope'] = 'current verbatim production rules + actual tests; cached unrelated Core dependencies; not shipping build'
(TASK/'conversation-source-provenance.json').write_text(json.dumps(provenance,indent=2)+'\n')
subprocess.run(command, check=True)
wire = TASK / 'hermes-projected-wire.json'
result = subprocess.run([str(binary)], env={**os.environ, 'TMPDIR': str(TASK),
    'VISUALIZER_HERMES_WIRE_FIXTURE': str(wire)})
if result.returncode == 0 and wire.is_file():
    provenance['syntheticWireFixtureSHA256'] = hashlib.sha256(wire.read_bytes()).hexdigest()
    (TASK/'conversation-source-provenance.json').write_text(json.dumps(provenance,indent=2)+'\n')
raise SystemExit(result.returncode)
