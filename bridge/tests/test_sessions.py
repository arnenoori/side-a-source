import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parents[1]))
SPEC = importlib.util.spec_from_file_location('sessions', Path(__file__).parents[1] / 'sessions.py')
sessions = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sessions)


def user(uuid, text, at, **extra):
    return {'type': 'user', 'uuid': uuid, 'timestamp': at, 'cwd': '/code/app', 'gitBranch': 'main', 'message': {'content': text}, **extra}


def reply(uuid, text, at, tools=(), stop=False, **extra):
    """`stop`: the turn's final reply, as Claude Code marks one."""
    content = [{'type': 'text', 'text': text}] + [{'type': 'tool_use', 'name': name, 'input': value} for name, value in tools]
    message = {'id': 'm-' + uuid, 'model': 'claude-opus-5-5', 'content': content, 'usage': {'input_tokens': 10, 'output_tokens': 5}}
    if stop:
        message['stop_reason'] = 'end_turn'
    return {'type': 'assistant', 'uuid': uuid, 'timestamp': at, 'message': message, **extra}


class SessionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.home = Path(self.temp.name) / 'home'
        self.root = Path(self.temp.name) / 'SideA'
        self.project = self.home / '.claude/projects/-code-app'
        self.project.mkdir(parents=True)
        home = patch.object(Path, 'home', return_value=self.home); home.start(); self.addCleanup(home.stop)

    def tearDown(self):
        self.temp.cleanup()

    def write(self, sid, entries, mode='w'):
        with open(self.project / f'{sid}.jsonl', mode) as stream:
            for entry in entries:
                stream.write(json.dumps(entry) + '\n')

    def appended_facts(self, path, appended, read_facts):
        offset = path.stat().st_size
        with path.open('ab') as stream:
            stream.write(appended)
        reads = []

        class TrackedFile:
            def __init__(self, stream):
                self.stream = stream

            def __getattr__(self, name):
                return getattr(self.stream, name)

            def read(self, size):
                start = self.stream.tell()
                data = self.stream.read(size)
                reads.append((start, len(data)))
                return data

        @contextlib.contextmanager
        def tracked_open(*args, **kwargs):
            with open(*args, **kwargs) as stream:
                yield TrackedFile(stream)

        with patch.object(sessions, 'open', tracked_open, create=True):
            facts = read_facts(path)
            self.assertEqual(read_facts(path), facts)
        self.assertEqual(reads, [(0, 512), (offset, len(appended))])
        return facts

    def test_claude_health_folds_only_appended_bytes_and_keeps_partial_records(self):
        path = self.project / 's.jsonl'
        context = {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': 'A' * 65000}}
        original = user('u1', [{'type': 'text', 'text': 'Write a file'}, context], 100, permissionMode='plan')
        tool = reply('a1', '', 200, [('Write', {'file_path': '/code/file', 'content': 'B' * 64000})])
        self.write('s', [original, tool, tool])
        self.assertEqual(sessions.health(path, 'busy')['turnID'], 'u1')
        entry = (json.dumps(tool) + '\n').encode()
        before = sessions.TAILS[str(path)].state
        self.appended_facts(path, entry[:200], lambda p: sessions.health(p, 'busy'))
        self.assertEqual(sessions.TAILS[str(path)].state, before)
        warm = self.appended_facts(path, entry[200:], lambda p: sessions.health(p, 'busy'))
        self.assertEqual(warm['flag']['kind'], 'loop')
        self.assertEqual(sessions.TAILS[str(path)].state, sessions.tail_facts(path.read_bytes().splitlines()))
        sessions.TAILS.pop(str(path))
        self.assertEqual(sessions.health(path, 'busy'), warm)
        self.assertEqual(sessions.parse(json.dumps(original).encode())['message']['content'][1]['source']['data'], '')
        self.assertEqual(sessions.tool_digest('Write', {'body': 'abcdef', 'path': '/code/file'}),
                         sessions.tool_digest('Write', {'path': '/code/file', 'body': 'abcdef'}))
        self.write('s', [user('u2', 'Different turn', 300)])
        changed = sessions.health(path, 'busy')
        self.assertEqual((changed['turnID'], changed['mode'], changed['flag']), ('u2', None, None))
        replacement = self.project / 'replacement.jsonl'
        self.write('replacement', [user('u3', 'Different turn', 300)])
        stamp = path.stat()
        os.utime(replacement, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        replacement.replace(path)
        self.assertEqual(sessions.health(path, 'busy')['turnID'], 'u3')

    def test_codex_facts_fold_appends_like_a_cold_scan_and_keep_long_running_turns(self):
        path = self.project / 'codex.jsonl'

        def event(kind, at, **payload):
            return {'type': 'event_msg', 'timestamp': at, 'payload': {'type': kind, **payload}}

        context = {'type': 'turn_context', 'payload': {'model': 'test-model', 'approval_policy': 'on-request'}}
        initial = [context, event('user_message', 100, message='Prompt'), event('task_started', 200),
                   event('token_count', 201, info={'last_token_usage': {'input_tokens': 400}}),
                   event('function_call', 202, name='shell', call_id='call-a')]
        filler = json.dumps({'type': 'unused', 'padding': 'x' * 1024})
        path.write_text('\n'.join([filler, *(json.dumps(entry) for entry in initial)]) + '\n')
        self.assertEqual(sessions.codex_facts(path)[0]['pending_call'], {'name': 'shell', 'since': 202})
        updates = [event('function_call_output', 203, call_id='call-a'),
                   event('function_call', 204, name='request_user_input', call_id='call-b'),
                   event('item_completed', 205, item={'type': 'CommandExecution', 'command': 'test', 'exit_code': 1})]
        appended = ('\n'.join(map(json.dumps, updates)) + '\n').encode()
        warm = self.appended_facts(path, appended, sessions.codex_facts)
        self.assertEqual((warm[0]['status'], warm[0]['model'], warm[1][1:3]), ('waiting', 'test-model', (1, 400)))
        sessions.CODEX_TAILS.pop(str(path))
        self.assertEqual(sessions.codex_facts(path), warm)
        long_output = ((filler + '\n') * 4200).encode()
        waiting = self.appended_facts(path, long_output, sessions.codex_facts)
        self.assertEqual(waiting[:2], warm[:2])
        done = (json.dumps(event('task_complete', 206)) + '\n').encode()
        self.assertEqual(self.appended_facts(path, done, sessions.codex_facts)[0]['status'], 'idle')
        path.write_text(json.dumps(event('task_started', 300)) + '\n')
        self.assertEqual((sessions.codex_facts(path)[0]['since'], sessions.codex_facts(path)[0]['model']), (300, None))

    def test_streaming_title_keeps_its_fts_row_until_the_title_changes(self):
        self.write('s', [user('u1', 'Original title', 100)])
        sessions.index(self.root)
        with sessions.open_db(self.root) as db:
            title_id = db.execute("SELECT id FROM rows WHERE session='s' AND role='title'").fetchone()
            statements = []
            db.set_trace_callback(statements.append)
            session = sessions.load(db, 's', 'claude', None)
            session.seen(200)
            sessions.save(db, session)
            self.assertFalse(any('msgs' in sql for sql in statements))
            self.assertEqual(db.execute("SELECT id FROM rows WHERE session='s' AND role='title'").fetchone(), title_id)
            session.title('Renamed title', 'custom')
            sessions.save(db, session)
            self.assertEqual(db.execute("SELECT text FROM msgs WHERE role='title'").fetchall(), [('Renamed title',)])

    def test_indexing_a_named_path_only_updates_that_conversations_view(self):
        for sid in ('changed', 'untouched'):
            self.write(sid, [user('u-' + sid, 'Hello', 100)])
        sessions.index(self.root)
        self.write('changed', [reply('a1', 'Reply', 200)], 'a')
        path = self.project / 'changed.jsonl'
        with patch.object(sessions, 'update_view', wraps=sessions.update_view) as update:
            self.assertEqual(sessions.index(self.root, paths=[str(path)])['indexed'], 1)
            self.assertEqual(update.call_args.args[1:], ('changed', path, 'claude'))
            self.assertEqual(sessions.index(self.root, paths=[str(path)])['indexed'], 0)
            update.assert_called_once()
        child = self.project / 'changed/subagents/agent-child.jsonl'
        child.parent.mkdir(parents=True)
        child.write_text(json.dumps(reply('a2', 'Subagent reply', 300)) + '\n')
        with patch.object(sessions, 'update_view', wraps=sessions.update_view) as update:
            self.assertEqual(sessions.index(self.root, paths=[str(child)])['indexed'], 1)
            self.assertEqual(update.call_args.args[1:], ('changed', path, 'claude'))
            update.assert_called_once()

    def test_naming_subagents_uses_pending_sequences_and_recovers_legacy_state_once(self):
        call = {'type': 'tool_use', 'id': 'toolu_agent', 'name': 'Agent', 'input': {'description': 'Read the bridge'}}
        assistant = reply('a1', 'Starting', 200)
        assistant['message']['content'] = [call]
        path = self.project / 's.jsonl'
        self.write('s', [user('u1', 'Find the issue', 100)])
        folder = self.project / 's/subagents'
        folder.mkdir(parents=True)
        with sessions.open_db(self.root) as db:
            sessions.update_view(db, 's', path, 'claude')
            self.write('s', [assistant], 'a')
            sessions.update_view(db, 's', path, 'claude')
            read_state = lambda: db.execute("SELECT generation, rev, unnamed_subagents FROM view_state WHERE session='s'").fetchone()
            generation, rev, pending = read_state()
            seq, calls = next(iter(json.loads(pending).items()))
            self.assertEqual(calls, ['toolu_agent'])
            db.execute("UPDATE view_state SET unnamed_subagents=NULL WHERE session='s'")
            db.commit()
            (folder / 'agent-abc123.meta.json').write_text(json.dumps({'toolUseId': 'toolu_agent'}))
            statements = []
            db.set_trace_callback(statements.append)
            sessions.name_subagents(db, 's', path, 'claude', 's', False)
            self.assertEqual(read_state(), (generation, rev + 1, '{}'))
            self.assertEqual(sum('instr(data,' in sql for sql in statements), 1)
            row = db.execute("SELECT data, rev FROM views WHERE session='s' AND seq=?", (seq,)).fetchone()
            self.assertEqual((json.loads(row[0])['tools'][0]['agent_id'], row[1]), ('abc123', rev + 1))
            statements.clear()
            with patch.object(sessions, 'subagent_ids', side_effect=AssertionError('scanned metadata')):
                sessions.name_subagents(db, 's', path, 'claude', 's', False)
            self.assertFalse(any('FROM views' in sql for sql in statements))

    def test_v8_migration_adds_indexes_without_rebuilding_existing_search(self):
        self.write('s', [user('u1', 'Existing conversation', 100)])
        (self.root / 'runtime').mkdir(parents=True)
        db_path = self.root / 'runtime/sessions.db'
        with contextlib.closing(sqlite3.connect(db_path)) as db:
            schema = sessions.SCHEMA.replace(', unnamed_subagents TEXT', '').replace(
                'CREATE INDEX IF NOT EXISTS rows_session_role ON rows(session, role);', 'CREATE INDEX rows_session ON rows(session);'
            ).replace('CREATE INDEX IF NOT EXISTS files_session ON files(session);', '')
            db.executescript(schema + 'PRAGMA user_version=8;')
            db.execute("INSERT INTO sessions(id, agent, prompts) VALUES('s', 'claude', 1)")
            db.execute("INSERT INTO view_state(session, generation) VALUES('s', 'legacy')")
            sessions.add_rows(db, [('Existing conversation', 's', 'u1', 'user', 100)])
            db.commit()
        with sessions.open_db(self.root) as db:
            self.assertEqual(db.execute("SELECT generation, unnamed_subagents FROM view_state").fetchone(), ('legacy', None))
            indexes = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='index'")}
            self.assertTrue({'rows_session_role', 'files_session'} <= indexes)
        with patch.object(sessions, 'migrate_schema', side_effect=AssertionError('ran DDL on a cold connection')):
            self.assertEqual([row['id'] for row in sessions.search(self.root, 'existing')['sessions']], ['s'])

    def test_search_highlights_clipped_text_and_intersects_words_across_messages(self):
        self.write('both', [user('u1', 'x' * 400 + ' Needle here ' + 'y' * 400, '2026-10-01T10:00:00Z'),
                            reply('a1', 'Separate haystack answer', '2026-10-01T10:01:00Z')])
        self.write('one', [user('u2', 'Needle only', '2026-10-01T10:00:00Z')])
        sessions.index(self.root)
        with patch.object(sessions, 'PERSIST_DB', True):
            self.addCleanup(sessions.close_databases)
            with sessions.open_db(self.root) as db:
                statements = []
                db.set_trace_callback(statements.append)
            result = sessions.search(self.root, 'needle haystack')['sessions']
            self.assertEqual([row['id'] for row in result], ['both'])
            self.assertEqual(result[0]['hits'], 2)
            snippets = result[0]['snippets']
            self.assertLessEqual(len(snippets), 3)
            needle = next(row for row in snippets if row['uuid'] == 'u1')['text']
            self.assertIn('\x02Needle\x03', needle)
            self.assertTrue(needle.startswith('…') and needle.endswith('…'))
            self.assertLessEqual(len(needle), 240)
            self.assertTrue(any('WHERE rowid IN' in sql for sql in statements))
            self.assertFalse(any('MATCH' in sql and 'rowid IN' in sql for sql in statements))
            self.assertEqual(sessions.search(self.root, 'zz needle')['sessions'], [])
            self.assertEqual([row['id'] for row in sessions.search(self.root, 'here needle')['sessions']], ['both'])

    def test_ranked_batches_keep_other_conversations_after_a_prolific_match(self):
        self.write('many', [user(f'u{i}', 'needle', 100 + i) for i in range(1450)])
        self.write('one', [user('u1', 'A much longer prompt with a single needle in it', 100)])
        sessions.index(self.root)
        found = {row['id']: row['hits'] for row in sessions.search(self.root, 'needle')['sessions']}
        self.assertEqual(found, {'many': 6, 'one': 2})

    def test_short_search_prefers_metadata_and_bounds_message_reads(self):
        self.write('short', [user('u1', 'UI fix', '2026-10-01T10:00:00Z')])
        self.write('other', [user('u2', 'Different topic', '2026-10-01T10:00:00Z')])
        sessions.index(self.root)
        found = sessions.search(self.root, 'ui')['sessions']
        self.assertEqual([row['id'] for row in found], ['short'])
        self.assertIn('\x02UI\x03', found[0]['snippets'][0]['text'])
        self.assertEqual(sessions.search(self.root, 'zz')['sessions'], [])
        self.assertEqual({row['id'] for row in sessions.search(self.root, '')['sessions']}, {'short', 'other'})

    def test_candidate_retention_is_bounded_per_session(self):
        self.write('many', [user(f'u{i}', f'Needle message {i}', '2026-10-01T10:00:00Z') for i in range(30)])
        sessions.index(self.root)
        result = sessions.search(self.root, 'needle')['sessions'][0]
        self.assertEqual(result['hits'], 6)
        self.assertEqual(len(result['snippets']), 3)

    def test_search_retains_role_weights_recency_and_project_filters(self):
        now = time.time()
        with sessions.open_db(self.root) as db:
            for i, role in enumerate(('title', 'user', 'assistant', 'subagent', 'tool')):
                sid = 'role-' + role
                db.execute('INSERT INTO sessions(id, agent, cwd, last_ts, prompts) VALUES(?,?,?,?,?)', (sid, 'claude', '/code/app', now, 1))
                sessions.add_rows(db, [('matching needle', sid, f'u{i}', role, now)])
            db.execute('INSERT INTO sessions(id, agent, cwd, last_ts, prompts) VALUES(?,?,?,?,?)', ('older', 'claude', '/code/other', now - 90 * 86400, 1))
            sessions.add_rows(db, [('matching needle', 'older', 'old', 'user', now)])
        found = sessions.search(self.root, 'needle')['sessions']
        self.assertEqual([row['id'] for row in found], ['role-title', 'role-user', 'role-assistant', 'role-subagent', 'role-tool', 'older'])
        self.assertEqual([row['id'] for row in sessions.search(self.root, 'needle', project='/code/other')['sessions']], ['older'])
        self.assertNotIn('older', [row['id'] for row in sessions.search(self.root, 'needle', days=30)['sessions']])

    def test_warm_connections_have_indexes_pragmas_and_no_ddl_under_a_writer(self):
        db = sessions.connect(self.root)
        indexes = {row[1] for row in db.execute('PRAGMA index_list(sessions)')}
        self.assertTrue({'sessions_last_ts', 'sessions_forked_from', 'sessions_cwd_last'} <= indexes)
        db.execute('BEGIN IMMEDIATE')
        try:
            # A second connection must read while the indexer holds the writer lock.
            with sessions.open_db(self.root, readonly=True) as reader:
                self.assertEqual(reader.execute('PRAGMA cache_size').fetchone()[0], -32000)
                self.assertEqual(reader.execute('PRAGMA mmap_size').fetchone()[0], 268435456)
                self.assertEqual(reader.execute('PRAGMA temp_store').fetchone()[0], 2)
                self.assertEqual(reader.execute('PRAGMA synchronous').fetchone()[0], 1)
        finally:
            db.rollback(); db.close()
        with patch.object(sessions, 'PERSIST_DB', True):
            try:
                with sessions.open_db(self.root) as pooled:
                    statements = []
                    pooled.set_trace_callback(statements.append)
                sessions.recent(self.root, only=[])
                with sessions.open_db(self.root) as again:
                    self.assertIs(pooled, again)
                self.assertFalse(any('CREATE ' in sql or 'journal_mode' in sql or 'GROUP BY cwd' in sql for sql in statements))
                with self.assertRaisesRegex(ValueError, 'abort'), sessions.open_db(self.root) as writer:
                    writer.execute("INSERT INTO handoffs(id, from_conversation, to_conversation) VALUES('x','a','b')")
                    raise ValueError('abort')
                self.assertFalse(pooled.in_transaction)
                self.assertEqual(sessions.handoffs(self.root), {'handoffs': []})
            finally:
                sessions.close_databases()

    def test_pooled_connection_is_replaced_after_database_replacement_or_removal(self):
        with patch.object(sessions, 'PERSIST_DB', True):
            try:
                with sessions.open_db(self.root) as first:
                    pass
                path = self.root / 'runtime/sessions.db'
                replacement = self.root / 'replacement.db'
                new = sqlite3.connect(replacement)
                new.execute('CREATE TABLE marker(value)'); new.commit(); new.close()
                replacement.replace(path)
                with sessions.open_db(self.root) as second:
                    self.assertIsNot(first, second)
                    self.assertEqual(second.execute('PRAGMA user_version').fetchone()[0], sessions.VERSION)
                path.unlink()
                with sessions.open_db(self.root) as third:
                    self.assertIsNot(second, third)
                    self.assertEqual(len(sessions._DB_POOL), 1)
            finally:
                sessions.close_databases()

    def test_a_handoff_link_survives_and_nests_the_conversation_it_started(self):
        self.write('claude-one', [user('u1', 'Fix the island height', '2026-10-01T10:00:00Z'), reply('a1', 'Looking.', '2026-10-01T10:01:00Z')])
        self.write('codex-two', [user('u2', 'This continues work Claude started', '2026-10-01T11:00:00Z'), reply('a2', 'On it.', '2026-10-01T11:01:00Z')])
        sessions.index(self.root)
        link = {'id': '3a0c9d2e-7b1f-4e5a-9c8d-1e2f3a4b5c6d', 'from_conversation': 'claude-one', 'to_conversation': 'codex-two',
                'from_agent': 'claude', 'to_agent': 'codex', 'from_model': 'claude-opus-5-5', 'to_model': 'gpt-5.5', 'at': 1791559411.9,
                'prompt_path': str(self.root / 'handoffs' / '3a0c9d2e-7b1f-4e5a-9c8d-1e2f3a4b5c6d.md'), 'mode': None}
        self.assertEqual(sessions.record_handoff(self.root, link), {'recorded': link['id']})
        self.assertEqual(sessions.handoffs(self.root)['handoffs'], [link])
        listed = {s['id']: s for s in sessions.recent(self.root)['sessions']}
        self.assertEqual(listed['codex-two']['handed_from'], 'claude-one')
        self.assertNotIn('handed_from', listed['claude-one'])
        self.assertEqual(sessions.show(self.root, 'codex-two')['session']['handed_from'], 'claude-one')
        self.assertEqual(sessions.search(self.root, 'continues work')['sessions'][0]['handed_from'], 'claude-one')
        db = sessions.connect(self.root); db.execute('PRAGMA user_version=2'); db.commit(); db.close()
        self.assertEqual(len(sessions.handoffs(self.root)['handoffs']), 1)

    def test_a_handoff_link_takes_only_ids_it_recognises(self):
        for bad in [{'id': '../x', 'from_conversation': 'a', 'to_conversation': 'b'},
                    {'id': '3a0c9d2e-7b1f-4e5a-9c8d-1e2f3a4b5c6d', 'from_conversation': 'a/../b', 'to_conversation': 'b'},
                    {'id': '3a0c9d2e-7b1f-4e5a-9c8d-1e2f3a4b5c6d', 'from_conversation': 'a'}, 'not a record']:
            with self.assertRaises(ValueError):
                sessions.record_handoff(self.root, bad)

    def test_a_cut_copy_ends_before_the_message_and_points_at_its_parent(self):
        self.write('parent', [{'type': 'mode', 'mode': 'default', 'sessionId': 'parent'},
                              {'type': 'cost-state', 'totalCostUSD': 1.25, 'sessionId': 'parent'},
                              user('u1', 'Make the gauge \ud83d show Fable limits', '2026-10-01T10:00:00Z', sessionId='parent'),
                              reply('a1', 'Reading the trade code first.', '2026-10-01T10:01:00Z', sessionId='parent', session_id='parent'),
                              user('u2', 'Now add search', '2026-10-01T10:05:00Z', sessionId='parent'),
                              reply('a2', 'Added an index.', '2026-10-01T10:06:00Z', sessionId='parent')])
        sessions.index(self.root)
        new = sessions.cut(self.root, 'parent', 'u2')['id']
        path = self.project / f'{new}.jsonl'
        copied = [json.loads(line) for line in path.read_text().splitlines()]
        self.assertEqual([entry.get('uuid') for entry in copied], [None, 'u1', 'a1'])
        self.assertTrue(all(entry['sessionId'] == new for entry in copied))
        self.assertEqual(copied[2]['session_id'], new)
        self.assertEqual(copied[2]['forkedFrom'], {'sessionId': 'parent', 'messageUuid': 'a1'})
        self.assertNotIn('forkedFrom', copied[0])
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.write(new, [user('c1', 'Add search another way', '2026-10-02T09:00:00Z', sessionId=new)], 'a')
        sessions.index(self.root)
        listed = {s['id']: s for s in sessions.recent(self.root)['sessions']}
        self.assertEqual((listed[new]['forked_from'], listed[new]['fork_point']), ('parent', 'a1'))
        self.assertEqual(len((self.project / 'parent.jsonl').read_text().splitlines()), 6)
        before = sorted(item.name for item in self.project.iterdir())
        for missing in ('gone', '../x'):
            with self.assertRaises(ValueError):
                sessions.cut(self.root, 'parent', missing)
        self.assertEqual(sorted(item.name for item in self.project.iterdir()), before)

    def test_a_database_error_is_retried_and_never_skips_the_transcript(self):
        """A locked or full database was handled like a line no parser expected: the offset jumped to the end of the
        file, so those messages were never indexed and a new file's conversation stayed out of History."""
        self.write('locked', [user('u1', 'Find the trigram bug', '2026-10-01T10:00:00Z')])
        with patch.object(sessions, 'index_claude', side_effect=sqlite3.OperationalError('database is locked')):
            self.assertEqual(sessions.index(self.root)['indexed'], 0)
        self.assertEqual(sessions.index(self.root)['indexed'], 1)
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'trigram bug')['sessions']], ['locked'])

    def test_a_slash_command_keeps_its_arguments_in_claude_codes_own_layout(self):
        """Claude Code logs <command-message> between the name and the arguments, and the arguments were dropped:
        `/model opus` showed as `/model` in History, search and the phone."""
        logged = ('<command-name>/model</command-name>\n            <command-message>model</command-message>\n'
                  '            <command-args>opus</command-args>')
        self.assertEqual(sessions.prompt_text(logged), '/model opus')
        self.assertEqual(sessions.prompt_text('<command-message>clear</command-message>\n<command-name>/clear</command-name>\n'
                                              '<command-args></command-args>'), '/clear')
        self.assertEqual(sessions.prompt_text('<command-name>/compact</command-name>\n<command-message>compact</command-message>'), '/compact')
        self.write('cmd', [user('c1', logged, '2026-10-01T10:05:02Z')])
        sessions.index(self.root)
        self.assertEqual([s['id'] for s in sessions.search(self.root, '/model opus')['sessions']], ['cmd'])

    def test_indexes_once_titles_by_priority_and_forks_point_at_their_parent(self):
        parent = [user('u1', 'Make the menu bar gauge show Fable limits', '2026-10-01T10:00:00Z'),
                  reply('a1', 'Reading the Keychain trade code first.', '2026-10-01T10:01:00Z', [('Bash', {'command': 'git log --oneline'})]),
                  {'type': 'ai-title', 'aiTitle': 'Fable gauge'},
                  user('u2', 'Now add search', '2026-10-01T10:05:00Z'),
                  user('meta', 'Caveat: the messages below were generated', '2026-10-01T10:05:01Z', isMeta=True),
                  user('cmd', '<command-name>/model</command-name><command-args>opus</command-args>', '2026-10-01T10:05:02Z')]
        self.write('parent', parent)
        copies = [{**entry, 'forkedFrom': {'sessionId': 'parent', 'messageUuid': entry['uuid']}} for entry in parent[:2]]
        self.write('child', copies + [user('c1', 'Try a trigram index instead', '2026-10-02T09:00:00Z'),
                                      {'type': 'custom-title', 'customTitle': 'Trigram experiment'},
                                      {'type': 'ai-title', 'aiTitle': 'Search work'}])
        self.assertEqual(sessions.index(self.root)['sessions'], 2)
        listed = {s['id']: s for s in sessions.recent(self.root)['sessions']}
        self.assertEqual((listed['parent']['title'], listed['child']['title']), ('Fable gauge', 'Trigram experiment'))
        self.assertEqual((listed['child']['forked_from'], listed['child']['fork_point']), ('parent', 'a1'))
        self.assertEqual(listed['parent']['prompts'], 3)
        self.assertEqual(listed['parent']['tokens'], 15)
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'keychain trade')['sessions']], ['parent'])
        self.assertEqual([s['id'] for s in sessions.search(self.root, '/model opus')['sessions']], ['parent'])
        self.assertEqual(sessions.search(self.root, 'Caveat')['sessions'], [])
        hit = sessions.search(self.root, 'git log')['sessions'][0]['snippets'][0]
        self.assertEqual((hit['role'], hit['uuid']), ('tool', 'a1'))
        self.assertIn('\x02git\x03', hit['text'])

        self.write('parent', [reply('a2', 'Added an FTS5 index', '2026-10-01T10:06:00Z'),
                              {'type': 'cost-state', 'totalCostUSD': 1.25, 'modelUsage': {'opus': {'inputTokens': 100, 'outputTokens': 20}}}], 'a')
        self.assertEqual(sessions.index(self.root)['indexed'], 1)
        listed = {s['id']: s for s in sessions.recent(self.root)['sessions']}
        self.assertEqual((listed['parent']['cost'], listed['parent']['tokens'], listed['parent']['messages']), (1.25, 120, 5))
        self.assertEqual(len(sessions.search(self.root, 'FTS5')['sessions']), 1)
        self.assertEqual(sessions.search(self.root, 'Fable gauge')['sessions'][0]['id'], 'parent')

        shown = sessions.show(self.root, 'child')
        self.assertEqual(shown['parent']['title'], 'Fable gauge')
        self.assertEqual([(m['role'], m['inherited']) for m in shown['messages']],
                         [('user', True), ('assistant', True), ('tool', True), ('user', False)])
        self.assertEqual([f['id'] for f in sessions.show(self.root, 'parent')['forks']], ['child'])

        self.assertEqual(sessions.search(self.root, 'trigram', project='/elsewhere')['sessions'], [])
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'a trigram')['sessions']], ['child'])
        self.assertEqual(sessions.search(self.root, 'NEAR("x" OR')['sessions'], [])

        self.write('job', [user('j1', 'Review the trigram diff', '2026-10-03T09:00:00Z', entrypoint='sdk-cli')])
        sessions.index(self.root)
        self.assertNotIn('job', [s['id'] for s in sessions.recent(self.root)['sessions']])
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'trigram diff', automated=True)['sessions']], ['job'])
        os.unlink(self.project / 'job.jsonl')

        os.unlink(self.project / 'child.jsonl')
        sessions.index(self.root)
        self.assertEqual([s['id'] for s in sessions.recent(self.root)['sessions']], ['parent'])

    def test_codex_sessions_use_codexs_own_title_and_skip_injected_instructions(self):
        folder = self.home / '.codex/sessions/2026/10/09'; folder.mkdir(parents=True)
        lines = [{'type': 'session_meta', 'timestamp': '2026-10-09T10:00:00Z', 'payload': {'id': 'thread-1', 'cwd': '/code/api', 'source': 'cli', 'git': {'branch': 'dev'}}},
                 {'type': 'response_item', 'timestamp': '2026-10-09T10:00:01Z', 'payload': {'type': 'message', 'role': 'user', 'content': [{'type': 'input_text', 'text': '# AGENTS.md instructions for /code/api'}]}},
                 {'type': 'response_item', 'timestamp': '2026-10-09T10:00:02Z', 'payload': {'type': 'message', 'role': 'user', 'content': [{'type': 'input_text', 'text': 'Fix the flaky upload test'}]}},
                 {'type': 'response_item', 'timestamp': '2026-10-09T10:00:03Z', 'payload': {'type': 'function_call', 'name': 'shell', 'arguments': '{"command": "pytest -k upload"}', 'call_id': 'c1'}}]
        (folder / 'rollout-2026-10-09-thread-1.jsonl').write_text(''.join(json.dumps(entry) + '\n' for entry in lines))
        with patch.object(sessions, 'codex_threads', return_value={'thread-1': {'title': 'Flaky upload', 'tokens': 900, 'branch': 'dev'}}):
            sessions.index(self.root)
        found = sessions.recent(self.root, agent='codex')['sessions'][0]
        self.assertEqual((found['title'], found['tokens'], found['prompts'], found['cwd']), ('Flaky upload', 900, 1, '/code/api'))
        self.assertEqual(sessions.search(self.root, 'AGENTS.md')['sessions'], [])
        self.assertEqual(sessions.search(self.root, 'pytest')['sessions'][0]['snippets'][0]['role'], 'tool')
        self.assertEqual([m['role'] for m in sessions.show(self.root, 'thread-1')['messages']], ['user', 'tool'])

    def test_the_viewers_cache_keeps_the_conversations_opened_last(self):
        for sid in ('old', 'mid', 'new'):
            self.write(sid, [user('u-' + sid, 'Hello from ' + sid, '2026-10-01T10:00:00Z')])
        sessions.index(self.root)
        for sid in ('old', 'mid', 'new'):
            sessions.show(self.root, sid)
        db = sqlite3.connect(self.root / 'runtime/sessions.db'); self.addCleanup(db.close)
        cached = lambda table: {row[0] for row in db.execute(f'SELECT DISTINCT session FROM {table}')}
        with patch.object(sessions, 'tidy', side_effect=AssertionError('upkeep on a named file')):
            sessions.index(self.root, paths=[str(self.project / 'new.jsonl')])
        for at, sid in enumerate(('old', 'mid', 'new')):
            db.execute('UPDATE view_state SET used=? WHERE session=?', (at, sid))
        db.commit()
        with patch.object(sessions, 'VIEWS_KEPT', 2):
            sessions.tidy(self.root, db)
        self.assertEqual((cached('views'), cached('view_state')), ({'mid', 'new'}, {'mid', 'new'}))

    def test_a_view_that_cannot_be_rebuilt_is_reported_and_the_pass_goes_on(self):
        for sid in ('a', 'b'):
            self.write(sid, [user('u-' + sid, 'Hello from ' + sid, '2026-10-01T10:00:00Z')])
        failures = io.StringIO()
        with patch.object(sessions, 'update_view', side_effect=RuntimeError('disk full')), contextlib.redirect_stderr(failures):
            result = sessions.index(self.root)
        self.assertEqual(result['indexed'], 2)
        self.assertEqual(failures.getvalue().count("couldn't rebuild the view"), 2)
        self.assertIn('disk full', failures.getvalue())

    def test_live_lists_running_sessions_waiting_first(self):
        registry = self.home / '.claude/sessions'; registry.mkdir(parents=True)
        running = [subprocess.Popen(['sleep', '60']) for _ in range(4)]
        for process in running:
            self.addCleanup(process.wait); self.addCleanup(process.kill)
        rows = [('idle', 's-idle', 1791560900000), ('busy', 's-busy', 1791560100000),
                ('waiting', 's-older', 1791560000000), ('waiting', 's-newer', 1791560500000)]
        for process, (status, sid, at) in zip(running, rows):
            (registry / f'{process.pid}.json').write_text(json.dumps({'pid': process.pid, 'sessionId': sid, 'cwd': '/code/app', 'status': status,
                                                                      'waitingFor': 'permission' if status == 'waiting' else None, 'statusUpdatedAt': at}))
        (registry / '999999.json').write_text(json.dumps({'pid': 999999, 'sessionId': 's2', 'status': 'busy'}))
        (registry / 'broken.json').write_text('{')
        with patch.object(sessions, 'live_codex', return_value=[]):
            live = sessions.live(self.root)['sessions']
        self.assertEqual([(s['id'], s['status'], s['waitingFor']) for s in live],
                         [('s-newer', 'waiting', 'permission'), ('s-older', 'waiting', 'permission'), ('s-busy', 'busy', None), ('s-idle', 'idle', None)])

    def test_a_live_claude_row_has_the_settings_its_statusline_hooks_and_transcript_report(self):
        registry = self.home / '.claude/sessions'; registry.mkdir(parents=True)
        me = os.getpid()
        (registry / f'{me}.json').write_text(json.dumps({'pid': me, 'sessionId': 's1', 'cwd': '/code/app', 'status': 'busy'}))
        self.write('s1', [{'type': 'permission-mode', 'permissionMode': 'default', 'sessionId': 's1'},
                          {'type': 'system', 'subtype': 'compact_boundary', 'uuid': 'c1', 'timestamp': '2026-10-01T09:59:00Z'},
                          user('u1', 'Plan the gauge', '2026-10-01T10:00:00Z', permissionMode='plan'),
                          user('r1', [{'type': 'tool_result', 'tool_use_id': 't1', 'content': 'ok'}], '2026-10-01T10:00:02Z')])
        line = {'session_id': 's1', 'model': {'id': 'claude-opus-5-5', 'display_name': 'Opus'}, 'effort': {'level': 'high'}, 'fast_mode': False,
                'context_window': {'used_percentage': 37, 'context_window_size': 1000000}, 'cost': {'total_cost_usd': 1.25}}
        saved = self.root / 'runtime/live/s'; saved.mkdir(parents=True)
        (saved / 's1.json').write_text(json.dumps(line))
        state = self.root / 'runtime/state'; state.mkdir(parents=True)
        (state / 's1.tasks.json').write_text(json.dumps({'tasks': [{'id': 'b1', 'type': 'shell', 'status': 'running', 'description': 'npm run dev'}]}))
        (saved / '.s1.123').write_text('{')
        (state / 'gone.hook.json').write_text('{}')
        (state / 'ended.tasks.json').write_text(json.dumps({'tasks': [{'id': 'b9', 'status': 'running'}]}))
        old = time.time() - 8 * 86400
        os.utime(saved / '.s1.123', (old, old)); os.utime(state / 'gone.hook.json', (old, old))
        live = lambda: next(s for s in sessions.live(self.root)['sessions'] if s['id'] == 's1')
        with patch.object(sessions, 'live_codex', return_value=[]), self.alone():
            row = live()
            self.assertEqual({key: row.get(key) for key in ('model', 'effort', 'fast', 'mode', 'contextPercent', 'cost', 'backgroundTasks')},
                             {'model': 'claude-opus-5-5', 'effort': 'high', 'fast': False, 'mode': 'plan', 'contextPercent': 37, 'cost': 1.25,
                              'backgroundTasks': [{'id': 'b1', 'type': 'shell', 'status': 'running', 'description': 'npm run dev'}]})
            self.assertEqual((row['turnID'], row['compactedAt']), ('u1', sessions.epoch('2026-10-01T09:59:00Z')))
            sessions.page(self.root, 's1')
            with patch.object(sessions, 'TAIL', 40):
                self.assertEqual(live()['turnID'], 'u1')
            self.assertEqual(sorted(p.name for p in saved.iterdir()) + sorted(p.name for p in state.iterdir()), ['s1.json', 's1.tasks.json'])
            later = time.time() + 5
            (state / 's1.hook.json').write_text(json.dumps({'mode': 'acceptEdits', 'effort': 'max'}))
            (state / 's1.model.json').write_text(json.dumps({'model': 'claude-sonnet-5-5'}))
            for name in ('s1.hook.json', 's1.model.json'):
                os.utime(state / name, (later, later))
            self.assertEqual((live()['mode'], live()['effort'], live()['model']), ('acceptEdits', 'max', 'claude-sonnet-5-5'))
            os.utime(state / 's1.hook.json', (old + 2 * 86400, old + 2 * 86400))
            self.assertEqual((live()['mode'], live()['effort']), ('plan', 'high'))

    def test_live_names_the_hosted_session_a_process_runs_under(self):
        import hosting
        registry = self.home / '.claude/sessions'; registry.mkdir(parents=True)
        me = os.getpid()
        (registry / f'{me}.json').write_text(json.dumps({'pid': me, 'sessionId': 's1', 'status': 'idle'}))
        tree = ({me: 1.0, 500: 1.0, 1: 1.0}, {1: [500], 500: [me]}, {})
        with patch.object(sessions, 'process_tree', return_value=tree), patch.object(sessions, 'listening', return_value={}):
            with patch.object(hosting, 'panes', return_value={500: 'sa-app-1a2b'}):
                self.assertEqual(sessions.live(self.root)['sessions'][0]['hosted'], 'sa-app-1a2b')
            with patch.object(hosting, 'panes', return_value={}):
                self.assertIsNone(sessions.live(self.root)['sessions'][0]['hosted'])

    def registered(self, sid, status, at, process=None):
        """A running Claude in the registry: `process` when the test needs its state, else this one."""
        registry = self.home / '.claude/sessions'; registry.mkdir(parents=True, exist_ok=True)
        pid = process.pid if process else os.getpid()
        (registry / f'{pid}.json').write_text(json.dumps({'pid': pid, 'sessionId': sid, 'cwd': '/code/app', 'status': status,
                                                          'statusUpdatedAt': int(sessions.epoch(at) * 1000)}))

    @contextlib.contextmanager
    def alone(self):
        """No process but this one: ps over a busy Mac's thousands is most of what a listing takes."""
        with patch.object(sessions, 'process_tree', return_value=({os.getpid(): 1.0}, {}, {}, {os.getpid(): 'claude'}, {})), \
                patch.object(sessions, 'tmux_panes', return_value={}):
            yield

    def row(self, sid, ps=False):
        """The session as the app lists it. `ps` for a test that needs another process's real state."""
        with patch.object(sessions, 'live_codex', return_value=[]), contextlib.nullcontext() if ps else self.alone():
            return next(s for s in sessions.live(self.root)['sessions'] if s['id'] == sid)

    def until(self, condition, what):
        end = time.time() + 10
        while time.time() < end:
            if condition():
                return
            time.sleep(0.05)
        self.fail(f'{what} never happened')

    @staticmethod
    def ended(at):
        return [{'type': 'system', 'subtype': 'stop_hook_summary', 'timestamp': at}, {'type': 'system', 'subtype': 'turn_duration', 'timestamp': at, 'durationMs': 1}]

    def turn(self, sid, start='2026-11-28T02:08:47Z', end='2026-11-28T02:36:50Z'):
        """A prompt, a tool call and its result, and the final reply, ended as Claude Code ends a turn, then what it writes
        while the session sits idle."""
        self.write(sid, [user('u1', 'Measure the five sites', start), reply('a1', 'Measuring.', start, [('Bash', {'command': 'npm run audit'})]),
                         user('r1', [{'type': 'tool_result', 'tool_use_id': 't1', 'content': 'ok'}], start),
                         reply('a2', 'All five are measured.', end, stop=True)] + self.ended(end)
                   + [{'type': 'system', 'subtype': 'away_summary', 'timestamp': '2026-11-28T02:39:52Z'}, {'type': 'ai-title', 'title': 'Sites'},
                      {'type': 'system', 'subtype': 'compact_boundary', 'timestamp': '2026-11-28T03:31:46Z'},
                      user('c1', 'This session is being continued from a previous conversation.', '2026-11-28T03:31:46Z', isCompactSummary=True)])
        old = time.time() - 3 * 86400
        os.utime(self.project / f'{sid}.jsonl', (old, old))

    def test_busy_long_after_its_turn_ended_reads_idle_from_the_turn_end(self):
        self.turn('s1')
        self.registered('s1', 'busy', '2026-11-28T02:08:47Z')
        found = self.row('s1')
        self.assertEqual((found['status'], found['since'], found['activity'], found['flag']), ('idle', sessions.epoch('2026-11-28T02:36:50Z'), None, None))
        self.assertNotIn('turnEnded', found)

    def test_a_turn_still_running_stays_busy_however_long_its_step_takes(self):
        self.write('s1', [user('u0', 'Build it', '2026-11-28T01:00:00Z'), reply('a0', 'Done.', '2026-11-28T01:05:00Z', stop=True)]
                   + self.ended('2026-11-28T01:05:00Z')
                   + [user('u1', 'Now the release build', '2026-11-28T02:00:00Z'),
                      reply('a1', 'Building.', '2026-11-28T02:00:05Z', [('Bash', {'command': 'xcodebuild archive'})])])
        old = time.time() - 20 * 60
        os.utime(self.project / 's1.jsonl', (old, old))
        self.registered('s1', 'busy', '2026-11-28T02:00:00Z')
        found = self.row('s1')
        self.assertEqual((found['status'], found['activity'], found['flag']['kind']), ('busy', 'Running xcodebuild archive', 'stuck'))

    def test_the_next_turn_starting_keeps_busy_before_its_prompt_is_written(self):
        # A queued prompt taken, or the request for a background task's notice, comes before any reply.
        for sid, starting in (('s1', {'type': 'queue-operation', 'operation': 'dequeue', 'timestamp': '2026-11-28T02:36:51Z'}),
                              ('s2', {'type': 'api-request', 'querySource': 'repl_main_thread', 'timestamp': '2026-11-28T02:36:51Z'}),
                              ('s3', user('n1', [{'type': 'text', 'text': '<task-notification><status>completed</status></task-notification>'}],
                                          '2026-11-28T02:36:51Z'))):
            self.write(sid, [user('u1', 'Fix it', '2026-11-28T02:08:47Z'), reply('a1', 'Fixed.', '2026-11-28T02:36:50Z', stop=True)]
                       + self.ended('2026-11-28T02:36:50Z') + [starting])
            self.registered(sid, 'busy', '2026-11-28T02:08:47Z')
            self.assertEqual(self.row(sid)['status'], 'busy', sid)
            (self.home / f'.claude/sessions/{os.getpid()}.json').unlink()
        # A turn that ended before the registry last said busy: the next one began and hasn't written yet.
        self.turn('s4')
        self.registered('s4', 'busy', '2026-11-28T03:40:00Z')
        self.assertEqual(self.row('s4')['status'], 'busy')

    def test_busy_after_the_turn_stays_while_a_background_subagent_works(self):
        self.turn('s1')
        self.registered('s1', 'busy', '2026-11-28T02:08:47Z')
        state = self.root / 'runtime/state'; state.mkdir(parents=True)
        tasks = state / 's1.tasks.json'
        tasks.write_text(json.dumps({'tasks': [{'id': 'b1', 'type': 'shell', 'status': 'running', 'description': 'npm run dev'},
                                               {'id': 'a1', 'type': 'subagent', 'status': 'running', 'description': 'Port the fixes'}]}))
        self.assertEqual(self.row('s1')['status'], 'busy')
        # Only shells and a monitor left: the turn's over ("shell" is Claude Code's word for it).
        tasks.write_text(json.dumps({'tasks': [{'id': 'b1', 'type': 'shell', 'status': 'running'}, {'id': 'm1', 'type': 'monitor', 'status': 'running'}]}))
        self.assertEqual(self.row('s1')['status'], 'idle')
        # No Stop hook to say, but a subagent writing since the turn ended, mid-step.
        tasks.unlink()
        agents = self.project / 's1/subagents'; agents.mkdir(parents=True)
        agent = agents / 'agent-a1.jsonl'
        agent.write_text(json.dumps(reply('x1', 'Porting.', '2026-11-28T02:40:00Z', [('Bash', {'command': 'swift build'})])) + '\n')
        self.assertEqual(self.row('s1')['status'], 'busy')
        with open(agent, 'a') as stream:
            stream.write(json.dumps(reply('x2', 'Ported both.', '2026-11-28T02:50:00Z', stop=True)) + '\n')
        self.assertEqual(self.row('s1')['status'], 'idle')
        # One that finished before the turn did says nothing about now.
        agent.write_text(json.dumps(reply('x1', 'Porting.', '2026-11-28T02:20:00Z', [('Bash', {'command': 'swift build'})])) + '\n')
        os.utime(agent, (sessions.epoch('2026-11-28T02:20:00Z'),) * 2)
        self.assertEqual(self.row('s1')['status'], 'idle')

    def test_shell_is_left_for_the_mac_to_read(self):
        # The turn ended with background shells running; the Mac shows that as idle, with the jobs beside it.
        self.turn('s1')
        self.registered('s1', 'shell', '2026-11-28T02:36:50Z')
        self.assertEqual(self.row('s1')['status'], 'shell')

    def test_a_stopped_claude_is_never_working_and_a_zombie_isnt_listed(self):
        # Control-Z in its terminal: the record keeps the status it had, busy for good.
        stopped = subprocess.Popen(['sleep', '60'])
        self.addCleanup(stopped.wait); self.addCleanup(stopped.kill)
        self.write('s1', [user('u1', 'Clean up main', '2026-11-16T19:30:00Z'), reply('a1', 'Cleaning.', '2026-11-16T19:31:00Z', [('Bash', {'command': 'git status'})])])
        old = time.time() - 11 * 86400
        os.utime(self.project / 's1.jsonl', (old, old))
        self.registered('s1', 'busy', '2026-11-16T19:30:00Z', process=stopped)
        os.kill(stopped.pid, signal.SIGSTOP)
        self.until(lambda: sessions.process_tree()[4].get(stopped.pid, '')[:1] == 'T', 'the stop')
        found = self.row('s1', ps=True)
        self.assertEqual((found['status'], found['activity'], found['flag']), ('stopped', None, None))
        os.kill(stopped.pid, signal.SIGCONT)
        self.until(lambda: sessions.process_tree()[4].get(stopped.pid, 'T')[:1] != 'T', 'the resume')
        self.assertEqual(self.row('s1', ps=True)['status'], 'busy')

        ended = subprocess.Popen(['true'])
        self.addCleanup(ended.wait)
        self.until(lambda: sessions.process_tree()[4].get(ended.pid, '')[:1] == 'Z', 'the exit')
        self.registered('s2', 'busy', '2026-11-16T19:30:00Z', process=ended)
        with patch.object(sessions, 'live_codex', return_value=[]):
            self.assertNotIn('s2', [s['id'] for s in sessions.live(self.root)['sessions']])

    def test_a_sessions_footprint_counts_everything_it_started(self):
        memory = {10: 300.0, 11: 120.0, 12: 80.0, 13: 999.0, 14: 5.0}
        children = {10: [11, 14], 11: [12], 1: [10, 13]}
        self.assertEqual(sessions.footprint(10, memory, children), (505, 4))
        self.assertEqual(sessions.footprint(99, memory, children), (0, 0))
        me = os.getpid()
        registry = self.home / '.claude/sessions'; registry.mkdir(parents=True)
        (registry / f'{me}.json').write_text(json.dumps({'pid': me, 'sessionId': 's1', 'status': 'idle'}))
        with patch.object(sessions, 'live_codex', return_value=[]):
            found = sessions.live(self.root)['sessions'][0]
        self.assertGreater(found['memory'], 0); self.assertGreaterEqual(found['processes'], 1); self.assertIsInstance(found['ports'], list)
        self.assertTrue(time.time() - 86400 < found['started'] <= time.time() + 1)

    def test_pid_0_and_launchd_are_never_listed_or_walked(self):
        memory = {0: 1.0, 1: 1.0, 10: 300.0}
        children = {0: [1], 1: [10]}
        self.assertEqual((sessions.descendants(0, memory, children), sessions.descendants(1, memory, children)), (set(), set()))
        registry = self.home / '.claude/sessions'; registry.mkdir(parents=True)
        for pid in (0, 1, -1):
            (registry / f'{pid}.json').write_text(json.dumps({'pid': pid, 'sessionId': f's{pid}', 'status': 'idle'}))
        with patch.object(sessions, 'process_tree', return_value=(memory, children, {})), patch.object(sessions, 'listening', return_value={}):
            self.assertEqual(sessions.live(self.root)['sessions'], [])

    def test_listening_ports_come_from_lsof_fields(self):
        output = 'p501\ncnode\nf22\nn*:3000\nf23\nn[::1]:3000\nf24\nn127.0.0.1:9229\np777\ncpython3\nn*:8000\npbad\nn*:1\n'
        self.assertEqual(sessions.parse_listening(output), {
            501: [{'port': 3000, 'pid': 501, 'command': 'node'}, {'port': 9229, 'pid': 501, 'command': 'node'}],
            777: [{'port': 8000, 'pid': 777, 'command': 'python3'}]})
        self.assertEqual(sessions.parse_listening(''), {})
        self.assertEqual(sessions.descendants(10, {10: 1.0, 11: 1.0, 12: 1.0}, {10: [11]}), {10, 11})

    def test_the_plan_follows_the_task_tools_and_todowrite_whichever_came_last(self):
        def call(uuid, tool, name, value, side=False):
            return {'type': 'assistant', 'uuid': uuid, 'isSidechain': side, 'message': {'content': [{'type': 'tool_use', 'id': tool, 'name': name, 'input': value}]}}
        def done(uuid, tool, text, result=None, error=False, side=False):
            entry = {'type': 'user', 'uuid': uuid, 'isSidechain': side, 'message': {'content': [{'type': 'tool_result', 'tool_use_id': tool, 'content': text, 'is_error': error}]}}
            return {**entry, 'toolUseResult': result} if result is not None else entry
        def create(n, subject, side=False, structured=True):
            task = {'id': str(n), 'subject': subject, 'description': 'd'}
            return [call(f'c{n}', f't{n}', 'TaskCreate', {'subject': subject, 'description': 'd', 'activeForm': f'Doing {subject}'}, side),
                    done(f'r{n}', f't{n}', f'Task #{n} created successfully: {subject}', {'task': task} if structured else None, side=side)]
        def update(n, **fields):
            key = f'{n}{sorted(fields.items())}'
            return [call('uc' + key, 'ut' + key, 'TaskUpdate', {'taskId': str(n), **fields}),
                    done('ur' + key, 'ut' + key, f'Updated task #{n} status', {'success': True, 'taskId': str(n), 'updatedFields': ['status']})]
        def plan(lines, **carry):
            facts = sessions.tail_facts([json.dumps(entry) for entry in lines], **carry)
            return facts[8], facts[9]
        def steps(shown):
            return [(step['text'], step['status'], step['activeForm']) for step in shown['steps']] if shown else None
        def pairs(shown):
            return [step[:2] for step in steps(shown)]
        lines = create(1, 'Read', structured=False) + create(2, 'Fix') + create(3, 'Ship') + update(1, status='completed') + update(2, status='in_progress')
        shown, board = plan(lines)
        self.assertEqual(steps(shown), [('Read', 'completed', 'Doing Read'), ('Fix', 'inProgress', 'Doing Fix'), ('Ship', 'pending', 'Doing Ship')])
        more = update(3, status='deleted') + update(9, status='completed') + [
            call('x', 'tx', 'TaskUpdate', {'taskId': '2', 'status': 'completed'}),
            done('xr', 'tx', 'Task #2 not found', {'success': False, 'taskId': '2', 'updatedFields': []}),
            call('y', 'ty', 'TaskCreate', {'subject': 'Nope'}), done('yr', 'ty', 'Error', error=True)]
        shown, board = plan(more, plan=shown, board=board)
        self.assertEqual(pairs(shown), [('Read', 'completed'), ('Fix', 'inProgress')])
        boundary = {'type': 'system', 'subtype': 'compact_boundary', 'timestamp': '2026-10-01T10:00:00Z'}
        shown, board = plan([boundary] + update(2, status='completed', activeForm='Fixing'), plan=shown, board=board)
        self.assertEqual(pairs(shown), [('Read', 'completed'), ('Fix', 'completed')])
        side, _ = plan(create(7, 'Sidequest', side=True), plan=shown, board=board)
        self.assertEqual(pairs(side), [('Read', 'completed'), ('Fix', 'completed')])
        listing = [call('l', 'tl', 'TaskList', {}), done('lr', 'tl', '#1 [completed] Read\n#4 [in_progress] Test [blocked by #2]')]
        listed, listed_board = plan(listing, plan=shown, board=board)
        self.assertEqual(steps(listed), [('Read', 'completed', 'Doing Read'), ('Test', 'inProgress', None)])
        structured = [call('l', 'tl', 'TaskList', {}), done('lr', 'tl', 'x', {'tasks': [{'id': '5', 'subject': 'Only', 'status': 'pending', 'blockedBy': []}]})]
        self.assertEqual(steps(plan(structured, plan=listed, board=listed_board)[0]), [('Only', 'pending', None)])
        self.assertIsNone(plan([call('l', 'tl', 'TaskList', {}), done('lr', 'tl', 'No tasks found', {'tasks': []})], plan=listed, board=listed_board)[0])
        get = [call('g', 'tg', 'TaskGet', {'taskId': '4'}),
               done('gr', 'tg', 'Task #4: Test', {'task': {'id': '4', 'subject': 'Test it', 'status': 'completed', 'blocks': [], 'blockedBy': []}})]
        self.assertEqual(steps(plan(get, plan=listed, board=listed_board)[0])[1], ('Test it', 'completed', None))
        todo = call('w', 'tw', 'TodoWrite', {'todos': [{'content': 'Old way', 'status': 'pending', 'activeForm': 'Old'}]})
        written, board = plan([todo], plan=shown, board=board)
        self.assertEqual(steps(written), [('Old way', 'pending', 'Old')])
        back, board = plan(update(1, status='in_progress'), plan=written, board=board)
        self.assertEqual(pairs(back), [('Read', 'inProgress'), ('Fix', 'completed')])
        finished, board = plan(update(1, status='completed'), plan=back, board=board)
        gone, board = plan([{'type': 'user', 'uuid': 'p', 'message': {'content': 'Next thing'}}] + create(5, 'Fresh'), plan=finished, board=board)
        self.assertEqual(steps(gone), [('Fresh', 'pending', 'Doing Fresh')])

    def test_health_names_the_current_step_and_flags_what_needs_a_look(self):
        def call(name, value, tokens=1000):
            return {'type': 'assistant', 'message': {'usage': {'input_tokens': 5, 'cache_read_input_tokens': tokens},
                                                     'content': [{'type': 'tool_use', 'name': name, 'input': value}]}}
        def result(error=False):
            return {'type': 'user', 'message': {'content': [{'type': 'tool_result', 'is_error': error, 'content': 'x'}]}}
        path = self.project / 'h.jsonl'
        def health(lines, status='busy', quiet=0):
            path.write_text(''.join(json.dumps(entry) + '\n' for entry in lines))
            os.utime(path, (time.time() - quiet, time.time() - quiet))
            return sessions.health(path, status)
        working = health([call('Edit', {'file_path': '/code/app/Island.swift'}), result()])
        self.assertEqual((working['activity'], working['context'], working['flag']), ('Editing Island.swift', 1005, None))
        self.assertEqual(health([call('Bash', {'command': 'swift  build'})], 'idle')['activity'], None)
        self.assertEqual(health([call('Bash', {'command': 'swift  build'})])['activity'], 'Running swift build')
        self.assertEqual(health([call('Read', {'file_path': '/a'})], quiet=900)['flag'], {'kind': 'stuck', 'text': 'No progress for 15 min'})
        self.assertEqual(health([call('Bash', {'command': 'make'}), result(True)] * 3)['flag']['kind'], 'loop')
        failing = [entry for n in range(4) for entry in (call('Bash', {'command': f'make {n}'}), result(True))]
        self.assertEqual(health(failing)['flag'], {'kind': 'failing', 'text': '4 failed steps in a row'})
        self.assertEqual(health(failing + [{'type': 'user', 'message': {'content': 'Try another way'}}])['flag'], None)
        self.assertEqual(health([call('Read', {'file_path': '/a'}, 180_000)], 'idle')['flag'], {'kind': 'bloated', 'text': 'Context is 180k tokens'})

    def test_a_long_turn_keeps_the_mode_claude_last_recorded(self):
        path = self.project / 'm.jsonl'
        def line(entry):
            return json.dumps(entry) + '\n'
        def steps(at):
            return ''.join(line({'type': 'user', 'n': at + n, 'message': {'content': [{'type': 'tool_result', 'content': 'x' * 4000}]}})
                           for n in range(sessions.TAIL // 4000 + 10))
        prompt = {'type': 'user', 'uuid': 'p1', 'permissionMode': 'default', 'message': {'content': 'Fix it'}}
        path.write_text(line(prompt) + steps(0))
        # The prompt's mode is far behind the tail: still the mode, as Claude writes a line whenever it changes.
        self.assertEqual(sessions.health(path, 'busy')['mode'], 'default')
        # A change recorded mid-turn, then pushed out of the tail as well, is the newer word; a subagent's is not.
        with open(path, 'a') as stream:
            stream.write(line({'type': 'permission-mode', 'permissionMode': 'acceptEdits'}) + steps(1000))
            stream.write(line({'type': 'permission-mode', 'permissionMode': 'bypassPermissions', 'isSidechain': True}) + steps(2000))
        self.assertEqual(sessions.health(path, 'busy')['mode'], 'acceptEdits')
        # Read afresh, as after a restart of the bridge, it is found again.
        sessions.TAILS.clear()
        self.assertEqual(sessions.health(path, 'busy')['mode'], 'acceptEdits')
        # Written anew and longer, it isn't taken for the one read before; one that recorded nothing stays unknown.
        path.write_text(steps(5000) + steps(6000) + steps(7000) + steps(8000))
        self.assertIsNone(sessions.health(path, 'busy')['mode'])
        # Further back than MODE_REACH is not looked for.
        with patch.object(sessions, 'MODE_REACH', 1024):
            sessions.TAILS.clear()
            path.write_text(line(prompt) + steps(0))
            self.assertIsNone(sessions.health(path, 'busy')['mode'])

    def test_indexes_only_the_named_files_and_rereads_a_grown_transcript(self):
        self.write('old', [user('o1', 'Older conversation', '2026-10-01T10:00:00Z')])
        sessions.index(self.root)
        self.write('new', [user('n1', 'Brand new chat from the terminal', '2026-10-09T10:00:00Z')])
        self.write('other', [user('x1', 'Not named, so not indexed yet', '2026-10-09T10:00:00Z')])
        self.assertEqual(sessions.index(self.root, paths=[str(self.project / 'new.jsonl')])['indexed'], 1)
        self.assertEqual({s['id'] for s in sessions.recent(self.root)['sessions']}, {'old', 'new'})
        self.assertEqual([s['id'] for s in sessions.recent(self.root, limit=1, pinned=['old', 'gone'])['pinned']], ['old'])
        self.assertEqual([s['id'] for s in sessions.recent(self.root, only=['old'])['sessions']], ['old'])
        self.assertEqual(sessions.recent(self.root, only=[])['sessions'], [])
        self.assertEqual(len(sessions.show(self.root, 'new')['messages']), 1)
        self.write('new', [reply('r1', 'Replying now', '2026-10-09T10:00:05Z')], 'a')
        self.assertEqual([m['role'] for m in sessions.show(self.root, 'new')['messages']], ['user', 'assistant'])
        os.unlink(self.project / 'new.jsonl')
        sessions.index(self.root, paths=[str(self.project / 'new.jsonl')])
        self.assertEqual({s['id'] for s in sessions.recent(self.root)['sessions']}, {'old'})

    def test_an_index_from_before_the_row_map_is_upgraded_in_place(self):
        self.write('s', [user('u1', 'Upgrade keeps the zebra searchable', '2026-10-01T10:00:00Z')])
        sessions.index(self.root)
        db = sessions.connect(self.root)
        db.execute('DELETE FROM rows')
        db.execute('PRAGMA user_version=3')
        db.commit(); db.close()
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'zebra')['sessions']], ['s'])
        os.unlink(self.project / 's.jsonl')
        sessions.index(self.root)
        self.assertEqual(sessions.search(self.root, 'zebra')['sessions'], [])

    def test_a_follow_up_sent_from_side_a_reads_as_the_users_message(self):
        # As Claude Code 2.1.302 writes an asyncRewake Stop hook's stderr; other task notifications stay hidden.
        feedback = ('<task-notification>\n<summary>Stop hook feedback</summary>\n</task-notification>\n<system-reminder>\n'
                    'Stop hook blocking error from command "/bin/sh /x/island-hook.sh claude # side-a-island": '
                    "The user sent you their next request from Side A's island:\n\nNow open a PR\nfor it\n\n</system-reminder>")
        background = '<task-notification>\n<summary>Background command "sleep" completed (exit code 0)</summary>\n</task-notification>'
        self.write('follow', [user('u0', 'Fix the bug', '2026-10-01T10:00:00Z'), reply('a0', 'Fixed.', '2026-10-01T10:01:00Z'),
                              user('u1', feedback, '2026-10-01T10:02:00Z'), user('u2', background, '2026-10-01T10:02:30Z'),
                              reply('a1', 'Opened #12.', '2026-10-01T10:03:00Z')])
        sessions.index(self.root)
        shown = [(m['role'], m['text']) for m in sessions.show(self.root, 'follow', limit=50)['messages']]
        self.assertEqual(shown, [('user', 'Fix the bug'), ('assistant', 'Fixed.'), ('user', 'Now open a PR\nfor it'), ('assistant', 'Opened #12.')])

    def test_a_follow_up_that_reaches_a_busy_session_reads_as_the_users_message(self):
        # Claude Code 2.1.302 queues it as an attachment while Claude works; other queued notifications stay hidden.
        def queued(uuid, prompt, at):
            return {'type': 'attachment', 'uuid': uuid, 'timestamp': at, 'attachment': {
                'type': 'queued_command', 'prompt': prompt, 'commandMode': 'task-notification',
                'origin': {'kind': 'task-notification', 'producer': 'session-task'}}}
        feedback = ('<task-notification>\n<summary>Stop hook feedback</summary>\n</task-notification>\n<system-reminder>\n'
                    'Stop hook blocking error from command "/bin/sh /x/island-hook.sh claude # side-a-island": '
                    "The user sent you their next request from Side A's island:\n\nAlso add a test\n\n</system-reminder>")
        background = '<task-notification>\n<summary>Background command "sleep" completed (exit code 0)</summary>\n</task-notification>'
        self.write('busy', [user('u0', 'Fix the bug', '2026-10-01T10:00:00Z'),
                            queued('q1', feedback, '2026-10-01T10:00:30Z'), queued('q2', background, '2026-10-01T10:00:40Z'),
                            {'type': 'attachment', 'uuid': 'x1', 'timestamp': '2026-10-01T10:00:45Z', 'attachment': {'type': 'todo_reminder'}},
                            reply('a1', 'Fixed, with a test.', '2026-10-01T10:01:00Z')])
        sessions.index(self.root)
        shown = [(m['role'], m['text'], m['uuid']) for m in sessions.show(self.root, 'busy', limit=50)['messages']]
        self.assertEqual(shown, [('user', 'Fix the bug', 'u0'), ('user', 'Also add a test', 'q1'), ('assistant', 'Fixed, with a test.', 'a1')])

    def test_a_conversation_opens_from_the_index_and_around_a_search_hit(self):
        entries = [user('u0', 'Start the long one', '2026-10-01T10:00:00Z')]
        for n in range(1, 120):
            entries.append(reply(f'a{n}', f'Step {n}', '2026-10-01T10:01:00Z', tools=[('Bash', {'command': f'echo {n}'})]))
        entries.append(reply('hit', 'Found the walrus', '2026-10-01T10:02:00Z', tools=[('Read', {'file_path': '/a'})]))
        entries.append(reply('merged', '', '2026-10-01T10:02:01Z', tools=[('Grep', {'pattern': 'walrus'})]))
        entries += [user(f'tail{n}', f'More {n}', '2026-10-01T10:03:00Z') for n in range(80)]
        self.write('long', entries)
        sessions.index(self.root)
        newest = sessions.show(self.root, 'long', limit=50)
        self.assertEqual(len(newest['messages']), 50)
        self.assertGreater(newest['truncated'], 0)

        with patch.object(sessions, 'read_messages', side_effect=AssertionError('re-parsed')):
            self.assertEqual(sessions.show(self.root, 'long', limit=50)['messages'], newest['messages'])

        around = sessions.show(self.root, 'long', limit=50, around='hit')
        uuids = [m['uuid'] for m in around['messages']]
        self.assertIn('hit', uuids)
        self.assertEqual(around['focus'], 'hit')
        self.assertEqual(uuids.index('hit'), 40)
        self.assertEqual(len(uuids), 50)
        self.assertEqual(around['truncated'] + len(uuids) + around['later'], newest['truncated'] + len(newest['messages']))
        merged = sessions.show(self.root, 'long', limit=50, around='merged')
        self.assertEqual(merged['focus'], 'hit')
        self.assertIn('Grep', ' '.join(t for m in merged['messages'] if m['uuid'] == merged['focus'] for t in m['tools']))

    def test_registry_probes_dead_pids_before_reading_and_caches_live_json(self):
        registry = self.home / '.claude/sessions'
        registry.mkdir(parents=True)
        live = registry / f'{os.getpid()}.json'
        dead = registry / '999999.json'
        live.write_text(json.dumps({'pid': os.getpid(), 'sessionId': 'alive'}))
        dead.write_text(json.dumps({'pid': 999999, 'sessionId': 'stale'}))
        read = []
        real_open = open

        def checked_open(path, *args, **kwargs):
            self.assertNotEqual(path, dead)
            read.append(path)
            return real_open(path, *args, **kwargs)

        with patch.object(sessions, 'open', checked_open, create=True):
            self.assertEqual(list(sessions.running_claude()), [({'pid': os.getpid(), 'sessionId': 'alive'}, os.getpid())])
            self.assertEqual(len(list(sessions.running_claude())), 1)
            self.assertEqual(read, [live])
            live.write_text(json.dumps({'pid': os.getpid(), 'sessionId': 'changed'}))
            self.assertEqual([record['sessionId'] for record, _ in sessions.running_claude()], ['changed'])
            self.assertEqual(read, [live, live])

    def test_listening_only_inspects_descendants_and_skips_an_empty_set(self):
        with patch.object(sessions, 'PORTS', {'at': float('-inf'), 'found': {}}), patch.object(subprocess, 'run') as run:
            self.assertEqual(sessions.listening(set()), {})
            run.assert_not_called()
            run.return_value.stdout = 'p33\ncnode\nn*:3000\n'
            self.assertEqual(set(sessions.listening({34, 33})), {33})
            self.assertEqual(run.call_args.args[0], ['lsof', '-nP', '-a', '-p', '33,34', '-iTCP', '-sTCP:LISTEN', '-F', 'pcn'])

    def test_the_registry_never_takes_pid_0_or_1_for_a_running_session(self):
        registry = self.home / '.claude/sessions'
        registry.mkdir(parents=True)
        for pid, sid in [(0, 'group'), (1, 'launchd'), ('x', 'junk'), (os.getpid(), 'alive')]:
            (registry / f'{pid}.json').write_text(json.dumps({'pid': pid, 'sessionId': sid, 'status': 'busy', 'cwd': '/code/app'}))
        (registry / 'list.json').write_text('[1, 2]')
        self.assertEqual([(data['sessionId'], pid) for data, pid in sessions.running_claude()], [('alive', os.getpid())])
        self.assertEqual((sessions.claude_busy('group'), sessions.claude_busy('launchd'), sessions.claude_busy('alive')), (False, False, True))
        import cleanup
        self.assertEqual(cleanup.running_ids(), {'alive'})

    def test_an_odd_transcript_waits_until_it_changes_and_the_rest_are_indexed(self):
        self.write('older', [user('u1', 'The heron is indexed anyway', '2026-10-01T10:00:00Z')])
        old = time.time() - 60
        os.utime(self.project / 'older.jsonl', (old, old))
        self.write('odd', [user('o1', 'Before the odd line', '2026-10-02T10:00:00Z'),
                           {'type': 'assistant', 'uuid': 'o2', 'timestamp': '2026-10-02T10:01:00Z', 'message': 'not an object'}])
        self.assertEqual(sessions.index(self.root)['remaining'], 0)
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'heron')['sessions']], ['older'])
        with patch.object(sessions, 'index_claude', side_effect=AssertionError('retried')):
            self.assertEqual(sessions.index(self.root)['indexed'], 0)
        self.write('odd', [user('o3', 'A later line', '2026-10-02T10:02:00Z')], 'a')
        self.assertEqual(sessions.index(self.root)['indexed'], 1)
        self.write('older', [{'type': 'assistant', 'uuid': 'o4', 'timestamp': '2026-10-01T10:01:00Z', 'message': 'odd'}], 'a')
        self.assertEqual(sessions.index(self.root)['remaining'], 0)

    def test_a_transcript_rewritten_in_place_is_rebuilt_not_appended_to(self):
        self.write('r', [user('u1', 'First version', '2026-10-01T10:00:00Z')])
        sessions.index(self.root)
        self.assertEqual([m['text'] for m in sessions.show(self.root, 'r')['messages']], ['First version'])
        self.write('r', [user('u9', 'Second version, a little longer', '2026-10-01T10:00:00Z'),
                         user('u10', 'And another line', '2026-10-01T10:01:00Z')])
        self.assertEqual([m['text'] for m in sessions.show(self.root, 'r')['messages']],
                         ['Second version, a little longer', 'And another line'])
        self.write('r', [reply('a1', 'Appended', '2026-10-01T10:02:00Z')], mode='a')
        self.assertEqual(sessions.show(self.root, 'r')['messages'][-1]['text'], 'Appended')


    def test_a_reply_taken_back_leaves_and_what_follows_it_is_read(self):
        """Claude Code removes a reply it dropped and writes on from there; once the file had outgrown what was read, reading
        went on mid-line: the dropped reply stayed and the next lines were lost."""
        start = [user('u1', 'The heron question ' + 'x' * 600, '2026-10-01T10:00:00Z')]
        self.write('t', [*start, reply('a1', 'A dropped walrus', '2026-10-01T10:00:05Z')])
        sessions.index(self.root)
        self.assertEqual(len(sessions.show(self.root, 't')['messages']), 2)
        self.write('t', [*start, reply('a2', 'The full answer ' + 'y' * 200, '2026-10-01T10:00:09Z'), user('u2', 'The next question', '2026-10-01T10:01:00Z')])
        self.assertEqual([m['text'][:17].strip() for m in sessions.show(self.root, 't')['messages']], ['The heron questio', 'The full answer y', 'The next question'])
        sessions.index(self.root)
        self.assertEqual(sessions.search(self.root, 'walrus')['sessions'], [])
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'next')['sessions']], ['t'])

    def test_a_subagents_transcript_read_again_keeps_the_conversation_it_belongs_to(self):
        self.write('p', [user('u1', 'The heron question', '2026-10-01T10:00:00Z')])
        agent = self.project / 'p/subagents/agent-a1.jsonl'
        agent.parent.mkdir(parents=True)
        for text in ('Look at every walrus there is', 'Look'):
            agent.write_text(json.dumps(user('s1', text, '2026-10-01T10:00:02Z', isSidechain=True)) + '\n')
            sessions.index(self.root)
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'heron')['sessions']], ['p'])
        self.assertEqual(sessions.search(self.root, 'walrus')['sessions'], [])

    def test_a_subagents_transcript_that_cant_be_read_again_leaves_the_conversation_as_it_was(self):
        """The index was put back, but the conversation's own file was read again on top of it: every prompt counted twice."""
        self.write('p', [user('u1', 'The heron question', '2026-10-01T10:00:00Z')])
        agent = self.project / 'p/subagents/agent-a1.jsonl'
        agent.parent.mkdir(parents=True)
        agent.write_text(json.dumps(user('s1', 'Look at every walrus there is', '2026-10-01T10:00:02Z', isSidechain=True)) + '\n')
        sessions.index(self.root)
        rows = lambda: [tuple(row) for row in sessions.connect(self.root).execute("SELECT id, prompts, messages FROM sessions")]
        before = rows()
        agent.write_text(json.dumps({'type': 'assistant', 'message': 'x', 'sessionId': 'p', 'timestamp': '2026-10-01T10:00:03Z'}) + '\n')
        sessions.index(self.root)
        self.assertEqual(rows(), before)

    def test_an_index_from_before_reads_what_it_passed_over(self):
        self.write('whole', [user('u1', 'The heron question', '2026-10-01T10:00:00Z')])
        self.write('missed', [user('u2', 'The ibis question', '2026-10-01T10:00:00Z')])
        self.write('parent', [user('u3', 'The crane question', '2026-10-01T10:00:00Z')])
        sessions.index(self.root)
        db = sessions.connect(self.root)
        for session in ('missed', 'parent'):
            sessions.delete_rows(db, session)
        db.execute("DELETE FROM sessions WHERE id='missed'")
        db.execute("UPDATE files SET session=NULL WHERE session='missed'")
        db.execute("UPDATE sessions SET prompts=0, messages=0 WHERE id='parent'")
        db.execute('PRAGMA user_version=9')
        db.commit()
        db.close()
        self.assertEqual(sessions.index(self.root)['indexed'], 2)
        self.assertEqual([len(sessions.search(self.root, word)['sessions']) for word in ('heron', 'ibis', 'crane')], [1, 1, 1])

    def test_half_an_emoji_does_not_hide_a_conversation(self):
        """Claude Code cuts text by UTF-16 units; SQLite refuses the half left at the cut, and the whole file was passed over."""
        self.write('e', [user('u1', 'The heron \ud83d', '2026-10-01T10:00:00Z'), user('u2', 'A whole one \U0001f600', '2026-10-01T10:01:00Z')])
        sessions.index(self.root)
        self.assertEqual([s['id'] for s in sessions.search(self.root, 'heron')['sessions']], ['e'])
        self.assertEqual([m['text'] for m in sessions.show(self.root, 'e')['messages']], ['The heron \ufffd', 'A whole one \U0001f600'])
        # Codex keeps a tool's arguments as JSON inside JSON.
        self.assertEqual(sessions.codex_arguments(json.dumps({'command': 'echo \ud83d'})), {'command': 'echo \ufffd'})


