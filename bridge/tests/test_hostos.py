import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parents[1]))
import hostos


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).parents[1] / f'{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SharedFileTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.folder = Path(self.temp.name)
        self.path = self.folder / 'private' / 'state'

    def test_atomic_writes_are_private_before_publication_and_use_the_target_directory(self):
        replace = os.replace

        def publish(source, target):
            source = Path(source)
            self.assertEqual(source.parent, self.path.parent)
            self.assertEqual(source.stat().st_mode & 0o777, 0o600)
            self.assertEqual(self.path.read_bytes(), b'old')
            replace(source, target)

        hostos.atomic_write_bytes(self.path, b'old')
        with patch.object(hostos.os, 'replace', side_effect=publish):
            hostos.atomic_write_bytes(self.path, b'new\x00')
        self.assertEqual(self.path.read_bytes(), b'new\x00')
        self.assertEqual(self.path.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_text_and_json_preserve_utf8_and_serialization_options(self):
        hostos.atomic_write_text(self.path, 'café\n', mode=0o700)
        self.assertEqual(self.path.read_bytes(), 'café\n'.encode())
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o700)
        hostos.atomic_write_json(self.path, {'name': 'café'}, separators=(',', ':'), ensure_ascii=False)
        self.assertEqual(self.path.read_bytes(), '{"name":"café"}'.encode())
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)

    def test_failed_stream_write_does_not_publish_and_removes_the_temporary_file(self):
        hostos.atomic_write_bytes(self.path, b'old')
        with self.assertRaisesRegex(OSError, 'write failed'):
            with hostos.atomic_writer(self.path) as stream:
                stream.write(b'partial')
                self.assertEqual(os.fstat(stream.fileno()).st_mode & 0o777, 0o600)
                raise OSError('write failed')
        self.assertTrue(stream.closed)
        self.assertEqual(self.path.read_bytes(), b'old')
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_permission_or_replace_failure_preserves_the_target_and_cleans_up(self):
        hostos.atomic_write_bytes(self.path, b'old')
        for operation in ('fchmod', 'replace'):
            with self.subTest(operation=operation):
                with patch.object(hostos.os, operation, side_effect=OSError(operation)), self.assertRaises(OSError):
                    hostos.atomic_write_text(self.path, 'new')
                self.assertEqual(self.path.read_bytes(), b'old')
                self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_writers_to_the_same_target_have_distinct_temporary_files(self):
        with hostos.atomic_writer(self.path) as first:
            first.write(b'first')
            with hostos.atomic_writer(self.path) as second:
                second.write(b'second')
                self.assertEqual(len(list(self.path.parent.iterdir())), 2)
            self.assertEqual(self.path.read_bytes(), b'second')
        self.assertEqual(self.path.read_bytes(), b'first')
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_read_json_defaults_only_for_missing_files(self):
        default = {}
        self.assertIsNone(hostos.read_json(self.path))
        self.assertIs(hostos.read_json(self.path, default), default)
        hostos.atomic_write_json(self.path, ['café', None])
        self.assertEqual(hostos.read_json(str(self.path)), ['café', None])
        self.path.write_text('{broken')
        with self.assertRaises(json.JSONDecodeError):
            hostos.read_json(self.path, default)
        with patch.object(Path, 'read_text', side_effect=PermissionError):
            with self.assertRaises(PermissionError):
                hostos.read_json(self.path, default)

    def test_codex_home_respects_overrides_except_for_the_default_login_home(self):
        home = self.folder / 'home'
        override = self.folder / 'profile'
        with patch.object(Path, 'home', return_value=home), patch.dict(os.environ):
            os.environ.pop('CODEX_HOME', None)
            self.assertEqual(hostos.codex_home(), home / '.codex')
            os.environ['CODEX_HOME'] = ''
            self.assertEqual(hostos.codex_home(), home / '.codex')
            os.environ['CODEX_HOME'] = str(override)
            self.assertEqual(hostos.codex_home(), override)
            self.assertEqual(hostos.codex_home(use_environment=False), home / '.codex')


class ClaudeFoldersTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name) / 'home'
        self.account = Path(self.temp.name) / 'accounts' / 'work'
        (self.account / 'sessions').mkdir(parents=True)
        (self.account / 'projects' / '-code-app').mkdir(parents=True)
        (self.home / '.claude' / 'sessions').mkdir(parents=True)
        self.list = Path(self.temp.name) / 'dirs.json'
        self.list.write_text(json.dumps([str(self.account), 'relative/ignored', 7]))
        env = patch.dict(os.environ, {'HOME': str(self.home), 'SIDEAD_CLAUDE_DIRS_FILE': str(self.list)})
        env.start()
        self.addCleanup(env.stop)

    def test_the_default_folder_comes_first_and_the_listed_ones_follow_without_junk(self):
        self.assertEqual(hostos.claude_dirs(), [self.home / '.claude', self.account])

    def test_without_a_list_only_the_default_folder_is_read(self):
        os.environ.pop('SIDEAD_CLAUDE_DIRS_FILE')
        self.assertEqual(hostos.claude_dirs(), [self.home / '.claude'])
        os.environ['SIDEAD_CLAUDE_DIRS_FILE'] = str(self.list) + '.missing'
        self.assertEqual(hostos.claude_dirs(), [self.home / '.claude'])

    def test_a_session_running_under_another_accounts_folder_is_live_and_its_transcript_is_found(self):
        sessions = load('sessions')
        (self.account / 'sessions' / f'{os.getpid()}.json').write_text(json.dumps({'pid': os.getpid(), 'sessionId': 'abc-123', 'cwd': '/code/app'}))
        (self.account / 'projects' / '-code-app' / 'abc-123.jsonl').write_text('{}\n')
        self.assertEqual([data['sessionId'] for data, _ in sessions.running_claude()], ['abc-123'])
        self.assertEqual(sessions.claude_transcript('abc-123'), self.account / 'projects' / '-code-app' / 'abc-123.jsonl')
        self.assertIn(self.account / 'projects' / '-code-app' / 'abc-123.jsonl', list(sessions.claude_files()))
        self.assertTrue(sessions.is_claude_path(self.account / 'projects' / '-code-app' / 'abc-123.jsonl'))

    @unittest.skipUnless(hostos.LINUX, 'read from /proc; a Mac reaps the agent')
    def test_a_session_whose_process_ended_and_was_never_reaped_is_not_live(self):
        sessions = load('sessions')
        pid = os.fork()
        if pid == 0:
            os._exit(0)
        self.addCleanup(os.waitpid, pid, 0)
        # Ended and left for its parent to reap, as tmux 3.4 can leave a pane's agent: kill(pid, 0) still reaches it.
        os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT)
        os.kill(pid, 0)
        self.assertTrue(hostos.exited(pid))
        self.assertFalse(hostos.exited(os.getpid()))
        (self.account / 'sessions' / f'{pid}.json').write_text(json.dumps({'pid': pid, 'sessionId': 'ended-1', 'cwd': '/code/app'}))
        (self.account / 'sessions' / f'{os.getpid()}.json').write_text(json.dumps({'pid': os.getpid(), 'sessionId': 'abc-123', 'cwd': '/code/app'}))
        self.assertEqual([data['sessionId'] for data, _ in sessions.running_claude()], ['abc-123'])

    def test_a_running_process_has_not_exited(self):
        self.assertFalse(hostos.exited(os.getpid()))


if __name__ == '__main__':
    unittest.main()
