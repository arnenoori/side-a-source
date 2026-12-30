import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

BRIDGE = Path(__file__).parents[1]
sys.path.insert(0, str(BRIDGE))
SPEC = importlib.util.spec_from_file_location('sidea_cli', BRIDGE / 'sidea_cli.py')
cli = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cli)

LAUNCHER = BRIDGE.parent / 'scripts' / 'sidea'

LIVE = [
    {'id': 'aaaa1111-claude', 'pid': 4101, 'agent': 'claude', 'status': 'busy', 'cwd': '/Users/you/code/app', 'name': None,
     'title': 'Fix the login', 'since': 1_700_000_000, 'activity': 'Running tests', 'flag': None,
     'ports': [{'port': 5173, 'pid': 4150, 'command': 'node', 'started': 1_700_000_100},
               {'port': 3000, 'pid': 4151, 'command': 'node', 'started': 1_700_000_200}]},
    {'id': 'bbbb2222-codex', 'pid': 4202, 'agent': 'codex', 'status': 'waiting', 'cwd': '/Users/you/code/site',
     'waitingFor': 'approve a command', 'since': 1_700_000_050, 'ports': []},
    {'id': 'aaaa3333-claude', 'pid': 4303, 'agent': 'claude', 'status': 'idle', 'cwd': '/Users/alex/notes', 'since': 1_700_000_010},
]