class RenameLiveTests(unittest.TestCase):
    """A rename reaches a running Claude through the inbox socket its registry names; a fake inbox stands in."""

    def setUp(self):
        # A Unix socket path is capped near 104 bytes, past the length of a macOS temporary folder.
        self.temp = tempfile.mkdtemp(prefix='sa-', dir='/tmp')
        self.addCleanup(shutil.rmtree, self.temp, True)
        self.home = Path(self.temp) / 'h'
        self.registry = self.home / '.claude/sessions'
        self.registry.mkdir(parents=True)
        home = patch.object(Path, 'home', return_value=self.home); home.start(); self.addCleanup(home.stop)

    def record(self, sid, pid=None, sock=None, key=None):
        pid = pid or os.getpid()
        data = {'pid': pid, 'sessionId': sid, 'name': 'old', **({'messagingSocketPath': sock} if sock else {})}
        (self.registry / f'{pid}.json').write_text(json.dumps(data))
        if key:
            name = f'{pid}.{hashlib.sha256(sock.encode()).hexdigest()}.key'
            (self.registry / name).write_text(json.dumps({'peerToken': key, 'pidDomain': 'darwin'}))

    def inbox(self):
        """Listens like Claude: reads lines until the sender closes, then closes its end."""
        path = os.path.join(self.temp, 'in.sock')
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(path)
        server.listen(1)
        self.addCleanup(server.close)
        got = []

        def serve():
            connection, _ = server.accept()
            data = b''
            while chunk := connection.recv(4096):
                data += chunk
            got.extend(json.loads(line) for line in data.decode().splitlines() if line.strip())
            connection.close()
        thread = threading.Thread(target=serve, daemon=True)
        thread.start()
        return path, got, thread

    def test_a_live_session_gets_the_auth_line_and_a_rename_bound_to_its_conversation(self):
        path, got, thread = self.inbox()
        self.record('s1', sock=path, key='tok')
        self.assertEqual(sessions.rename_live('s1', '  Fix the\n gauge  '), {'renamed': True})
        thread.join(2)
        self.assertEqual(got, [{'type': 'auth', 'token': 'tok'},
                               {'type': 'control', 'action': 'rename', 'name': 'Fix the gauge', 'session_id': 's1'}])

    def test_the_bridge_command_takes_a_title_that_starts_with_a_dash(self):
        # The app's own request, through `sessions serve`: Python 3.9's plain parse_args rejects its `--`.
        path, got, thread = self.inbox()
        self.record('s1', sock=path)
        bridge = Path(__file__).parents[1] / 'sidea_bridge.py'
        request = json.dumps({'id': 1, 'args': ['rename', '--name=-v2 plan', '--', 's1']}) + '\n'
        done = subprocess.run([sys.executable, str(bridge), '--root', os.path.join(self.temp, 'root'), 'sessions', 'serve'],
                              input=request, env={**os.environ, 'HOME': str(self.home)}, capture_output=True, text=True, timeout=20, check=False)
        self.assertEqual(json.loads(done.stdout.splitlines()[0]).get('result'), {'renamed': True}, done.stdout + done.stderr)
        thread.join(2)
        self.assertEqual(got[-1]['name'], '-v2 plan')

    def test_without_a_published_key_it_sends_the_rename_alone(self):
        path, got, thread = self.inbox()
        self.record('s1', sock=path)
        self.assertTrue(sessions.rename_live('s1', 'Title')['renamed'])
        thread.join(2)
        self.assertEqual([line['type'] for line in got], ['control'])

    def test_falls_back_when_there_is_no_inbox_to_reach(self):
        self.record('old')
        self.assertEqual(sessions.rename_live('old', 'Title'), {'renamed': False, 'reason': 'no-inbox'})
        self.assertEqual(sessions.rename_live('codex-thread', 'Title'), {'renamed': False, 'reason': 'not-running'})
        self.assertEqual(sessions.rename_live('old', '   '), {'renamed': False, 'reason': 'empty'})

    def test_a_record_of_a_dead_process_is_not_running(self):
        dead = subprocess.Popen(['true'])
        dead.wait()
        self.record('gone', pid=dead.pid, sock=os.path.join(self.temp, 'gone.sock'))
        self.assertEqual(sessions.rename_live('gone', 'Title')['reason'], 'not-running')

    def test_refuses_a_path_that_is_not_a_socket_and_a_socket_nobody_answers(self):
        plain = os.path.join(self.temp, 'plain.sock')
        Path(plain).write_text('')
        self.record('s1', sock=plain)
        self.assertEqual(sessions.rename_live('s1', 'Title')['reason'], 'no-inbox')
        stale = os.path.join(self.temp, 'stale.sock')
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(stale)
        listener.close()
        self.record('s1', sock=stale)
        self.assertEqual(sessions.rename_live('s1', 'Title')['reason'], 'unreachable')
