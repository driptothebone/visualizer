"""Execute the shipping scanner's literal SQL against synthetic SQLite only."""
from pathlib import Path
import re
import sqlite3
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'visualizer/visualizer/ClaudeVisualizer/Services/HermesProviderScanService.swift'

def literal(name):
    text = SOURCE.read_text()
    match = re.search(r'(?:let|var) '+name+r' = (?:(sessionMetadataSelection) \+ )?"""\n(.*?)\n    """',text,re.S)
    if not match:
        raise AssertionError('Missing shipping SQL literal: '+name)
    return (literal(match[1]) if match[1] else '') + match[2]

class HermesConversationSQLTests(unittest.TestCase):
    def database(self):
        sql = literal('sessionMetadataQuery')
        names = sorted(set(re.findall(r'\bs\.([a-z_]+)',sql)) | {'archived','ended_at','last_activity_at','started_at','parent_session_id'})
        c = sqlite3.connect(':memory:')
        c.row_factory = sqlite3.Row
        c.execute('CREATE TABLE sessions ('+','.join('"'+n+'"' for n in names)+')')
        c.execute('CREATE TABLE gateway_routing(entry_json TEXT)')
        # The shipping query counts each session's messages (empty-conversation
        # filter, 7d66af6); the synthetic schema must carry every column it reads.
        message_columns = sorted(set(re.findall(r'\b(?:m|cm|um)\.([a-z_]+)', sql)) | {'session_id'})
        c.execute('CREATE TABLE messages (' + ','.join('"'+n+'"' for n in message_columns) + ')')
        # Hermes state.db carries this index (idx_messages_session_id); the
        # plan check below proves the count stays an index search.
        c.execute('CREATE INDEX idx_messages_session_id ON messages(session_id)')
        return c

    def test_archived_ancestor_is_available_without_transcripts(self):
        c = self.database()
        c.execute("INSERT INTO sessions(id,source,started_at,ended_at,archived) VALUES ('ancestor','telegram',1,2,1)")
        c.execute("INSERT INTO sessions(id,source,parent_session_id,started_at,archived) VALUES ('current','telegram','ancestor',3,0)")
        rows = list(c.execute(literal('sessionMetadataQuery')))
        ids = {row['id'] for row in rows}
        if 'ancestorMetadataPrefix' in SOURCE.read_text():
            parent_ids = {row['parentSessionID'] for row in rows if row['parentSessionID'] and row['parentSessionID'] not in ids}
            quoted = ','.join("'"+value.replace("'", "''")+"'" for value in sorted(parent_ids))
            sql = literal('ancestorMetadataPrefix').replace('{{PARENT_IDS}}',quoted) + '\n' + literal('sessionMetadataSelection') + ' WHERE s.id IN (SELECT id FROM ancestors) LIMIT 4097;'
            ids.update(row['id'] for row in c.execute(sql))
        self.assertIn('ancestor',ids,'a closed/archived ancestor must be read as metadata, not guessed or promoted to a live root')
        # The cheap pass reads no transcripts. Its single exception is the
        # per-session COUNT the empty-conversation filter needs (7d66af6),
        # answered from the session_id index; the instruction-budget test
        # below bounds its cost. Content/tool subqueries stay in the narrow pass.
        cheap = literal('sessionMetadataQuery').lower()
        allowed = '(select count(*) from messages m where m.session_id=s.id)'
        self.assertEqual(cheap.count(allowed), 1)
        self.assertNotIn('messages', cheap.replace(allowed, ''))
        plan = ' '.join(str(tuple(r)) for r in c.execute('EXPLAIN QUERY PLAN ' + literal('sessionMetadataQuery')))
        self.assertNotIn('SCAN m', plan, 'message count must not scan the transcript table')

    def test_open_roots_are_not_lost_behind_recent_closed_history(self):
        c = self.database()
        for i in range(120):
            c.execute('INSERT INTO sessions(id,source,started_at,ended_at,last_activity_at,archived) VALUES (?,?,?,?,?,0)',
                      (f'old-{i}','telegram',100,200+i,200+i))
        for i in range(3):
            c.execute('INSERT INTO sessions(id,source,started_at,last_activity_at,archived) VALUES (?,?,?,?,0)',
                      (f'root-{i}','telegram',10,20))
        result = {row['id'] for row in c.execute(literal('sessionMetadataQuery'))}
        self.assertTrue({'root-0','root-1','root-2'} <= result,
                        'open roots must survive even when >100 more-recent ended records exist')
        self.assertLessEqual(len(result),103, 'retain only 100 historical display candidates beside live roots')

    def test_large_roster_context_lookup_has_a_bounded_instruction_budget(self):
        c = self.database()
        c.executemany('INSERT INTO sessions(id,source,started_at,archived) VALUES (?,?,?,0)',
                      [(f'root-{i}', 'telegram', i) for i in range(1000)])
        c.executemany('INSERT INTO gateway_routing(entry_json) VALUES (?)',
                      [(f'{{"session_id":"root-{i}","last_prompt_tokens":{i+1}}}',) for i in range(1000)])
        # Deterministic VM-work budget, not a flaky wall-clock threshold. A
        # correlated full routing-table scan per root exceeds this by far.
        ticks = 0
        def budget():
            nonlocal ticks
            ticks += 1
            return ticks > 1000
        c.set_progress_handler(budget, 1000)
        try:
            rows = list(c.execute(literal('sessionMetadataQuery')))
        except sqlite3.OperationalError as error:
            self.fail(f'shipping metadata query exhausted 1,000,000 VM instructions: {error}')
        finally:
            c.set_progress_handler(None, 0)
        self.assertEqual(len(rows), 1000)
        self.assertEqual({r['id']: r['contextWindowUsed'] for r in rows},
                         {f'root-{i}': i+1 for i in range(1000)})

    def test_context_join_preserves_correlated_max_and_invalid_json_behavior(self):
        c = self.database()
        c.executemany('INSERT INTO sessions(id,source,started_at,archived) VALUES (?,?,1,0)',
                      [('a','telegram'), ('b','telegram'), ('c','telegram')])
        c.executemany('INSERT INTO gateway_routing(entry_json) VALUES (?)', [(value,) for value in [
            '{"session_id":"a","last_prompt_tokens":1}',
            '{"session_id":"a","last_prompt_tokens":9}',
            '{"session_id":"b","last_prompt_tokens":"17"}',
            '{"session_id":"b","last_prompt_tokens":null}',
            '{"session_id":"not-a-root","last_prompt_tokens":999}',
            'not JSON', 'null', '[]', '"a scalar"']])
        expected = dict(c.execute('''SELECT s.id, (
            SELECT MAX(CAST(json_extract(gr.entry_json, '$.last_prompt_tokens') AS INTEGER))
            FROM gateway_routing gr WHERE json_valid(gr.entry_json)
            AND json_extract(gr.entry_json, '$.session_id')=s.id) FROM sessions s'''))
        actual = {r['id']: r['contextWindowUsed'] for r in c.execute(literal('sessionMetadataQuery'))}
        self.assertEqual(actual, expected)
        self.assertEqual(actual, {'a': 9, 'b': 17, 'c': None})

    def test_candidate_cap_returns_an_overflow_sentinel_not_a_partial_success(self):
        c = self.database()
        c.executemany('INSERT INTO sessions(id,source,started_at,archived) VALUES (?,?,?,0)',
                      [(f'root-{i}', 'telegram', i) for i in range(4200)])
        self.assertEqual(len(list(c.execute(literal('sessionMetadataQuery')))), 4097,
                         'the reader must see the 4097th row and reject this generation, not publish 4096 arbitrary roots')

    @unittest.skipUnless(Path('/usr/bin/sqlite3').is_file(), 'shipping macOS SQLite CLI unavailable')
    def test_real_readonly_cli_observes_committed_wal_without_writes(self):
        import json
        schema = self.database()
        with tempfile.TemporaryDirectory(prefix='hermes-sql-wal-') as directory:
            path = Path(directory) / 'fixture.db'
            writer = sqlite3.connect(path)
            self.addCleanup(writer.close)
            writer.executescript('\n'.join(schema.iterdump()))
            self.assertEqual(writer.execute('PRAGMA journal_mode=WAL').fetchone()[0], 'wal')
            writer.execute("INSERT INTO sessions(id,source,started_at,archived) VALUES ('root','telegram',1,0)")
            writer.execute('INSERT INTO gateway_routing(entry_json) VALUES (?)',
                           ('{"session_id":"root","last_prompt_tokens":1}',))
            writer.commit()
            main_mtime = path.stat().st_mtime_ns
            def read():
                result = subprocess.run(['/usr/bin/sqlite3', '-readonly', '-json', str(path),
                    'PRAGMA query_only=ON;\n' + literal('sessionMetadataQuery')],
                    capture_output=True, text=True, timeout=5, check=True)
                return json.loads(result.stdout)
            writer.execute('UPDATE gateway_routing SET entry_json=?',
                           ('{"session_id":"root","last_prompt_tokens":999}',))
            self.assertEqual(read()[0]['contextWindowUsed'], 1, 'uncommitted WAL must not leak into a generation')
            writer.commit()
            self.assertTrue(Path(str(path)+'-wal').is_file())
            self.assertEqual(path.stat().st_mtime_ns, main_mtime, 'WAL-only change leaves the main-file mtime unchanged')
            self.assertEqual(read()[0]['contextWindowUsed'], 999, 'fresh readonly connection sees committed WAL metadata')
            refused = subprocess.run(['/usr/bin/sqlite3', '-readonly', str(path),
                "PRAGMA query_only=ON; DELETE FROM sessions;"], capture_output=True, text=True, timeout=5)
            self.assertNotEqual(refused.returncode, 0)
            self.assertEqual(len(read()), 1, 'negative-control write did not alter this synthetic database')
            writer.close()

if __name__ == '__main__':
    unittest.main()