class SideaCLITests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name) / 'Side A'
        self.root.mkdir(mode=0o700)
        patcher = patch.object(cli, 'live_sessions', lambda root: [dict(row) for row in LIVE])
        patcher.start()
        self.addCleanup(patcher.stop)

    def tearDown(self):
        self.temp.cleanup()

    def run_cli(self, *args, code=0):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = cli.main(['--root', str(self.root), *args])
        self.assertEqual(status, code, out.getvalue() + err.getvalue())
        return out.getvalue(), err.getvalue()

    def json_cli(self, *args, code=0):
        out, _ = self.run_cli(*args, '--json', code=code)
        return json.loads(out)

    def meta(self):
        return json.loads((self.root / 'remote' / 'session-meta.json').read_text())

    def mode(self, path):
        return stat.S_IMODE(path.stat().st_mode)

    # Skill

    def test_skill_names_the_version_and_every_command(self):
        out, _ = self.run_cli('skills', 'get', 'sidea-cli')
        self.assertTrue(out.startswith('---\nname: sidea-cli\n'))
        self.assertIn(f'Side A {cli.version()}', out)
        for words in ('--json', 'session checkpoint', 'sessions list', 'sessions ports', 'session mail', 'quick-commands', 'doctor'):
            self.assertIn(words, out)
        found = self.json_cli('skills', 'get', 'sidea-cli')
        self.assertEqual(found['name'], 'sidea-cli')
        self.assertEqual(found['version'], cli.version())
        self.assertEqual(self.json_cli('skills', 'list')['skills'][0]['name'], 'sidea-cli')
        self.assertIn('error', self.json_cli('skills', 'get', 'nothing', code=1))

    def test_version_comes_from_the_checkouts_info_plist(self):
        self.assertRegex(cli.version(), r'^\d+\.\d+\.\d+$')

    # Sessions

    def test_a_name_with_an_escape_sequence_is_written_out(self):
        rows=[{**LIVE[0],'cwd':'/Users/you/code/api \x1b]52;c;aGk=\x07 \u202e Été 👩‍💻'}]
        with patch.object(cli,'live_sessions',lambda root:[dict(row) for row in rows]):
            text,_=self.run_cli('sessions','list')
            self.assertIn('\u27e6U+001B\u27e7]52;c;aGk=\u27e6U+0007\u27e7',text); self.assertIn('\u27e6U+202E\u27e7 Été 👩‍💻',text)
            for character in '\x1b\x07\u202e': self.assertNotIn(character,text)
        _,error=self.run_cli('sessions','show','no\x1b[2Jpe',code=1); self.assertNotIn('\x1b',error)

    def test_list_enriches_live_sessions_with_checkpoint_and_parent(self):
        self.run_cli('session', 'checkpoint', 'aaaa1111-claude', 'Tests green')
        self.run_cli('session', 'parent', 'aaaa3333-claude', 'aaaa1111-claude')
        rows = {row['id']: row for row in self.json_cli('sessions', 'list')['sessions']}
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows['aaaa1111-claude']['checkpoint'], 'Tests green')
        self.assertEqual(rows['aaaa1111-claude']['ports'], [3000, 5173])
        self.assertEqual(rows['aaaa1111-claude']['project'], 'app')
        self.assertEqual(rows['aaaa3333-claude']['parentSessionID'], 'aaaa1111-claude')
        self.assertIsNone(rows['bbbb2222-codex']['checkpoint'])

    def test_list_filters_by_status_project_and_agent(self):
        ids = lambda *args: [row['id'] for row in self.json_cli('sessions', 'list', *args)['sessions']]
        self.assertEqual(ids('--status', 'busy'), ['aaaa1111-claude'])
        self.assertEqual(ids('--status', 'busy,waiting'), ['aaaa1111-claude', 'bbbb2222-codex'])
        self.assertEqual(ids('--status', 'idle', '--status', 'waiting'), ['bbbb2222-codex', 'aaaa3333-claude'])
        self.assertEqual(ids('--project', 'SITE'), ['bbbb2222-codex'])
        self.assertEqual(ids('--project', 'alex'), ['aaaa3333-claude'])
        self.assertEqual(ids('--agent', 'codex'), ['bbbb2222-codex'])
        self.assertIn('Unknown status', self.json_cli('sessions', 'list', '--status', 'sleeping', code=1)['error'])
        out, _ = self.run_cli('sessions', 'list', '--status', 'finished')
        self.assertEqual(out.strip(), 'No live sessions.')

    def test_show_finds_by_id_pid_or_prefix(self):
        self.run_cli('session', 'parent', 'aaaa3333-claude', 'aaaa1111-claude')
        found = self.json_cli('sessions', 'show', '4101')['session']
        self.assertEqual(found['id'], 'aaaa1111-claude')
        self.assertTrue(found['live'])
        self.assertEqual(found['children'], ['aaaa3333-claude'])
        self.assertEqual([p['port'] for p in found['ports']], [5173, 3000])
        self.assertEqual(self.json_cli('sessions', 'show', 'bbbb')['session']['id'], 'bbbb2222-codex')
        self.assertIn('matches 2 sessions', self.json_cli('sessions', 'show', 'aaaa', code=1)['error'])
        self.assertIn('No live session', self.json_cli('sessions', 'show', 'zzzz', code=1)['error'])
        out, _ = self.run_cli('sessions', 'show', 'aaaa1111-claude')
        self.assertIn('port: 5173 (node, pid 4150)', out)

    def test_show_a_session_that_ended_still_has_its_checkpoint(self):
        self.run_cli('session', 'checkpoint', 'gone-session', 'Shipped')
        found = self.json_cli('sessions', 'show', 'gone-session')['session']
        self.assertEqual(found, {'id': 'gone-session', 'live': False, 'checkpoint': 'Shipped', 'parentSessionID': None, 'muted': False, 'ports': []})

    def test_self_is_the_live_session_in_this_process_ancestry(self):
        with patch.object(cli, 'ancestors', lambda pid: [pid, 999, 4202, 1]):
            self.assertEqual(self.json_cli('sessions', 'show', 'self')['session']['id'], 'bbbb2222-codex')
            self.assertEqual(self.json_cli('session', 'checkpoint', 'self', 'Reviewing')['id'], 'bbbb2222-codex')
        self.assertEqual(self.meta()['bbbb2222-codex']['checkpoint'], 'Reviewing')
        with patch.object(cli, 'ancestors', lambda pid: [pid, 1]):
            self.assertIn('isn\'t running inside', self.json_cli('sessions', 'ports', 'self', code=1)['error'])

    def test_ports_for_one_session_or_all(self):
        found = self.json_cli('sessions', 'ports', 'aaaa1111-claude')['ports']
        self.assertEqual([p['port'] for p in found], [3000, 5173])
        self.assertEqual(found[0]['url'], 'http://localhost:3000')
        self.assertEqual(found[0]['session'], 'aaaa1111-claude')
        self.assertEqual(self.json_cli('sessions', 'ports', 'bbbb2222-codex')['ports'], [])
        self.assertEqual(len(self.json_cli('sessions', 'ports', '--all')['ports']), 2)
        self.assertIn('--all', self.json_cli('sessions', 'ports', code=1)['error'])
        out, _ = self.run_cli('sessions', 'ports', 'bbbb2222-codex')
        self.assertEqual(out.strip(), 'No listening ports.')

    # Checkpoints

    def test_checkpoint_writes_the_session_meta_store_shape_privately(self):
        result = self.json_cli('session', 'checkpoint', 'aaaa1111-claude', 'Wiring the settings pane')
        self.assertEqual(result, {'id': 'aaaa1111-claude', 'checkpoint': 'Wiring the settings pane'})
        entry = self.meta()['aaaa1111-claude']
        self.assertEqual(set(entry), {'checkpoint', 'muted', 'updatedAt'})
        self.assertIs(entry['muted'], False)
        self.assertIsInstance(entry['updatedAt'], float)
        self.assertEqual(self.mode(self.root / 'remote' / 'session-meta.json'), 0o600)

    def test_checkpoint_is_one_line_capped_and_redacted(self):
        text = 'line one\nline two  key sk-' + 'a' * 30 + ' gh ghp_' + 'b' * 30 + ' sa1_' + 'c' * 20 + ' Authorization: Bearer ' + 'd' * 40
        saved = self.json_cli('session', 'checkpoint', 'aaaa1111-claude', text)['checkpoint']
        self.assertNotIn('\n', saved)
        for secret in ('a' * 30, 'b' * 30, 'c' * 20, 'd' * 40):
            self.assertNotIn(secret, saved)
        self.assertIn('[redacted]', saved)
        self.assertTrue(saved.startswith('line one line two'))
        self.assertEqual(cli.redact('Bearer ' + 'e' * 20), 'Bearer [redacted]')
        long = self.json_cli('session', 'checkpoint', 'aaaa1111-claude', 'x' * 400)['checkpoint']
        self.assertEqual(len(long), cli.MAX_CHECKPOINT_CHARS)

    def test_redacts_the_shapes_redact_swift_does(self):
        secret = 'hunter2hunter2'
        for text in (f'DB_PASSWORD={secret}', f'AWS_SECRET_ACCESS_KEY={secret}', f'db.password={secret}', f'redis://:{secret}@h/0', f'db_secret:\n  password: {secret}',
                     f'https://{secret}:@github.com/x', f'\u5bc6\u7801token={secret}', '{\\"password\\":\\"' + secret + '\\"}'):
            redacted = cli.redact(text)
            self.assertNotIn(secret, redacted)
            self.assertIn('[redacted]', redacted)
        begin, end = '-----BEGIN PRIVATE KEY-----', '-----END PRIVATE KEY-----'
        self.assertEqual(cli.redact(f'PRIVATE_KEY="{begin}\nlQOYBF0123456789\n{end}"'), 'PRIVATE_KEY="[redacted]"')
        for kept in ('max_tokens: 200000', 'tokens=213456', 'http://127.0.0.1:8787/v1/state?at=you@example.com', 'no_password_needed'):
            self.assertEqual(cli.redact(kept), kept)

    def test_clearing_the_last_field_drops_the_entry_and_keeps_others(self):
        self.run_cli('session', 'checkpoint', 'aaaa1111-claude', 'Step one')
        self.run_cli('session', 'parent', 'aaaa1111-claude', 'bbbb2222-codex')
        self.json_cli('session', 'checkpoint', 'aaaa1111-claude', '--clear')
        self.assertEqual(self.meta()['aaaa1111-claude'].get('parentSessionID'), 'bbbb2222-codex')
        self.assertNotIn('checkpoint', self.meta()['aaaa1111-claude'])
        self.json_cli('session', 'parent', 'aaaa1111-claude', '--clear')
        self.assertEqual(self.meta(), {})

    def test_checkpoint_keeps_fields_the_app_wrote(self):
        path = self.root / 'remote' / 'session-meta.json'
        path.parent.mkdir(mode=0o700)
        path.write_text(json.dumps({'aaaa1111-claude': {'lastReadAt': 1_700_000_500.5, 'muted': True, 'updatedAt': 1}}))
        self.run_cli('session', 'checkpoint', 'aaaa1111-claude', 'Tests green')
        entry = self.meta()['aaaa1111-claude']
        self.assertEqual((entry['lastReadAt'], entry['muted'], entry['checkpoint']), (1_700_000_500.5, True, 'Tests green'))
        self.assertGreater(entry['updatedAt'], 1)

    def test_meta_keeps_only_the_newest_entries(self):
        full = {f'session-{index}': {'checkpoint': 'x', 'muted': False, 'updatedAt': float(index)} for index in range(cli.MAX_META_ENTRIES)}
        path = self.root / 'remote' / 'session-meta.json'
        path.parent.mkdir()
        path.write_text(json.dumps(full))
        cli.set_checkpoint(self.root, 'one-more', 'x', now=float(cli.MAX_META_ENTRIES))
        self.assertEqual(set(self.meta()), set(full) - {'session-0'} | {'one-more'})

    def test_checkpoint_arguments_are_checked(self):
        self.assertIn('--clear', self.json_cli('session', 'checkpoint', 'aaaa1111-claude', code=1)['error'])
        self.assertIn('--clear', self.json_cli('session', 'checkpoint', 'aaaa1111-claude', 'x', '--clear', code=1)['error'])
        self.assertIn('empty', self.json_cli('session', 'checkpoint', 'aaaa1111-claude', '  \n ', code=1)['error'])
        self.assertIn('No live session has pid', self.json_cli('session', 'checkpoint', '9999', 'x', code=1)['error'])
        self.assertFalse((self.root / 'remote' / 'session-meta.json').exists())

    def test_an_unreadable_meta_file_is_left_alone(self):
        path = self.root / 'remote' / 'session-meta.json'
        path.parent.mkdir(mode=0o700)
        path.write_text('{not json')
        self.assertIn('unreadable', self.json_cli('session', 'checkpoint', 'aaaa1111-claude', 'x', code=1)['error'])
        self.assertEqual(path.read_text(), '{not json')

    # Parents

    def test_parent_refuses_itself_and_cycles(self):
        self.assertIn('own parent', self.json_cli('session', 'parent', 'aaaa1111-claude', 'aaaa1111-claude', code=1)['error'])
        self.json_cli('session', 'parent', 'aaaa1111-claude', 'bbbb2222-codex')
        self.json_cli('session', 'parent', 'bbbb2222-codex', 'aaaa3333-claude')
        self.assertIn('cycle', self.json_cli('session', 'parent', 'aaaa3333-claude', 'aaaa1111-claude', code=1)['error'])
        self.assertNotIn('aaaa3333-claude', self.meta())
        self.assertIn('--clear', self.json_cli('session', 'parent', 'aaaa1111-claude', code=1)['error'])

    def test_parent_by_pid_stores_the_id(self):
        self.json_cli('session', 'parent', '4303', '4101')
        self.assertEqual(self.meta()['aaaa3333-claude']['parentSessionID'], 'aaaa1111-claude')

    # Mail

    def mail_file(self, pid=4101):
        return self.root / 'runtime' / 'mail' / f'{pid}.json'

    def test_note_and_stop_write_private_mail(self):
        result = self.json_cli('session', 'mail', '--pid', '4101', '--note', ' check the logs ')
        self.assertEqual(result['mail']['kind'], 'note')
        self.assertEqual(json.loads(self.mail_file().read_text()), {'kind': 'note', 'text': 'check the logs'})
        self.assertEqual(self.mode(self.mail_file()), 0o600)
        self.assertEqual(self.mode(self.mail_file().parent), 0o700)
        self.json_cli('session', 'mail', '--pid', '4101', '--stop')
        self.assertEqual(json.loads(self.mail_file().read_text()), {'kind': 'stop'})
        self.assertEqual(sorted(p.name for p in self.mail_file().parent.iterdir()), ['4101.json'])

    def test_a_second_note_joins_an_unread_one(self):
        self.json_cli('session', 'mail', '--pid', '4101', '--note', 'first')
        self.json_cli('session', 'mail', '--pid', '4101', '--note', 'second')
        self.assertEqual(json.loads(self.mail_file().read_text()), {'kind': 'note', 'text': 'first\n\nsecond'})
        self.assertFalse(self.mail_file().with_name('4101.json.joining').exists())

    def test_a_note_waits_behind_a_stop_until_its_hold_is_over(self):
        self.json_cli('session', 'mail', '--pid', '4101', '--stop')
        self.assertIn('stop is waiting', self.json_cli('session', 'mail', '--pid', '4101', '--note', 'later', code=1)['error'])
        self.mail_file().write_text(json.dumps({'kind': 'stop', 'since': 1_000.0}))
        with self.assertRaises(cli.CLIError):
            cli.leave_mail(self.root, 4101, 'note', 'too soon', now=1_000.0 + cli.STOP_HOLD - 1)
        cli.leave_mail(self.root, 4101, 'note', 'now', now=1_000.0 + cli.STOP_HOLD + 1)
        self.assertEqual(json.loads(self.mail_file().read_text()), {'kind': 'note', 'text': 'now'})

    def test_mail_arguments_are_checked(self):
        self.assertIn('empty', self.json_cli('session', 'mail', '--pid', '4101', '--note', '   ', code=1)['error'])
        self.assertIn('--pid', self.json_cli('session', 'mail', '--pid', '1', '--stop', code=1)['error'])
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            cli.main(['--root', str(self.root), 'session', 'mail', '--pid', '4101', '--note', 'x', '--stop'])
        self.assertFalse(self.mail_file().exists())

    # Quick Commands

    def commands(self):
        return json.loads((self.root / 'quick-commands.json').read_text())

    def test_add_writes_the_quick_commands_store_shape(self):
        added = self.json_cli('quick-commands', 'add', '--label', 'Run tests', '--text', 'run the tests and fix what fails')['command']
        self.assertRegex(added['id'], r'^[0-9A-F-]{36}$')
        self.assertEqual(self.commands(), [{'id': added['id'], 'label': 'Run tests', 'text': 'run the tests and fix what fails',
                                            'kind': 'prompt', 'scope': 'global', 'submitImmediately': False}])
        self.assertEqual(self.mode(self.root / 'quick-commands.json'), 0o600)
        scoped = self.json_cli('quick-commands', 'add', '--label', 'Deploy', '--text', 'make deploy', '--kind', 'shell',
                               '--project', 'app', '--agent', 'codex', '--submit')['command']
        self.assertEqual({k: scoped[k] for k in ('kind', 'scope', 'project', 'agent', 'submitImmediately')},
                         {'kind': 'shell', 'scope': 'project', 'project': 'app', 'agent': 'codex', 'submitImmediately': True})

    def test_list_filters_to_global_and_this_projects_commands(self):
        self.json_cli('quick-commands', 'add', '--label', 'Zed global', '--text', 'a')
        self.json_cli('quick-commands', 'add', '--label', 'For app', '--text', 'b', '--scope', 'project', '--project', 'App')
        self.json_cli('quick-commands', 'add', '--label', 'For site', '--text', 'c', '--project', 'site')
        labels = lambda *args: [c['label'] for c in self.json_cli('quick-commands', 'list', *args)['commands']]
        self.assertEqual(labels('--project', 'app'), ['For app', 'Zed global'])
        self.assertEqual(labels(), ['For app', 'For site', 'Zed global'])
        self.assertEqual(labels('--project', 'other'), ['Zed global'])

    def test_remove_by_id_keeps_the_rest_and_fields_the_app_wrote(self):
        (self.root / 'quick-commands.json').write_text(json.dumps([
            {'id': 'keep', 'label': 'Keep', 'text': 't', 'kind': 'prompt', 'scope': 'global', 'submitImmediately': False, 'future': 1},
            {'id': 'drop', 'label': 'Drop', 'text': 't', 'kind': 'prompt', 'scope': 'global', 'submitImmediately': False}]))
        self.assertEqual(self.json_cli('quick-commands', 'remove', 'drop')['removed']['label'], 'Drop')
        self.assertEqual([c['id'] for c in self.commands()], ['keep'])
        self.assertEqual(self.commands()[0]['future'], 1)
        self.assertIn('No Quick Command', self.json_cli('quick-commands', 'remove', 'drop', code=1)['error'])

    def test_add_enforces_the_stores_limits(self):
        error = lambda *args: self.json_cli('quick-commands', 'add', *args, code=1)['error']
        self.assertIn('label', error('--label', 'x' * 81, '--text', 't'))
        self.assertIn('text', error('--label', 'l', '--text', 'x' * 4001))
        self.assertIn('label and text', error('--label', ' ', '--text', 't'))
        self.assertIn('--project', error('--label', 'l', '--text', 't', '--scope', 'project'))
        self.assertIn('control', error('--label', 'l', '--text', 'echo a\necho b', '--kind', 'shell'))
        (self.root / 'quick-commands.json').write_text(json.dumps([{'id': str(i), 'label': 'l', 'text': 't'} for i in range(cli.MAX_COMMANDS)]))
        self.assertIn('at most', error('--label', 'l', '--text', 't'))

    # Doctor

    def test_doctor_reports_tools_and_the_data_folder(self):
        tools = {'tmux': '/opt/homebrew/bin/tmux', 'gh': None, 'claude': '/Users/you/.local/bin/claude', 'codex': None}
        with patch.object(cli, 'find_tool', lambda name: tools[name]):
            found = self.json_cli('doctor')
            self.assertTrue(found['ok'])
            checks = {check['name']: check for check in found['checks']}
            self.assertEqual(set(checks), {'python3', 'tmux', 'gh', 'claude', 'codex', 'data'})
            self.assertFalse(checks['gh']['ok'])
            self.assertTrue(checks['data']['ok'])
            (self.root / 'quick-commands.json').write_text('{}')
            found = self.json_cli('doctor', code=1)
            self.assertFalse(found['ok'])
            self.assertIn('unexpected shape', {c['name']: c for c in found['checks']}['data']['detail'])

    def test_doctor_fails_without_an_agent_or_a_data_folder(self):
        with patch.object(cli, 'find_tool', lambda name: None):
            self.assertFalse(self.json_cli('doctor', code=1)['ok'])
        missing = Path(self.temp.name) / 'missing'
        with patch.object(cli, 'find_tool', lambda name: '/usr/bin/true'):
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(cli.main(['doctor', '--root', str(missing)]), 1)
            self.assertIn('no  data', out.getvalue())

    # Command line

    def test_json_and_root_go_before_or_after_the_command(self):
        self.json_cli('session', 'checkpoint', 'aaaa1111-claude', 'Here')
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            cli.main(['--json', '--root', str(self.root), 'sessions', 'show', 'aaaa1111-claude'])
        self.assertEqual(json.loads(out.getvalue())['session']['checkpoint'], 'Here')

    def test_root_defaults_to_side_a_root(self):
        with patch.dict(os.environ, {'SIDE_A_ROOT': str(self.root)}):
            self.assertEqual(cli.default_root(), self.root)
        with patch.dict(os.environ, {}, clear=True), patch.object(cli.hostos, 'LINUX', False):
            self.assertEqual(cli.default_root(), Path.home() / 'Library/Application Support/SideA')

    def test_text_errors_go_to_stderr(self):
        out, err = self.run_cli('sessions', 'show', 'zzzz', code=1)
        self.assertEqual(out, '')
        self.assertIn('sidea: No live session', err)


class LauncherTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name) / 'root'
        self.env = {**os.environ, 'SIDE_A_ROOT': str(self.root)}

    def tearDown(self):
        self.temp.cleanup()

    def test_launcher_runs_the_cli_through_a_symlink(self):
        link = Path(self.temp.name) / 'bin' / 'sidea'
        link.parent.mkdir()
        link.symlink_to(LAUNCHER)
        result = subprocess.run([str(link), '--json', 'quick-commands', 'add', '--label', 'Hi', '--text', 'say hi'],
                                capture_output=True, text=True, env=self.env, timeout=30, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)['command']['label'], 'Hi')
        self.assertTrue((self.root / 'quick-commands.json').exists())


if __name__ == '__main__':
    unittest.main()
